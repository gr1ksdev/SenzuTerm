#!/bin/sh
#
# Build the PRoot runtime from source for arm64-v8a, using only sources that
# live in this repository: two pinned git submodules and two vendored talloc
# files. Nothing is downloaded and no prebuilt binary is copied in, so an
# F-Droid build produces the runtime it ships.
#
# Inputs (see THIRD_PARTY_NOTICES.md for licenses and provenance):
#   third_party/proot              termux/proot @ 7266fb3e (tag v5.1.107.92), GPL-2.0
#   third_party/libandroid-shmem   termux/libandroid-shmem @ 7f0bd7e2 (tag v0.7), BSD-3-Clause
#   third_party/talloc             talloc 2.4.3 talloc.c/talloc.h, verbatim, LGPL-3.0
#   garden-common/patches/*.patch  applied to third_party/proot, in listed order
#
# Outputs (in the edition module's build/garden, or THOTHTERM_JNI_DIR and
# THOTHTERM_RUNTIME_ASSETS):
#   jniLibs/arm64-v8a/libproot.so         (the proot executable)
#   jniLibs/arm64-v8a/libproot_loader.so  (the PRoot loader)
#   assets/runtime/arm64-v8a/libtalloc.so.2
#   assets/runtime/arm64-v8a/libandroid-shmem.so
#
# Run from the Garden edition module directory with THOTHTERM_APPLICATION_ID
# set to its application id. Requires ANDROID_NDK_HOME (or
# ANDROID_SDK_ROOT/ANDROID_HOME with an ndk/<version> directory).
set -eu

ABI="arm64-v8a"
API=26
# Android 15 introduced 16 KB page devices; every arm64 ELF we ship must have
# LOAD segments aligned to 16 KB or the system reports the app as incompatible.
# Stating it here keeps the result the same whichever NDK the build runs with,
# rather than relying on a default (NDK r28+ does this, r23 does not).
PAGE_ALIGN_LDFLAGS="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384"
TALLOC_VERSION_MAJOR=2
TALLOC_VERSION_MINOR=4
TALLOC_VERSION_RELEASE=3

# Pinned so the build fails loudly if a submodule is moved.
PROOT_COMMIT="7266fb3e8516535682f5a9c8f3a7e70f6506eddb"
SHMEM_COMMIT="7f0bd7e25dbdd146265aff7c6a890029e374622d"

# Where the guest runtime keeps its scratch space. libandroid-shmem compiles
# this in, and PRoot is told where to find its unbundled loader.
# Required, never defaulted: the build passes the module's one application id
# (production, or an isolated QA id; see applicationId.gradle), and a runtime
# built for another package would point at that package's private storage.
APP_ID="${THOTHTERM_APPLICATION_ID:?set THOTHTERM_APPLICATION_ID to the module's application id}"
case "$APP_ID" in
    ''|*[!A-Za-z0-9._]*|.*|*.|*..*) echo "build-proot: ERROR: bad application id '$APP_ID'" >&2; exit 1 ;;
esac
RUNTIME_DIR="/data/data/${APP_ID}/files/linux/runtime"

# The Garden edition module being built; outputs land in its build directory.
MODULE_DIR="$(pwd)"
GARDEN_COMMON="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$GARDEN_COMMON/.." && pwd)"
PROOT_SRC="$REPO_ROOT/third_party/proot"
SHMEM_SRC="$REPO_ROOT/third_party/libandroid-shmem"
TALLOC_SRC="$REPO_ROOT/third_party/talloc"
PATCH_DIR="$GARDEN_COMMON/patches"

BUILD_DIR="${THOTHTERM_PROOT_BUILD_DIR:-$MODULE_DIR/build/proot-src}"
JNI_DIR="${THOTHTERM_JNI_DIR:-$MODULE_DIR/build/garden/jniLibs}/$ABI"
RUNTIME_ASSETS="${THOTHTERM_RUNTIME_ASSETS:-$MODULE_DIR/build/garden/assets/runtime}/$ABI"

log() { echo "build-proot: $*"; }
die() { echo "build-proot: ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- toolchain
ndk_root() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
        echo "$ANDROID_NDK_HOME"; return 0
    fi
    if [ -n "${ANDROID_NDK_ROOT:-}" ] && [ -d "$ANDROID_NDK_ROOT" ]; then
        echo "$ANDROID_NDK_ROOT"; return 0
    fi
    _sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
    [ -n "$_sdk" ] || return 1
    # Prefer the version the Gradle build is pinned to, so the PRoot runtime and
    # the CMake targets come from one toolchain.
    if [ -n "${THOTHTERM_NDK_VERSION:-}" ] \
        && [ -d "$_sdk/ndk/$THOTHTERM_NDK_VERSION" ]; then
        echo "$_sdk/ndk/$THOTHTERM_NDK_VERSION"; return 0
    fi
    _found="$(ls -1d "$_sdk"/ndk/* 2>/dev/null | sort -V | tail -1)"
    [ -n "$_found" ] || return 1
    echo "$_found"
}

NDK="$(ndk_root)" || die "no NDK found; set ANDROID_NDK_HOME"
[ -d "$NDK" ] || die "NDK directory does not exist: $NDK"

HOST_TAG="linux-x86_64"
[ -d "$NDK/toolchains/llvm/prebuilt/$HOST_TAG" ] || HOST_TAG="darwin-x86_64"
TOOLS="$NDK/toolchains/llvm/prebuilt/$HOST_TAG/bin"
[ -d "$TOOLS" ] || die "NDK toolchain not found under $NDK"

CC="$TOOLS/aarch64-linux-android$API-clang"
[ -x "$CC" ] || die "no clang for API $API in $TOOLS"
OBJCOPY="$TOOLS/llvm-objcopy"
OBJDUMP="$TOOLS/llvm-objdump"
STRIP="$TOOLS/llvm-strip"
READELF="$TOOLS/llvm-readelf"

# The F-Droid buildserver image carries no host toolchain, so GNU make can be
# absent entirely. The NDK ships the one ndk-build uses, which is also pinned
# by the build recipe, so prefer it and keep the tool the same everywhere.
MAKE="$NDK/prebuilt/$HOST_TAG/bin/make"
if [ ! -x "$MAKE" ]; then
    MAKE="$(command -v make 2>/dev/null)" \
        || die "no make: neither $NDK/prebuilt/$HOST_TAG/bin/make nor make on PATH"
fi

log "NDK      : $NDK"
log "compiler : $(basename "$CC")"
log "make     : $MAKE"

# ------------------------------------------------------------------ sources
[ -f "$PROOT_SRC/src/GNUmakefile" ] \
    || die "third_party/proot is empty; run: git submodule update --init --recursive"
[ -f "$SHMEM_SRC/shmem.c" ] \
    || die "third_party/libandroid-shmem is empty; run: git submodule update --init --recursive"
[ -f "$TALLOC_SRC/talloc.c" ] || die "third_party/talloc/talloc.c is missing"

check_commit() {
    _dir="$1"; _want="$2"; _name="$3"
    _have="$(cd "$_dir" && git rev-parse HEAD 2>/dev/null || echo unknown)"
    [ "$_have" = "$_want" ] \
        || die "$_name is at $_have, expected $_want"
}
check_commit "$PROOT_SRC" "$PROOT_COMMIT" "third_party/proot"
check_commit "$SHMEM_SRC" "$SHMEM_COMMIT" "third_party/libandroid-shmem"

# Build from a copy: PRoot's makefile builds in-tree, and the submodule must
# stay pristine so the pinned commit check keeps meaning something.
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cp -R "$PROOT_SRC" "$BUILD_DIR/proot"
rm -rf "$BUILD_DIR/proot/.git"

if [ -d "$PATCH_DIR" ]; then
    _use_patch=0
    if command -v patch >/dev/null 2>&1; then
        _use_patch=1
    elif command -v git >/dev/null 2>&1; then
        # Isolate git apply from any ancestor .git repository (e.g. when
        # BUILD_DIR lives inside another repo whose .gitignore ignores build/).
        # Without its own .git, git apply resolves relative to the ancestor repo
        # and silently skips patches with `diff --git` headers under ignored dirs.
        ( cd "$BUILD_DIR/proot" && git init -q ) \
            || die "failed to initialize isolated git repository for patching"
    else
        die "neither patch nor git found to apply PRoot patches"
    fi

    for _patch in "$PATCH_DIR"/*.patch; do
        [ -e "$_patch" ] || continue
        _patch_name="$(basename "$_patch")"
        log "patch    : $_patch_name"
        if [ "$_use_patch" -eq 1 ]; then
            ( cd "$BUILD_DIR/proot" && patch -p1 --batch --silent < "$_patch" ) \
                || die "failed to apply $_patch_name"
        else
            _apply_out="$( cd "$BUILD_DIR/proot" && LC_ALL=C git apply -v --whitespace=nowarn "$_patch" 2>&1 )" \
                || {
                    printf '%s\n' "$_apply_out" >&2
                    die "failed to apply $_patch_name with git apply"
                }
            case "$_apply_out" in
                *"Skipped patch"*|*"ignored"*|*"Ignored"*)
                    printf '%s\n' "$_apply_out" >&2
                    die "$_patch_name was skipped or ignored by git apply"
                    ;;
            esac
            _checked="$(printf '%s\n' "$_apply_out" | grep -c '^Checking patch ' || true)"
            _applied="$(printf '%s\n' "$_apply_out" | grep -c '^Applied patch .* cleanly\.$' || true)"
            [ "$_checked" -gt 0 ] && [ "$_checked" -eq "$_applied" ] \
                || {
                    printf '%s\n' "$_apply_out" >&2
                    die "$_patch_name incomplete under git apply (checked=$_checked applied=$_applied)"
                }
        fi
    done

    # Remove the temporary git repo before GNUmakefile runs `git describe`.
    rm -rf "$BUILD_DIR/proot/.git"
fi

# Verify every patch 0001-0019 left its expected changes in the build tree.
verify_patch_applied() {
    _id="$1"; _desc="$2"; _ok="$3"
    [ "$_ok" -eq 1 ] || die "verification failed for patch $_id ($_desc)"
}

_p_dir="$BUILD_DIR/proot/src"
verify_patch_applied "0001" "ashmem_memfd <string.h>" \
    "$(grep -q '<string.h>' "$_p_dir/extension/ashmem_memfd/ashmem_memfd.c" && echo 1 || echo 0)"
verify_patch_applied "0002" "loader-info POSIX awk & READELF" \
    "$(grep -q 'READELF' "$_p_dir/GNUmakefile" && grep -q 'function hex2dec' "$_p_dir/loader/loader-info.awk" && echo 1 || echo 0)"
verify_patch_applied "0003" "link2symlink /proc/self/exe" \
    "$(grep -q 'name_exe_after_faked_link' "$_p_dir/extension/link2symlink/link2symlink.c" && echo 1 || echo 0)"
verify_patch_applied "0004" "--hangup-on-exit & PTRACE_O_EXITKILL" \
    "$(grep -q 'handle_option_hangup_on_exit' "$_p_dir/cli/proot.c" && grep -q 'PTRACE_O_EXITKILL' "$_p_dir/tracee/event.c" && echo 1 || echo 0)"
verify_patch_applied "0005" "kernel cwd tracking" \
    "$(grep -q 'pending_cwd' "$_p_dir/tracee/tracee.h" && grep -q 'keep_kernel_cwd_in_step' "$_p_dir/syscall/exit.c" && echo 1 || echo 0)"
verify_patch_applied "0006" "fchmodat2 translation" \
    "$(grep -q 'PR_fchmodat2' "$_p_dir/syscall/enter.c" && grep -q 'fchmodat2' "$_p_dir/syscall/sysnums-arm64.h" && echo 1 || echo 0)"
verify_patch_applied "0007" "fork recovery find_new_child" \
    "$(grep -q 'find_new_child' "$_p_dir/tracee/tracee.c" && echo 1 || echo 0)"
verify_patch_applied "0008" "link2symlink guest owner" \
    "$(grep -q 'offsetof_stat_uid' "$_p_dir/extension/link2symlink/link2symlink.c" && echo 1 || echo 0)"
verify_patch_applied "0009" "--net-ip extension" \
    "$([ -f "$_p_dir/extension/net_ip/net_ip.c" ] && grep -q 'handle_option_net_ip' "$_p_dir/cli/proot.c" && grep -q 'net_ip.o' "$_p_dir/GNUmakefile" && echo 1 || echo 0)"
verify_patch_applied "0010" "sysvipc memfd_create & semtimedop EAGAIN" \
    "$(grep -q 'sysvipc_shm_local_alloc' "$_p_dir/extension/sysvipc/sysvipc_shm.c" && grep -q 'ppoll_status == 0' "$_p_dir/extension/sysvipc/sysvipc.c" && echo 1 || echo 0)"
verify_patch_applied "0011" "fake_id0 capability syscalls" \
    "$(grep -q 'PR_CAPBSET_DROP' "$_p_dir/extension/fake_id0/fake_id0.c" && echo 1 || echo 0)"
verify_patch_applied "0012" "SIGQUIT passthrough" \
    "$(! grep -q 'case SIGQUIT:' "$_p_dir/tracee/event.c" && grep -q 'SIGQUIT is not a crash' "$_p_dir/tracee/event.c" && echo 1 || echo 0)"
verify_patch_applied "0013" "--hostname extension" \
    "$([ -f "$_p_dir/extension/hostname/hostname.c" ] && grep -q 'handle_option_hostname' "$_p_dir/cli/proot.c" && grep -q 'hostname.o' "$_p_dir/GNUmakefile" && echo 1 || echo 0)"
verify_patch_applied "0014" "long-path Unix sockets" \
    "$(grep -q 'finish_long_socket_path' "$_p_dir/syscall/exit.c" && grep -q 'SOCKET_ALIAS_PREFIX' "$_p_dir/syscall/socket.c" && echo 1 || echo 0)"
verify_patch_applied "0015" "systemd-resolved 127.0.0.53/54 passthrough" \
    "$(grep -q '0x7f000035' "$_p_dir/extension/net_ip/net_ip.c" && echo 1 || echo 0)"
verify_patch_applied "0016" "fake-root chroot remove_bindings" \
    "$(grep -q 'talloc_get_type_abort(talloc_parent(bindings), FileSystemNameSpace)' "$_p_dir/path/binding.c" && echo 1 || echo 0)"
verify_patch_applied "0017" "chroot guest path_guest" \
    "$(grep -q 'read_path(tracee, path_guest, input)' "$_p_dir/extension/fake_id0/chroot.c" && echo 1 || echo 0)"
verify_patch_applied "0018" "PR_SET_KEEPCAPS EPERM forgiveness" \
    "$(grep -q 'refuses PR_SET_KEEPCAPS' "$_p_dir/extension/fake_id0/fake_id0.c" && echo 1 || echo 0)"
verify_patch_applied "0019" "/dev/shm fstatfs tmpfs magic" \
    "$(grep -q 'PR_fstatfs64' "$_p_dir/syscall/exit.c" && grep -q 'PR_fstatfs64' "$_p_dir/syscall/seccomp.c" && echo 1 || echo 0)"
log "patches  : all 0001-0019 verified in source tree"

mkdir -p "$BUILD_DIR/include/sys" "$BUILD_DIR/lib"
cp "$SHMEM_SRC/shm.h" "$BUILD_DIR/include/sys/shm.h"

# talloc expects a portability header; on bionic the standard headers suffice.
cat > "$BUILD_DIR/include/replace.h" <<'REPLACE_H'
/* Minimal replace.h for building talloc against Android's bionic libc.
   Upstream talloc ships lib/replace for platforms missing C99/POSIX pieces;
   bionic provides all of them, so this only supplies the few macros
   talloc.c expects from that header. */
#ifndef _THOTHTERM_TALLOC_REPLACE_H_
#define _THOTHTERM_TALLOC_REPLACE_H_
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#include <unistd.h>
#include <errno.h>
#include <limits.h>
#include <sys/types.h>
#ifndef MIN
#define MIN(a,b) ((a) < (b) ? (a) : (b))
#endif
#ifndef MAX
#define MAX(a,b) ((a) > (b) ? (a) : (b))
#endif
#ifndef PRINTF_ATTRIBUTE
#define PRINTF_ATTRIBUTE(a,b) __attribute__((format(__printf__, a, b)))
#endif
#ifndef _PUBLIC_
#define _PUBLIC_ __attribute__((visibility("default")))
#endif
#ifndef _DEPRECATED_
#define _DEPRECATED_ __attribute__((deprecated))
#endif
#ifndef HAVE_VA_COPY
#define HAVE_VA_COPY 1
#endif
#endif
REPLACE_H

# -------------------------------------------------------------------- build
# Reproducible output: talloc's __location__ (and any other __FILE__) names the
# file relative to the repository, never the checkout's absolute path.
PREFIX_MAP="-ffile-prefix-map=$REPO_ROOT=."
log "building libtalloc.so.2"
"$CC" -c "$TALLOC_SRC/talloc.c" -o "$BUILD_DIR/talloc.o" \
    -I"$BUILD_DIR/include" -I"$TALLOC_SRC" \
    -O2 -fPIC -Wall $PREFIX_MAP \
    -DHAVE_VA_COPY -DHAVE_STDBOOL_H -DHAVE_STDINT_H \
    -DHAVE_CONSTRUCTOR_ATTRIBUTE \
    -DTALLOC_BUILD_VERSION_MAJOR=$TALLOC_VERSION_MAJOR \
    -DTALLOC_BUILD_VERSION_MINOR=$TALLOC_VERSION_MINOR \
    -DTALLOC_BUILD_VERSION_RELEASE=$TALLOC_VERSION_RELEASE
"$CC" -shared -o "$BUILD_DIR/lib/libtalloc.so.2" "$BUILD_DIR/talloc.o" \
    -Wl,-soname,libtalloc.so.2 -Wl,-z,noexecstack $PAGE_ALIGN_LDFLAGS
# ld.lld resolves -ltalloc through libtalloc.so; the SONAME above is what the
# runtime actually loads.
cp "$BUILD_DIR/lib/libtalloc.so.2" "$BUILD_DIR/lib/libtalloc.so"

log "building libandroid-shmem.so"
"$CC" -c "$SHMEM_SRC/shmem.c" -o "$BUILD_DIR/shmem.o" \
    -O2 -fPIC -std=c11 -Wall $PREFIX_MAP \
    -D_PATH_TMP="\"$RUNTIME_DIR/tmp/\""
"$CC" -shared -o "$BUILD_DIR/lib/libandroid-shmem.so" "$BUILD_DIR/shmem.o" \
    -llog -landroid \
    -Wl,--version-script="$SHMEM_SRC/exports.txt" \
    -Wl,-soname,libandroid-shmem.so -Wl,-z,noexecstack $PAGE_ALIGN_LDFLAGS

log "building proot and loader"
# GIT=false (a make argument: the makefile's own GIT = git would override the
# environment): PRoot's makefile would embed `git describe` of whatever
# repository the build copy sits in -- this one's tag, plus "-dirty" when a
# build service has edited the checkout. Without it PRoot reports its declared
# version.
(
    cd "$BUILD_DIR/proot/src"
    CC="$CC" LD="$CC" OBJCOPY="$OBJCOPY" OBJDUMP="$OBJDUMP" STRIP="$STRIP" \
    READELF="$READELF" \
    CPPFLAGS="-I$TALLOC_SRC -I$BUILD_DIR/include $PREFIX_MAP" \
    LDFLAGS="-L$BUILD_DIR/lib -Wl,-z,noexecstack $PAGE_ALIGN_LDFLAGS" \
    LOADER_LDFLAGS="$PAGE_ALIGN_LDFLAGS" \
    PROOT_WITH_LIBANDROID_SHMEM=1 \
    PROOT_UNBUNDLE_LOADER="$RUNTIME_DIR/loader" \
    "$MAKE" -s GIT=false
)

PROOT_BIN="$BUILD_DIR/proot/src/proot"
LOADER_BIN="$BUILD_DIR/proot/src/loader/loader"
[ -x "$PROOT_BIN" ] || die "proot was not produced"
[ -x "$LOADER_BIN" ] || die "loader was not produced"

# The runtime contract the app relies on: proot must resolve talloc and the
# shmem shim from the runtime library directory, or guest execve fails later.
for _need in libtalloc.so.2 libandroid-shmem.so; do
    "$READELF" -d "$PROOT_BIN" 2>/dev/null | grep -q "\[$_need\]" \
        || die "proot is not linked against $_need"
done

# 16 KB alignment is a device-compatibility requirement, not a nicety: verify
# every artifact we ship rather than assume a flag took effect. The loader is
# linked through the makefile's own LOADER_LDFLAGS, so it needs its own check --
# it was the one binary that slipped through when only proot was verified.
check_alignment() {
    _file="$1"
    _align="$("$READELF" -l "$_file" 2>/dev/null | awk '/LOAD/ {print $NF; exit}')"
    [ "$_align" = "0x4000" ] \
        || die "$(basename "$_file") LOAD alignment is $_align, expected 0x4000 (16 KB)"
    log "alignment      : $(basename "$_file") $_align"
}
check_alignment "$PROOT_BIN"
check_alignment "$LOADER_BIN"
check_alignment "$BUILD_DIR/lib/libtalloc.so.2"
check_alignment "$BUILD_DIR/lib/libandroid-shmem.so"

# Verify compiled-in Garden/ThothDock patch features are present in proot binary.
for _marker in "--hangup-on-exit" "--net-ip" "--hostname" "--sysvipc" "sysvshm" "prootsock-b" "prootsock-c"; do
    grep -qaF -e "$_marker" "$PROOT_BIN" \
        || die "built proot binary is missing expected feature string: $_marker"
done
log "features : compiled-in patch markers verified"

# The runtime belongs to exactly this application id: its compiled-in paths
# name it, and no other ThothTerm package appears in any file we ship.
CHECK_IDS="$REPO_ROOT/garden-common/tools/check-runtime-ids.sh"
sh "$CHECK_IDS" "$APP_ID" "$PROOT_BIN" "$RUNTIME_DIR/loader" || die "proot is not built for $APP_ID"
sh "$CHECK_IDS" "$APP_ID" "$LOADER_BIN" || die "the loader is not built for $APP_ID"
sh "$CHECK_IDS" "$APP_ID" "$BUILD_DIR/lib/libtalloc.so.2" || die "libtalloc is not built for $APP_ID"
sh "$CHECK_IDS" "$APP_ID" "$BUILD_DIR/lib/libandroid-shmem.so" "$RUNTIME_DIR/tmp/" \
    || die "libandroid-shmem is not built for $APP_ID"
log "runtime ids    : /data/data/$APP_ID/ only"

# ------------------------------------------------------------------ install
mkdir -p "$JNI_DIR" "$RUNTIME_ASSETS"
# Executables ship under lib*.so names so Android extracts them into
# nativeLibraryDir with the executable bit; see packaging in build.gradle.
install -m 755 "$PROOT_BIN" "$JNI_DIR/libproot.so"
install -m 755 "$LOADER_BIN" "$JNI_DIR/libproot_loader.so"
install -m 644 "$BUILD_DIR/lib/libtalloc.so.2" "$RUNTIME_ASSETS/libtalloc.so.2"
install -m 644 "$BUILD_DIR/lib/libandroid-shmem.so" "$RUNTIME_ASSETS/libandroid-shmem.so"

log "ready"
log "  proot          : $JNI_DIR/libproot.so"
log "  loader         : $JNI_DIR/libproot_loader.so"
log "  libtalloc.so.2 : $RUNTIME_ASSETS/libtalloc.so.2"
log "  libandroid-shmem.so : $RUNTIME_ASSETS/libandroid-shmem.so"
