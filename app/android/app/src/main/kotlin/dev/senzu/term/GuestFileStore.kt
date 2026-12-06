package dev.senzu.term

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Build
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.IOException
import java.util.Locale
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Sandboxed filesystem operations inside the Debian PRoot guest rootfs.
 *
 * All guest path resolution and writes enforce containment within [rootfsDir]:
 * - Path traversal above guest `/` (`..` underflow) is rejected.
 * - Intermediate symlinks are resolved strictly inside the guest rootfs; broken or
 *   escaping symlinks are rejected rather than clamped or created outside.
 * - Final symlinks (including dangling symlinks) are rejected on write/mkdirs/remove.
 * - Opens use `O_NOFOLLOW` without pre-truncation, followed by `fstat` and parent
 *   `(dev, ino)` chain verification before truncating/writing to defeat TOCTOU races.
 */
class GuestFileStore(
    private val rootfsDir: File,
    private val homePath: String,
    private val ops: PosixOps = AndroidPosixOps(),
    private val thumbnailer: ImageThumbnailer = AndroidImageThumbnailer,
) {
    companion object {
        const val REMOTE_READ_CAP = 256 * 1024
        const val MAX_THUMB_SOURCE_BYTES = 64L * 1024L * 1024L
        const val MAX_THUMB_PIXELS = 64L * 1024L * 1024L
        const val DEFAULT_SEARCH_MAX_RESULTS = 500
        const val MAX_SEARCH_RESULTS_CAP = 2000
        const val DEFAULT_SEARCH_MAX_DEPTH = 12
        const val MAX_SEARCH_DEPTH_CAP = 32
        const val SEARCH_SCAN_CAP = 200_000
        const val SEARCH_WALL_CAP_MS = 20_000L
        val DEFAULT_SEARCH_IGNORE = listOf(
            ".git",
            "node_modules",
            "target",
            ".cache",
            "__pycache__",
            ".venv",
            "build",
        )
        private const val MAX_SYMLINK_HOPS = 24
    }

    data class ThumbResult(
        val width: Int,
        val height: Int,
        val bytes: ByteArray,
    )

    fun interface ImageThumbnailer {
        fun makeThumbnail(file: File, maxPx: Int, quality: Int): ThumbResult
    }

    object AndroidImageThumbnailer : ImageThumbnailer {
        override fun makeThumbnail(file: File, maxPx: Int, quality: Int): ThumbResult {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            FileInputStream(file).use { BitmapFactory.decodeStream(it, null, bounds) }
            val rawW = bounds.outWidth
            val rawH = bounds.outHeight
            if (rawW <= 0 || rawH <= 0) {
                throw FsException("failed", "unsupported image format")
            }
            val totalPixels = rawW.toLong() * rawH.toLong()
            if (totalPixels > MAX_THUMB_PIXELS) {
                throw FsException("too_large", "Image dimensions exceed 64 Mpx")
            }

            var inSampleSize = 1
            var longEdge = max(rawW, rawH)
            while (longEdge / (inSampleSize * 2) >= maxPx * 2) {
                inSampleSize *= 2
            }

            val decodeOpts = BitmapFactory.Options().apply {
                this.inSampleSize = inSampleSize
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decoded = FileInputStream(file).use { BitmapFactory.decodeStream(it, null, decodeOpts) }
                ?: throw FsException("failed", "unsupported image format")

            val orientation = try {
                FileInputStream(file).use { input ->
                    ExifInterface(input).getAttributeInt(
                        ExifInterface.TAG_ORIENTATION,
                        ExifInterface.ORIENTATION_NORMAL,
                    )
                }
            } catch (_: Throwable) {
                ExifInterface.ORIENTATION_NORMAL
            }

            val oriented = applyExifOrientation(decoded, orientation)
            if (oriented !== decoded) {
                decoded.recycle()
            }

            val srcW = oriented.width
            val srcH = oriented.height
            val curLong = max(srcW, srcH)
            val finalBitmap = if (curLong > maxPx) {
                val scale = maxPx.toFloat() / curLong.toFloat()
                val dstW = (srcW * scale).roundToInt().coerceAtLeast(1)
                val dstH = (srcH * scale).roundToInt().coerceAtLeast(1)
                val scaled = Bitmap.createScaledBitmap(oriented, dstW, dstH, true)
                if (scaled !== oriented) {
                    oriented.recycle()
                }
                scaled
            } else {
                oriented
            }

            val outW = finalBitmap.width
            val outH = finalBitmap.height
            val outBytes = ByteArrayOutputStream()
            val encodedOk = finalBitmap.compress(Bitmap.CompressFormat.JPEG, quality, outBytes)
            finalBitmap.recycle()
            if (!encodedOk) {
                throw FsException("failed", "Failed to encode JPEG thumbnail")
            }
            return ThumbResult(width = outW, height = outH, bytes = outBytes.toByteArray())
        }

        private fun applyExifOrientation(bitmap: Bitmap, orientation: Int): Bitmap {
            val matrix = Matrix()
            when (orientation) {
                ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
                ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
                ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.setScale(1f, -1f)
                ExifInterface.ORIENTATION_TRANSPOSE -> {
                    matrix.setRotate(90f)
                    matrix.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
                ExifInterface.ORIENTATION_TRANSVERSE -> {
                    matrix.setRotate(270f)
                    matrix.postScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(270f)
                else -> return bitmap
            }
            return try {
                Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
            } catch (_: Throwable) {
                bitmap
            }
        }
    }

    class FsException(val code: String, override val message: String) : IOException(message)

    class PosixException(val errno: Int, message: String, cause: Throwable? = null) : IOException(message, cause)

    interface PosixOps {
        data class Stat(
            val dev: Long,
            val ino: Long,
            val mode: Int,
            val size: Long,
            val mtimeMillis: Long,
        )

        interface OpenFd : AutoCloseable {
            fun fstat(): Stat
            fun ftruncate(length: Long)
            fun lseek(offset: Long): Long
            fun read(buffer: ByteArray, offset: Int, length: Int): Int
            fun writeAll(buffer: ByteArray, offset: Int, length: Int)
            override fun close()
        }

        val enoent: Int
        val eexist: Int
        val eloop: Int
        val enotdir: Int
        val eisdir: Int
        val eacces: Int
        val eperm: Int

        fun lstat(path: File): Stat
        fun stat(path: File): Stat
        fun readlink(path: File): String
        fun mkdir(path: File, mode: Int)
        fun openReadOnlyNoFollow(path: File): OpenFd
        fun openWriteNoFollow(path: File, create: Boolean, mode: Int): OpenFd
        fun unlink(path: File)
        fun isDir(mode: Int): Boolean
        fun isReg(mode: Int): Boolean
        fun isLnk(mode: Int): Boolean
    }

    class AndroidPosixOps : PosixOps {
        private val cloexec: Int =
            if (Build.VERSION.SDK_INT >= 27) OsConstants.O_CLOEXEC else 0

        override val enoent: Int = OsConstants.ENOENT
        override val eexist: Int = OsConstants.EEXIST
        override val eloop: Int = OsConstants.ELOOP
        override val enotdir: Int = OsConstants.ENOTDIR
        override val eisdir: Int = OsConstants.EISDIR
        override val eacces: Int = OsConstants.EACCES
        override val eperm: Int = OsConstants.EPERM

        override fun lstat(path: File): PosixOps.Stat = wrap("lstat", path) {
            toStat(Os.lstat(path.absolutePath))
        }

        override fun stat(path: File): PosixOps.Stat = wrap("stat", path) {
            toStat(Os.stat(path.absolutePath))
        }

        override fun readlink(path: File): String = wrap("readlink", path) {
            Os.readlink(path.absolutePath)
        }

        override fun mkdir(path: File, mode: Int) = wrap("mkdir", path) {
            Os.mkdir(path.absolutePath, mode)
        }

        override fun openReadOnlyNoFollow(path: File): PosixOps.OpenFd = wrap("open", path) {
            val fd = Os.open(
                path.absolutePath,
                OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or cloexec,
                0,
            )
            AndroidOpenFd(fd, path)
        }

        override fun openWriteNoFollow(path: File, create: Boolean, mode: Int): PosixOps.OpenFd =
            wrap("open", path) {
                var flags = OsConstants.O_WRONLY or OsConstants.O_NOFOLLOW or cloexec
                if (create) {
                    flags = flags or OsConstants.O_CREAT
                }
                val fd = Os.open(path.absolutePath, flags, mode)
                AndroidOpenFd(fd, path)
            }

        override fun unlink(path: File) = wrap("unlink", path) {
            Os.remove(path.absolutePath)
        }

        override fun isDir(mode: Int): Boolean = OsConstants.S_ISDIR(mode)
        override fun isReg(mode: Int): Boolean = OsConstants.S_ISREG(mode)
        override fun isLnk(mode: Int): Boolean = OsConstants.S_ISLNK(mode)

        private fun toStat(st: StructStat): PosixOps.Stat = PosixOps.Stat(
            dev = st.st_dev,
            ino = st.st_ino,
            mode = st.st_mode,
            size = st.st_size,
            mtimeMillis = st.st_mtime * 1000L,
        )

        private inline fun <T> wrap(op: String, path: File, block: () -> T): T {
            try {
                return block()
            } catch (e: ErrnoException) {
                throw PosixException(e.errno, e.message ?: "$op failed: $path", e)
            }
        }

        private inner class AndroidOpenFd(
            private val fd: FileDescriptor,
            private val path: File,
        ) : PosixOps.OpenFd {
            private var closed = false

            override fun fstat(): PosixOps.Stat = wrap("fstat", path) {
                toStat(Os.fstat(fd))
            }

            override fun ftruncate(length: Long) = wrap("ftruncate", path) {
                Os.ftruncate(fd, length)
            }

            override fun lseek(offset: Long): Long = wrap("lseek", path) {
                Os.lseek(fd, offset, OsConstants.SEEK_SET)
            }

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int = wrap("read", path) {
                Os.read(fd, buffer, offset, length)
            }

            override fun writeAll(buffer: ByteArray, offset: Int, length: Int) {
                var pos = offset
                var rem = length
                while (rem > 0) {
                    val written = wrap("write", path) {
                        Os.write(fd, buffer, pos, rem)
                    }
                    if (written <= 0) {
                        throw IOException("Short write to $path")
                    }
                    pos += written
                    rem -= written
                }
            }

            override fun close() {
                if (closed) return
                closed = true
                wrap("close", path) {
                    Os.close(fd)
                }
            }
        }
    }

    private data class ResolvedGuest(
        val guestPath: String,
        val tokens: List<String>,
        val hostFile: File,
    )

    private val rootCanonical: File by lazy { rootfsDir.canonicalFile }

    fun stat(path: String): Map<String, Any?> {
        val resolved = resolveExistingGuestPath(path, followFinalSymlink = true)
        val stat = mapPosix { ops.lstat(resolved.hostFile) }
        if (ops.isLnk(stat.mode)) {
            throw FsException("permission", "Unresolved symlink: ${resolved.guestPath}")
        }
        return mapOf(
            "path" to resolved.guestPath,
            "kind" to modeToKind(stat.mode),
            "size" to stat.size,
            "modified" to stat.mtimeMillis,
            "mode" to (stat.mode and 0xFFF),
        )
    }

    fun list(path: String): List<Map<String, Any?>> {
        val resolved = resolveExistingGuestPath(path, followFinalSymlink = true)
        val dirStat = mapPosix { ops.lstat(resolved.hostFile) }
        if (!ops.isDir(dirStat.mode)) {
            throw FsException("not_a_directory", "Not a directory: ${resolved.guestPath}")
        }
        val names = resolved.hostFile.list()?.sorted() ?: emptyList()
        val out = ArrayList<Map<String, Any?>>(names.size)
        for (name in names) {
            val childHost = File(resolved.hostFile, name)
            val childGuest = if (resolved.guestPath == "/") "/$name" else "${resolved.guestPath}/$name"
            try {
                val lstat = ops.lstat(childHost)
                val isLink = ops.isLnk(lstat.mode)
                val kind = if (isLink) "link" else modeToKind(lstat.mode)
                var resolvedKind: String? = kind
                var size = lstat.size
                var modified = lstat.mtimeMillis
                var target: String? = null
                if (isLink) {
                    target = try {
                        ops.readlink(childHost)
                    } catch (_: PosixException) {
                        null
                    }
                    resolvedKind = try {
                        val targetResolved = resolveExistingGuestPath(childGuest, followFinalSymlink = true)
                        val tStat = ops.lstat(targetResolved.hostFile)
                        size = tStat.size
                        modified = tStat.mtimeMillis
                        modeToKind(tStat.mode)
                    } catch (_: Throwable) {
                        null
                    }
                }
                out.add(
                    mapOf(
                        "name" to name,
                        "path" to childGuest,
                        "kind" to kind,
                        "resolved" to resolvedKind,
                        "size" to size,
                        "modified" to modified,
                        "mode" to (lstat.mode and 0xFFF),
                        "target" to target,
                    ),
                )
            } catch (_: PosixException) {
                // Skip entries that vanished or cannot be lstat'd mid-listing.
            }
        }
        return out
    }

    fun read(path: String, offset: Long, length: Int): ByteArray {
        val safeOffset = offset.coerceAtLeast(0L)
        val safeLength = length.coerceIn(1, REMOTE_READ_CAP)
        val resolved = resolveExistingGuestPath(path, followFinalSymlink = true)
        val fd = mapPosix { ops.openReadOnlyNoFollow(resolved.hostFile) }
        return fd.use { openFd ->
            val stat = mapPosix { openFd.fstat() }
            if (ops.isDir(stat.mode) || !ops.isReg(stat.mode)) {
                throw FsException("not_a_file", "Not a regular file: ${resolved.guestPath}")
            }
            if (safeOffset > 0L) {
                mapPosix { openFd.lseek(safeOffset) }
            }
            val buf = ByteArray(safeLength)
            var readTotal = 0
            while (readTotal < safeLength) {
                val n = mapPosix { openFd.read(buf, readTotal, safeLength - readTotal) }
                if (n <= 0) break
                readTotal += n
            }
            if (readTotal == buf.size) buf else buf.copyOf(readTotal)
        }
    }

    fun realPath(path: String): String {
        return resolveExistingGuestPath(path, followFinalSymlink = true).guestPath
    }

    fun statForMade(path: String): Map<String, Any?> {
        return try {
            val resolved = resolveExistingGuestPath(path, followFinalSymlink = true)
            val stat = mapPosix { ops.lstat(resolved.hostFile) }
            if (ops.isLnk(stat.mode)) {
                return mapOf("error" to "permission")
            }
            mapOf(
                "exists" to true,
                "kind" to modeToKind(stat.mode),
                "size" to stat.size,
                "mtime_ms" to stat.mtimeMillis,
            )
        } catch (e: FsException) {
            when (e.code) {
                "not_found", "not_a_directory" -> mapOf("exists" to false)
                "permission" -> mapOf("error" to "permission")
                else -> mapOf("error" to "failed")
            }
        }
    }

    fun thumb(
        path: String,
        maxPx: Int = 256,
        quality: Int = 70,
        expectedSize: Long? = null,
        expectedMtimeMs: Long? = null,
    ): Map<String, Any?> {
        val resolved = resolveExistingGuestPath(path, followFinalSymlink = true)
        val fd = mapPosix { ops.openReadOnlyNoFollow(resolved.hostFile) }
        val stat = fd.use { openFd ->
            val st = mapPosix { openFd.fstat() }
            if (ops.isDir(st.mode) || !ops.isReg(st.mode)) {
                throw FsException("not_a_file", "Not a regular file: ${resolved.guestPath}")
            }
            st
        }
        if (expectedSize != null && expectedMtimeMs != null) {
            if (stat.size != expectedSize || stat.mtimeMillis != expectedMtimeMs) {
                throw FsException("changed", "${resolved.guestPath}: the file changed")
            }
        }
        if (stat.size > MAX_THUMB_SOURCE_BYTES) {
            throw FsException("too_large", "${resolved.guestPath} is over 64 MiB")
        }
        val clampedMaxPx = maxPx.coerceIn(32, 1024)
        val clampedQuality = quality.coerceIn(30, 90)
        val made = thumbnailer.makeThumbnail(resolved.hostFile, clampedMaxPx, clampedQuality)
        return mapOf(
            "width" to made.width,
            "height" to made.height,
            "size" to stat.size,
            "mtime_ms" to stat.mtimeMillis,
            "format" to "jpeg",
            "bytes" to made.bytes,
        )
    }

    fun search(
        root: String,
        query: String = "",
        kind: String = "any",
        modifiedWithinSeconds: Long? = null,
        maxResults: Int = DEFAULT_SEARCH_MAX_RESULTS,
        maxDepth: Int = DEFAULT_SEARCH_MAX_DEPTH,
        hidden: Boolean = false,
        ignore: List<String> = DEFAULT_SEARCH_IGNORE,
        nowMs: Long = System.currentTimeMillis(),
        wallCapMs: Long = SEARCH_WALL_CAP_MS,
        scanCap: Int = SEARCH_SCAN_CAP,
    ): Map<String, Any?> {
        val resolvedRoot = resolveExistingGuestPath(root, followFinalSymlink = true)
        val rootStat = mapPosix { ops.lstat(resolvedRoot.hostFile) }
        if (!ops.isDir(rootStat.mode)) {
            throw FsException("not_a_directory", "Not a directory: ${resolvedRoot.guestPath}")
        }

        val needle = query.trim().lowercase(Locale.ROOT)
        val clampedMaxResults = maxResults.coerceIn(1, MAX_SEARCH_RESULTS_CAP)
        val clampedMaxDepth = maxDepth.coerceIn(1, MAX_SEARCH_DEPTH_CAP)
        val ignoreSet = ignore.toHashSet()
        val notBeforeMs = modifiedWithinSeconds?.let { sec ->
            if (sec < 0) 0L else nowMs - sec * 1000L
        }

        data class DirItem(val hostDir: File, val guestDir: String, val depth: Int)

        val queue = ArrayDeque<DirItem>()
        queue.addLast(DirItem(resolvedRoot.hostFile, resolvedRoot.guestPath, 1))

        val results = ArrayList<Map<String, Any?>>(min(clampedMaxResults, 128))
        var scanned = 0
        var skippedDirs = 0
        var truncated = false
        val startedAt = System.currentTimeMillis()

        walk@ while (queue.isNotEmpty()) {
            if (System.currentTimeMillis() - startedAt >= wallCapMs) {
                truncated = true
                break@walk
            }
            val current = queue.removeFirst()
            val names = current.hostDir.list()?.sorted()
            if (names == null) {
                if (current.depth == 1) {
                    throw FsException("permission", "Cannot read directory: ${current.guestDir}")
                }
                skippedDirs++
                continue
            }

            for (name in names) {
                if (scanned >= scanCap || System.currentTimeMillis() - startedAt >= wallCapMs) {
                    truncated = true
                    break@walk
                }
                if (!hidden && name.startsWith(".")) continue

                val childHost = File(current.hostDir, name)
                val lstat = try {
                    ops.lstat(childHost)
                } catch (_: PosixException) {
                    continue
                }
                val isLink = ops.isLnk(lstat.mode)
                val isDir = !isLink && ops.isDir(lstat.mode)
                if (isDir && ignoreSet.contains(name)) {
                    continue
                }
                scanned++

                val entryKind = if (isLink) "link" else modeToKind(lstat.mode)
                val childGuest = if (current.guestDir == "/") "/$name" else "${current.guestDir}/$name"

                // Symlinks are reported as "link" and NEVER followed into directories.
                if (isDir && current.depth < clampedMaxDepth) {
                    queue.addLast(DirItem(childHost, childGuest, current.depth + 1))
                }

                val kindOk = when (kind) {
                    "file" -> entryKind == "file"
                    "dir" -> entryKind == "dir"
                    else -> true
                }
                if (!kindOk) continue
                if (needle.isNotEmpty() && !name.lowercase(Locale.ROOT).contains(needle)) continue
                if (notBeforeMs != null && lstat.mtimeMillis < notBeforeMs) continue

                var target: String? = null
                var resolvedKind: String? = entryKind
                if (isLink) {
                    target = try {
                        ops.readlink(childHost)
                    } catch (_: PosixException) {
                        null
                    }
                    resolvedKind = null
                }

                results.add(
                    mapOf(
                        "name" to name,
                        "path" to childGuest,
                        "kind" to entryKind,
                        "resolved" to resolvedKind,
                        "size" to lstat.size,
                        "modified" to lstat.mtimeMillis,
                        "mode" to (lstat.mode and 0xFFF),
                        "target" to target,
                    ),
                )
                if (results.size >= clampedMaxResults) {
                    truncated = true
                    break@walk
                }
            }
        }

        return mapOf(
            "entries" to results,
            "scanned" to scanned,
            "truncated" to truncated,
            "skipped_dirs" to skippedDirs,
        )
    }

    fun makeDirs(path: String) {
        val rawTokens = normalizeGuestTokens(path)
        if (rawTokens.isEmpty()) {
            return
        }
        val resolvedTokens = resolveTargetTokensForWriteOrMkdir(rawTokens)
        val targetHost = walkOrCreateDirs(resolvedTokens)
        val finalStat = mapPosix { ops.lstat(targetHost) }
        if (ops.isLnk(finalStat.mode)) {
            throw FsException("permission", "Refusing symlink directory target")
        }
        if (!ops.isDir(finalStat.mode)) {
            throw FsException("not_a_directory", "Path exists and is not a directory")
        }
    }

    fun remove(path: String) {
        val rawTokens = normalizeGuestTokens(path)
        if (rawTokens.isEmpty()) {
            throw FsException("permission", "Refusing to delete guest root")
        }
        val parentTokens = rawTokens.dropLast(1)
        val resolvedParent = if (parentTokens.isEmpty()) {
            ResolvedGuest("/", emptyList(), rootCanonical)
        } else {
            resolveExistingGuestPathFromTokens(parentTokens, followFinalSymlink = true)
        }
        val parentStat = mapPosix { ops.lstat(resolvedParent.hostFile) }
        if (!ops.isDir(parentStat.mode)) {
            throw FsException("not_a_directory", "Parent path is not a directory")
        }
        ensureWithinRootCanonical(resolvedParent.hostFile)

        val targetHost = File(resolvedParent.hostFile, rawTokens.last())
        val lstat = mapPosix { ops.lstat(targetHost) }
        if (ops.isDir(lstat.mode)) {
            throw FsException("permission", "Refusing to delete a directory")
        }
        verifyParentChainUnchanged(resolvedParent.tokens, resolvedParent.hostFile, parentStat)
        mapPosix { ops.unlink(targetHost) }
    }

    fun writeFromLocal(localPath: String, remotePath: String) {
        val src = File(localPath)
        if (!src.isFile) {
            throw FsException("not_found", "Local file not found")
        }
        val rawTokens = normalizeGuestTokens(remotePath)
        if (rawTokens.isEmpty()) {
            throw FsException("not_a_file", "Cannot write to guest root directory")
        }
        val resolvedTokens = resolveTargetTokensForWriteOrMkdir(rawTokens)
        val parentTokens = resolvedTokens.dropLast(1)
        val targetName = resolvedTokens.last()

        val parentDir = walkOrCreateDirs(parentTokens)
        val parentStat = mapPosix { ops.lstat(parentDir) }
        if (!ops.isDir(parentStat.mode)) {
            throw FsException("not_a_directory", "Parent path is not a directory")
        }
        ensureWithinRootCanonical(parentDir)

        val targetFile = File(parentDir, targetName)
        try {
            val existingStat = ops.lstat(targetFile)
            if (ops.isLnk(existingStat.mode)) {
                throw FsException("permission", "Refusing to write through symlink")
            }
            if (ops.isDir(existingStat.mode)) {
                throw FsException("not_a_file", "Target is a directory")
            }
            if (!ops.isReg(existingStat.mode)) {
                throw FsException("not_a_file", "Target is not a regular file")
            }
        } catch (e: PosixException) {
            if (e.errno != ops.enoent) {
                throw toFsException(e)
            }
        }

        // Open with O_NOFOLLOW and WITHOUT O_TRUNC first so a raced symlink or
        // parent swap cannot truncate or overwrite an external file.
        val fd = mapPosix { ops.openWriteNoFollow(targetFile, create = true, mode = 0b110_100_100) }
        fd.use { openFd ->
            val fdStat = mapPosix { openFd.fstat() }
            if (!ops.isReg(fdStat.mode)) {
                throw FsException("not_a_file", "Opened target is not a regular file")
            }
            // Never unlink targetFile on parent verification failure: if a parent was
            // swapped to a symlink, unlinking via targetFile could delete outside rootfs.
            verifyParentChainUnchanged(parentTokens, parentDir, parentStat)

            mapPosix {
                openFd.ftruncate(0L)
                openFd.lseek(0L)
            }
            FileInputStream(src).use { input ->
                val buf = ByteArray(16 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    mapPosix { openFd.writeAll(buf, 0, n) }
                }
            }
        }
    }

    private fun normalizeGuestTokens(rawPath: String): List<String> {
        val normalizedInput = when {
            rawPath == "." || rawPath == "~" || rawPath.isBlank() -> homePath
            rawPath.startsWith("~/") -> homePath + rawPath.substring(1)
            rawPath.startsWith("/") -> rawPath
            else -> "$homePath/$rawPath"
        }
        val stack = ArrayDeque<String>()
        for (part in normalizedInput.split('/')) {
            if (part.indexOf('\u0000') >= 0) {
                throw FsException("permission", "Invalid null byte in path")
            }
            when (part) {
                "", "." -> Unit
                ".." -> {
                    if (stack.isEmpty()) {
                        throw FsException("permission", "Path escapes guest rootfs")
                    }
                    stack.removeLast()
                }
                else -> stack.addLast(part)
            }
        }
        return stack.toList()
    }

    private fun resolveExistingGuestPath(
        rawPath: String,
        followFinalSymlink: Boolean,
    ): ResolvedGuest {
        val tokens = normalizeGuestTokens(rawPath)
        return resolveExistingGuestPathFromTokens(tokens, followFinalSymlink)
    }

    private fun resolveExistingGuestPathFromTokens(
        initialTokens: List<String>,
        followFinalSymlink: Boolean,
    ): ResolvedGuest {
        val root = rootCanonical
        val parts = initialTokens.toMutableList()
        var current = root
        var idx = 0
        var symlinkHops = 0

        while (idx < parts.size) {
            val part = parts[idx]
            val candidate = File(current, part)
            val isLast = idx == parts.lastIndex
            val stat = mapPosix { ops.lstat(candidate) }

            if (ops.isLnk(stat.mode) && (!isLast || followFinalSymlink)) {
                symlinkHops++
                if (symlinkHops > MAX_SYMLINK_HOPS) {
                    throw FsException("failed", "Too many symlink levels")
                }
                val linkTarget = mapPosix { ops.readlink(candidate) }
                val expanded = expandSymlinkTokens(parts, idx, linkTarget)
                parts.clear()
                parts.addAll(expanded)
                current = root
                idx = 0
                continue
            }

            if (!isLast && !ops.isDir(stat.mode)) {
                throw FsException("not_a_directory", "Not a directory: /${parts.subList(0, idx + 1).joinToString("/")}")
            }

            ensureWithinRootCanonical(candidate)
            current = candidate
            idx++
        }

        ensureWithinRootCanonical(current)
        val guestPath = if (parts.isEmpty()) "/" else "/" + parts.joinToString("/")
        return ResolvedGuest(guestPath, parts.toList(), current)
    }

    /**
     * Resolves existing intermediate directory prefixes (including legitimate guest
     * symlinks) while allowing trailing nonexistent components to be created later.
     *
     * Any intermediate symlink that escapes guest `/` or whose target does not exist
     * inside the guest rootfs is rejected immediately. A final existing symlink is
     * also rejected (never followed).
     */
    private fun resolveTargetTokensForWriteOrMkdir(initialTokens: List<String>): List<String> {
        val root = rootCanonical
        val parts = initialTokens.toMutableList()
        var current = root
        var idx = 0
        var symlinkHops = 0

        while (idx < parts.size) {
            val part = parts[idx]
            val candidate = File(current, part)
            val isLast = idx == parts.lastIndex
            val stat = try {
                ops.lstat(candidate)
            } catch (e: PosixException) {
                if (e.errno == ops.enoent) {
                    // Existing prefix up to `current` has been validated as real directories
                    // inside rootfs; remaining components (`idx..lastIndex`) do not exist yet.
                    ensureWithinRootCanonical(current)
                    return parts.toList()
                }
                throw toFsException(e)
            }

            if (ops.isLnk(stat.mode)) {
                if (isLast) {
                    throw FsException("permission", "Refusing symlink at target path")
                }
                symlinkHops++
                if (symlinkHops > MAX_SYMLINK_HOPS) {
                    throw FsException("failed", "Too many symlink levels")
                }
                val linkTarget = mapPosix { ops.readlink(candidate) }
                // Verify the intermediate symlink target itself exists inside rootfs;
                // never traverse or auto-create a broken/escaping intermediate symlink.
                val linkTargetTokens = expandSymlinkTargetOnly(parts, idx, linkTarget)
                val resolvedDir = resolveExistingGuestPathFromTokens(linkTargetTokens, followFinalSymlink = true)
                val resolvedDirStat = mapPosix { ops.lstat(resolvedDir.hostFile) }
                if (!ops.isDir(resolvedDirStat.mode)) {
                    throw FsException("not_a_directory", "Intermediate symlink is not a directory")
                }
                val suffix = parts.subList(idx + 1, parts.size).toList()
                parts.clear()
                parts.addAll(resolvedDir.tokens)
                parts.addAll(suffix)
                current = root
                idx = 0
                continue
            }

            if (!isLast && !ops.isDir(stat.mode)) {
                throw FsException("not_a_directory", "Parent path is not a directory")
            }

            ensureWithinRootCanonical(candidate)
            current = candidate
            idx++
        }

        return parts.toList()
    }

    private fun expandSymlinkTargetOnly(
        parts: List<String>,
        linkIndex: Int,
        linkTarget: String,
    ): List<String> {
        val targetTokens = ArrayList<String>()
        if (!linkTarget.startsWith("/")) {
            for (j in 0 until linkIndex) {
                targetTokens.add(parts[j])
            }
        }
        for (tok in linkTarget.split('/')) {
            if (tok.indexOf('\u0000') >= 0) {
                throw FsException("permission", "Invalid null byte in symlink target")
            }
            when (tok) {
                "", "." -> Unit
                ".." -> {
                    if (targetTokens.isEmpty()) {
                        throw FsException("permission", "Symlink escapes guest rootfs")
                    }
                    targetTokens.removeAt(targetTokens.lastIndex)
                }
                else -> targetTokens.add(tok)
            }
        }
        return targetTokens
    }

    private fun expandSymlinkTokens(
        parts: List<String>,
        linkIndex: Int,
        linkTarget: String,
    ): List<String> {
        val targetTokens = expandSymlinkTargetOnly(parts, linkIndex, linkTarget).toMutableList()
        for (j in linkIndex + 1 until parts.size) {
            targetTokens.add(parts[j])
        }
        return targetTokens
    }

    private fun walkOrCreateDirs(parentTokens: List<String>): File {
        var current = rootCanonical
        ensureWithinRootCanonical(current)
        for (segment in parentTokens) {
            val next = File(current, segment)
            val stat = try {
                ops.lstat(next)
            } catch (e: PosixException) {
                if (e.errno != ops.enoent) {
                    throw toFsException(e)
                }
                try {
                    ops.mkdir(next, 0b111_101_101) // 0755
                } catch (mkErr: PosixException) {
                    if (mkErr.errno != ops.eexist) {
                        throw toFsException(mkErr)
                    }
                }
                mapPosix { ops.lstat(next) }
            }
            if (ops.isLnk(stat.mode)) {
                throw FsException("permission", "Refusing symlink in parent directory")
            }
            if (!ops.isDir(stat.mode)) {
                throw FsException("not_a_directory", "Parent path component is not a directory")
            }
            ensureWithinRootCanonical(next)
            current = next
        }
        return current
    }

    private fun verifyParentChainUnchanged(
        parentTokens: List<String>,
        expectedParent: File,
        expectedParentStat: PosixOps.Stat,
    ) {
        var current = rootCanonical
        ensureWithinRootCanonical(current)
        for (segment in parentTokens) {
            current = File(current, segment)
            val st = mapPosix { ops.lstat(current) }
            if (ops.isLnk(st.mode)) {
                throw FsException("permission", "Parent directory replaced with symlink")
            }
            if (!ops.isDir(st.mode)) {
                throw FsException("not_a_directory", "Parent path is no longer a directory")
            }
            ensureWithinRootCanonical(current)
        }
        val currentParentStat = mapPosix { ops.lstat(expectedParent) }
        if (currentParentStat.dev != expectedParentStat.dev ||
            currentParentStat.ino != expectedParentStat.ino
        ) {
            throw FsException("permission", "Parent directory changed during operation")
        }
    }

    private fun ensureWithinRootCanonical(file: File) {
        val rootPath = rootCanonical.path
        val candidatePath = file.canonicalFile.path
        if (rootPath == "/") {
            return
        }
        if (candidatePath != rootPath && !candidatePath.startsWith("$rootPath/")) {
            throw FsException("permission", "Path escapes guest rootfs")
        }
    }

    private fun modeToKind(mode: Int): String = when {
        ops.isDir(mode) -> "dir"
        ops.isReg(mode) -> "file"
        ops.isLnk(mode) -> "link"
        else -> "other"
    }

    private inline fun <T> mapPosix(block: () -> T): T {
        try {
            return block()
        } catch (e: PosixException) {
            throw toFsException(e)
        }
    }

    private fun toFsException(e: PosixException): FsException {
        val code = when (e.errno) {
            ops.enoent -> "not_found"
            ops.eacces, ops.eperm, ops.eloop -> "permission"
            ops.enotdir -> "not_a_directory"
            ops.eisdir -> "not_a_file"
            else -> "failed"
        }
        return FsException(code, e.message ?: "Filesystem error")
    }
}
