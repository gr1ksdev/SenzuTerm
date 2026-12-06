package dev.senzu.term

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.charset.StandardCharsets
import java.nio.file.AccessDeniedException
import java.nio.file.FileAlreadyExistsException
import java.nio.file.FileSystemException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.NotDirectoryException
import java.nio.file.OpenOption
import java.nio.file.Paths
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.FileTime

class GuestFileStoreTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var outsideDir: File
    private lateinit var rootfsDir: File
    private lateinit var localSourceDir: File
    private lateinit var posixOps: JvmTestPosixOps
    private lateinit var store: GuestFileStore

    @Before
    fun setUp() {
        outsideDir = tempFolder.newFolder("outside")
        rootfsDir = tempFolder.newFolder("rootfs")
        localSourceDir = tempFolder.newFolder("local_src")
        File(rootfsDir, "home/senzu").mkdirs()
        posixOps = JvmTestPosixOps()
        store = GuestFileStore(
            rootfsDir = rootfsDir,
            homePath = "/home/senzu",
            ops = posixOps,
        )
    }

    private fun createLocalFile(name: String, content: String): File {
        val f = File(localSourceDir, name)
        f.writeText(content, StandardCharsets.UTF_8)
        return f
    }

    private fun assertFsFails(expectedCodes: Set<String>, block: () -> Unit): GuestFileStore.FsException {
        try {
            block()
            fail("Expected FsException with one of $expectedCodes, but succeeded")
            throw AssertionError("unreachable")
        } catch (e: GuestFileStore.FsException) {
            assertTrue(
                "Expected error code in $expectedCodes, got '${e.code}' (${e.message})",
                expectedCodes.contains(e.code),
            )
            return e
        }
    }

    @Test
    fun scenario1_normalWriteToExistingFileInsideRootfs() {
        val target = File(rootfsDir, "home/senzu/existing.txt")
        target.writeText("initial-longer-payload", StandardCharsets.UTF_8)
        val local = createLocalFile("payload.txt", "updated")

        store.writeFromLocal(local.absolutePath, "/home/senzu/existing.txt")

        assertEquals("updated", target.readText(StandardCharsets.UTF_8))
        assertArrayEquals(
            "updated".toByteArray(StandardCharsets.UTF_8),
            store.read("/home/senzu/existing.txt", 0L, 1024),
        )
    }

    @Test
    fun scenario2_createNewFileInsideRootfs() {
        val local = createLocalFile("hello.txt", "hello debian")

        store.writeFromLocal(local.absolutePath, "/home/senzu/new_file.txt")

        val created = File(rootfsDir, "home/senzu/new_file.txt")
        assertTrue(created.isFile)
        assertEquals("hello debian", created.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun scenario3_writeToValidNonexistentPathCreatingMissingParents() {
        val local = createLocalFile("deep.txt", "nested-content")

        store.writeFromLocal(local.absolutePath, "/home/senzu/projects/app/sub/deep.txt")

        val created = File(rootfsDir, "home/senzu/projects/app/sub/deep.txt")
        assertTrue(created.isFile)
        assertEquals("nested-content", created.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun scenario4_finalSymlinkToExistingExternalFileIsRejected() {
        val externalSentinel = File(outsideDir, "secret.txt")
        externalSentinel.writeText("SENTINEL_UNTOUCHED", StandardCharsets.UTF_8)
        val local = createLocalFile("overwrite.txt", "PWNED")

        val relLink = File(rootfsDir, "home/senzu/link_rel.txt")
        Files.createSymbolicLink(
            relLink.toPath(),
            File("../../..", "outside/secret.txt").toPath(),
        )
        val absLink = File(rootfsDir, "home/senzu/link_abs.txt")
        Files.createSymbolicLink(absLink.toPath(), externalSentinel.toPath())

        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "/home/senzu/link_rel.txt")
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "/home/senzu/link_abs.txt")
        }

        assertEquals("SENTINEL_UNTOUCHED", externalSentinel.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun scenario5_danglingSymlinkToNonexistentExternalFileIsRejected() {
        val externalNonexistentRel = File(outsideDir, "dangling_rel_target.txt")
        val externalNonexistentAbs = File(outsideDir, "dangling_abs_target.txt")
        assertFalse(Files.exists(externalNonexistentRel.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(externalNonexistentAbs.toPath(), LinkOption.NOFOLLOW_LINKS))

        val relDangling = File(rootfsDir, "home/senzu/dangling_rel.txt")
        Files.createSymbolicLink(
            relDangling.toPath(),
            File("../../..", "outside/dangling_rel_target.txt").toPath(),
        )
        val absDangling = File(rootfsDir, "home/senzu/dangling_abs.txt")
        Files.createSymbolicLink(absDangling.toPath(), externalNonexistentAbs.toPath())

        val local = createLocalFile("exploit.txt", "SHOULD_NOT_EXIST")

        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "/home/senzu/dangling_rel.txt")
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "/home/senzu/dangling_abs.txt")
        }

        assertFalse(Files.exists(externalNonexistentRel.toPath(), LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(externalNonexistentAbs.toPath(), LinkOption.NOFOLLOW_LINKS))
    }

    @Test
    fun scenario6_intermediateDirectorySymlink_allowsGuestInternalRejectsExternal() {
        // Legitimate internal symlink inside rootfs: /home/senzu/work_link -> /home/senzu/real_work
        val realWork = File(rootfsDir, "home/senzu/real_work")
        realWork.mkdirs()
        val guestDirLink = File(rootfsDir, "home/senzu/work_link")
        Files.createSymbolicLink(guestDirLink.toPath(), File("/home/senzu/real_work").toPath())

        val local = createLocalFile("ok.txt", "valid-guest-symlink")
        store.writeFromLocal(local.absolutePath, "/home/senzu/work_link/nested/ok.txt")
        assertEquals(
            "valid-guest-symlink",
            File(rootfsDir, "home/senzu/real_work/nested/ok.txt").readText(StandardCharsets.UTF_8),
        )

        // Malicious intermediate symlink escaping rootfs via relative `..`
        val externalKeep = File(outsideDir, "keep.txt")
        externalKeep.writeText("OUTSIDE_KEEP", StandardCharsets.UTF_8)
        val externalNew = File(outsideDir, "new_via_dir.txt")

        val escapeRelDir = File(rootfsDir, "home/senzu/escape_rel_dir")
        Files.createSymbolicLink(escapeRelDir.toPath(), File("../../..", "outside").toPath())
        val escapeAbsDir = File(rootfsDir, "home/senzu/escape_abs_dir")
        Files.createSymbolicLink(escapeAbsDir.toPath(), outsideDir.toPath())

        val evil = createLocalFile("evil.txt", "PWNED")
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(evil.absolutePath, "/home/senzu/escape_rel_dir/keep.txt")
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(evil.absolutePath, "/home/senzu/escape_rel_dir/new_via_dir.txt")
        }
        assertFsFails(setOf("permission", "not_found")) {
            store.writeFromLocal(evil.absolutePath, "/home/senzu/escape_abs_dir/keep.txt")
        }
        assertFsFails(setOf("permission", "not_found")) {
            store.writeFromLocal(evil.absolutePath, "/home/senzu/escape_abs_dir/sub/new_via_dir.txt")
        }

        assertEquals("OUTSIDE_KEEP", externalKeep.readText(StandardCharsets.UTF_8))
        assertFalse(externalNew.exists())
        // Ensure no fake /tmp/<junit>/outside tree was synthesized inside rootfs either.
        assertFalse(File(rootfsDir, "tmp").exists())
    }

    @Test
    fun scenario7_attemptToOverwriteExternalFileIsRejected() {
        val externalTarget = File(outsideDir, "host_target.txt")
        externalTarget.writeText("ORIGINAL_HOST_DATA", StandardCharsets.UTF_8)
        val local = createLocalFile("payload.txt", "CORRUPTED")

        val symToHost = File(rootfsDir, "home/senzu/host_file_link")
        Files.createSymbolicLink(symToHost.toPath(), externalTarget.toPath())

        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "/home/senzu/host_file_link")
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(local.absolutePath, "../../../outside/host_target.txt")
        }

        assertEquals("ORIGINAL_HOST_DATA", externalTarget.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun scenario8_escapeAttemptsViaDotDotPathsAreRejected() {
        val externalTarget = File(outsideDir, "dotdot_target.txt")
        externalTarget.writeText("SAFE", StandardCharsets.UTF_8)
        val local = createLocalFile("p.txt", "BAD")

        val attempts = listOf(
            "../../../outside/dotdot_target.txt",
            "/../../outside/dotdot_target.txt",
            "/home/senzu/../../../outside/dotdot_target.txt",
            "~/../../../outside/dotdot_target.txt",
        )
        for (attempt in attempts) {
            assertFsFails(setOf("permission")) {
                store.writeFromLocal(local.absolutePath, attempt)
            }
            assertFsFails(setOf("permission")) {
                store.makeDirs(attempt)
            }
            assertFsFails(setOf("permission")) {
                store.stat(attempt)
            }
        }

        // Valid `..` staying inside rootfs still works.
        File(rootfsDir, "home/senzu/sub").mkdirs()
        store.writeFromLocal(local.absolutePath, "/home/senzu/sub/../inside_ok.txt")
        assertEquals("BAD", File(rootfsDir, "home/senzu/inside_ok.txt").readText(StandardCharsets.UTF_8))
        assertEquals("SAFE", externalTarget.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun scenario9_normalOperationsRegressionAndToctouProtection() {
        // Normal write, stat, list, realPath, makeDirs, remove regression check
        store.makeDirs("/home/senzu/dir_a/dir_b")
        val f1 = createLocalFile("f1.txt", "alpha-beta")
        store.writeFromLocal(f1.absolutePath, "/home/senzu/dir_a/dir_b/f1.txt")
        val stat = store.stat("/home/senzu/dir_a/dir_b/f1.txt")
        assertEquals("file", stat["kind"])
        assertEquals(10L, stat["size"])
        assertEquals("/home/senzu/dir_a/dir_b/f1.txt", store.realPath("/home/senzu/dir_a/dir_b/f1.txt"))
        val listed = store.list("/home/senzu/dir_a/dir_b")
        assertEquals(1, listed.size)
        assertEquals("f1.txt", listed[0]["name"])
        store.remove("/home/senzu/dir_a/dir_b/f1.txt")
        assertFalse(File(rootfsDir, "home/senzu/dir_a/dir_b/f1.txt").exists())

        // TOCTOU race A: swap target path with a dangling external symlink right before open(O_NOFOLLOW)
        val raceExternal = File(outsideDir, "toctou_target.txt")
        assertFalse(raceExternal.exists())
        val raceGuest = File(rootfsDir, "home/senzu/race_file.txt")
        posixOps.beforeOpenForWrite = { path ->
            if (path.canonicalPath == raceGuest.canonicalPath) {
                Files.createSymbolicLink(raceGuest.toPath(), raceExternal.toPath())
            }
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(f1.absolutePath, "/home/senzu/race_file.txt")
        }
        assertFalse(Files.exists(raceExternal.toPath(), LinkOption.NOFOLLOW_LINKS))

        // TOCTOU race B: swap parent directory with symlink outside rootfs right before open
        val swapParent = File(rootfsDir, "home/senzu/swap_parent")
        swapParent.mkdirs()
        val swapSentinel = File(outsideDir, "swap_sentinel.txt")
        swapSentinel.writeText("SWAP_SAFE", StandardCharsets.UTF_8)
        posixOps.beforeOpenForWrite = { path ->
            if (path.name == "swap_sentinel.txt") {
                swapParent.delete()
                Files.createSymbolicLink(swapParent.toPath(), outsideDir.toPath())
            }
        }
        assertFsFails(setOf("permission")) {
            store.writeFromLocal(f1.absolutePath, "/home/senzu/swap_parent/swap_sentinel.txt")
        }
        assertEquals("SWAP_SAFE", swapSentinel.readText(StandardCharsets.UTF_8))
    }

    @Test
    fun statForMadeReportsExistsKindSizeMtimeAndMissingCleanly() {
        val page = File(rootfsDir, "home/senzu/index.html")
        page.writeText("<h1>hello</h1>", StandardCharsets.UTF_8)

        val hit = store.statForMade("/home/senzu/index.html")
        assertEquals(true, hit["exists"])
        assertEquals("file", hit["kind"])
        assertEquals(14L, hit["size"])
        assertTrue((hit["mtime_ms"] as Long) > 0L)

        val miss = store.statForMade("/home/senzu/missing.html")
        assertEquals(false, miss["exists"])

        val outsideLink = File(rootfsDir, "home/senzu/escape")
        Files.createSymbolicLink(outsideLink.toPath(), Paths.get("../../../outside"))
        val escaped = store.statForMade("/home/senzu/escape")
        assertEquals("permission", escaped["error"])
    }

    @Test
    fun thumbClampsParametersChecksIfMatchAndSizeLimit() {
        val img = File(rootfsDir, "home/senzu/photo.jpg")
        img.writeBytes(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xD9.toByte()))
        val stat = store.stat("/home/senzu/photo.jpg")
        val size = stat["size"] as Long
        val mtime = stat["modified"] as Long

        var capturedMaxPx = -1
        var capturedQuality = -1
        val thumbStore = GuestFileStore(
            rootfsDir = rootfsDir,
            homePath = "/home/senzu",
            ops = posixOps,
            thumbnailer = GuestFileStore.ImageThumbnailer { _, maxPx, quality ->
                capturedMaxPx = maxPx
                capturedQuality = quality
                GuestFileStore.ThumbResult(width = 64, height = 48, bytes = byteArrayOf(1, 2, 3))
            },
        )

        // Clamps maxPx 10 -> 32 and quality 99 -> 90
        val res = thumbStore.thumb("/home/senzu/photo.jpg", maxPx = 10, quality = 99)
        assertEquals(32, capturedMaxPx)
        assertEquals(90, capturedQuality)
        assertEquals(64, res["width"])
        assertEquals(48, res["height"])
        assertEquals("jpeg", res["format"])
        assertArrayEquals(byteArrayOf(1, 2, 3), res["bytes"] as ByteArray)

        // Matching ifMatch succeeds; stale ifMatch fails with changed
        thumbStore.thumb("/home/senzu/photo.jpg", expectedSize = size, expectedMtimeMs = mtime)
        assertFsFails(setOf("changed")) {
            thumbStore.thumb("/home/senzu/photo.jpg", expectedSize = size + 1, expectedMtimeMs = mtime)
        }

        // Rejects directory target
        File(rootfsDir, "home/senzu/subdir").mkdirs()
        assertFsFails(setOf("not_a_file")) {
            thumbStore.thumb("/home/senzu/subdir")
        }
    }

    @Test
    fun searchWalksBfsIgnoresVcsSkipsHiddenAndNeverFollowsSymlinkDirs() {
        val home = File(rootfsDir, "home/senzu")
        File(home, "src/nested").mkdirs()
        File(home, "node_modules/pkg").mkdirs()
        File(home, ".hidden_dir").mkdirs()

        File(home, "README.md").writeText("top", StandardCharsets.UTF_8)
        File(home, "src/main.dart").writeText("void main() {}", StandardCharsets.UTF_8)
        File(home, "src/nested/deep_note.txt").writeText("deep", StandardCharsets.UTF_8)
        File(home, "node_modules/pkg/readme_ignored.md").writeText("skip", StandardCharsets.UTF_8)
        File(home, ".hidden_dir/secret_note.txt").writeText("hidden", StandardCharsets.UTF_8)
        File(outsideDir, "outside_note.txt").writeText("outside", StandardCharsets.UTF_8)
        Files.createSymbolicLink(File(home, "ext_link").toPath(), outsideDir.toPath())

        // Default search: hidden=false, ignores node_modules, never follows ext_link
        val res = store.search(root = "/home/senzu", query = "note")
        @Suppress("UNCHECKED_CAST")
        val entries = res["entries"] as List<Map<String, Any?>>
        assertEquals(listOf("/home/senzu/src/nested/deep_note.txt"), entries.map { it["path"] })

        // Depth limit 1 omits nested files
        val shallow = store.search(root = "/home/senzu", query = "", maxDepth = 1)
        @Suppress("UNCHECKED_CAST")
        val shallowEntries = shallow["entries"] as List<Map<String, Any?>>
        val shallowPaths = shallowEntries.map { it["path"] }
        assertTrue(shallowPaths.contains("/home/senzu/README.md"))
        assertTrue(shallowPaths.contains("/home/senzu/ext_link"))
        assertFalse(shallowPaths.contains("/home/senzu/src/main.dart"))

        // ext_link reported as kind="link" with resolved=null
        val linkEntry = shallowEntries.first { it["name"] == "ext_link" }
        assertEquals("link", linkEntry["kind"])
        assertEquals(null, linkEntry["resolved"])
    }

    internal class JvmTestPosixOps : GuestFileStore.PosixOps {
        var beforeOpenForWrite: ((File) -> Unit)? = null

        override val enoent = 2
        override val eexist = 17
        override val eloop = 40
        override val enotdir = 20
        override val eisdir = 21
        override val eacces = 13
        override val eperm = 1

        override fun lstat(path: File): GuestFileStore.PosixOps.Stat = readUnixStat(path, follow = false)
        override fun stat(path: File): GuestFileStore.PosixOps.Stat = readUnixStat(path, follow = true)

        override fun readlink(path: File): String {
            return try {
                Files.readSymbolicLink(path.toPath()).toString()
            } catch (e: NoSuchFileException) {
                throw GuestFileStore.PosixException(enoent, e.message ?: "ENOENT", e)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        override fun mkdir(path: File, mode: Int) {
            try {
                Files.createDirectory(path.toPath())
            } catch (e: FileAlreadyExistsException) {
                throw GuestFileStore.PosixException(eexist, e.message ?: "EEXIST", e)
            } catch (e: NoSuchFileException) {
                throw GuestFileStore.PosixException(enoent, e.message ?: "ENOENT", e)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        override fun openReadOnlyNoFollow(path: File): GuestFileStore.PosixOps.OpenFd {
            val p = path.toPath()
            if (Files.isSymbolicLink(p)) {
                throw GuestFileStore.PosixException(eloop, "ELOOP: $path")
            }
            return try {
                val ch = FileChannel.open(p, StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS)
                JvmOpenFd(ch, path)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        override fun openWriteNoFollow(
            path: File,
            create: Boolean,
            mode: Int,
        ): GuestFileStore.PosixOps.OpenFd {
            beforeOpenForWrite?.invoke(path)
            val p = path.toPath()
            if (Files.isSymbolicLink(p)) {
                throw GuestFileStore.PosixException(eloop, "ELOOP: $path")
            }
            val opts = mutableListOf<OpenOption>(StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS)
            if (create) opts.add(StandardOpenOption.CREATE)
            return try {
                val ch = FileChannel.open(p, *opts.toTypedArray())
                JvmOpenFd(ch, path)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        override fun unlink(path: File) {
            try {
                Files.delete(path.toPath())
            } catch (e: NoSuchFileException) {
                throw GuestFileStore.PosixException(enoent, e.message ?: "ENOENT", e)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        override fun isDir(mode: Int): Boolean = (mode and 0xF000) == 0x4000
        override fun isReg(mode: Int): Boolean = (mode and 0xF000) == 0x8000
        override fun isLnk(mode: Int): Boolean = (mode and 0xF000) == 0xA000

        private fun readUnixStat(path: File, follow: Boolean): GuestFileStore.PosixOps.Stat {
            try {
                val attrs = if (follow) {
                    Files.readAttributes(path.toPath(), "unix:dev,ino,mode,size,lastModifiedTime")
                } else {
                    Files.readAttributes(
                        path.toPath(),
                        "unix:dev,ino,mode,size,lastModifiedTime",
                        LinkOption.NOFOLLOW_LINKS,
                    )
                }
                val dev = (attrs["dev"] as Number).toLong()
                val ino = (attrs["ino"] as Number).toLong()
                val mode = (attrs["mode"] as Number).toInt()
                val size = (attrs["size"] as Number).toLong()
                val mtime = (attrs["lastModifiedTime"] as FileTime).toMillis()
                return GuestFileStore.PosixOps.Stat(dev, ino, mode, size, mtime)
            } catch (e: NoSuchFileException) {
                throw GuestFileStore.PosixException(enoent, e.message ?: "ENOENT", e)
            } catch (e: IOException) {
                throw mapIoException(e)
            }
        }

        private fun mapIoException(e: IOException): GuestFileStore.PosixException {
            val msg = e.message ?: e.toString()
            val errno = when {
                e is NoSuchFileException -> enoent
                e is FileAlreadyExistsException -> eexist
                e is NotDirectoryException -> enotdir
                e is AccessDeniedException -> eacces
                msg.contains("ELOOP", ignoreCase = true) ||
                    msg.contains("symbolic link", ignoreCase = true) -> eloop
                msg.contains("Is a directory", ignoreCase = true) -> eisdir
                else -> 5
            }
            return GuestFileStore.PosixException(errno, msg, e)
        }

        private inner class JvmOpenFd(
            private val channel: FileChannel,
            private val path: File,
        ) : GuestFileStore.PosixOps.OpenFd {
            override fun fstat(): GuestFileStore.PosixOps.Stat = readUnixStat(path, follow = false)
            override fun ftruncate(length: Long) {
                channel.truncate(length)
            }
            override fun lseek(offset: Long): Long {
                channel.position(offset)
                return offset
            }
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                val bb = ByteBuffer.wrap(buffer, offset, length)
                val n = channel.read(bb)
                return if (n < 0) 0 else n
            }
            override fun writeAll(buffer: ByteArray, offset: Int, length: Int) {
                val bb = ByteBuffer.wrap(buffer, offset, length)
                while (bb.hasRemaining()) {
                    channel.write(bb)
                }
            }
            override fun close() {
                channel.close()
            }
        }
    }
}
