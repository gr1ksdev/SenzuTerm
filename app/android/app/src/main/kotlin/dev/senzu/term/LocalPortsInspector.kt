package dev.senzu.term

import android.system.Os
import java.io.File
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.concurrent.Callable
import java.util.concurrent.Executors

/**
 * Inspects local TCP listening sockets (`/proc/net/tcp{,6}` + `/proc/<pid>/fd`)
 * and verifies `made.verify` / `ports.probe` checks cleanly inside the Android
 * sandbox.
 *
 * When Android SELinux restricts `/proc/net/tcp` (`EACCES`), [listPorts] falls
 * back to fast parallel loopback TCP connect probes across common dev ports,
 * published ThothDock container ports, and recently probed ports (`source = "probe"`),
 * while [probePort] and [verifyMade] continue to answer with loopback probes.
 */
object LocalPortsInspector {

    private const val MAX_PIDS = 2000
    private const val MAX_FDS = 20_000
    private const val MAX_MADE_ITEMS = 200
    private const val DEFAULT_PROBE_TIMEOUT_MS = 500
    private const val HYBRID_PROBE_TIMEOUT_MS = 150

    val COMMON_DEV_PORTS: List<Int> = listOf(
        80, 443,
        3000, 3001, 3002,
        4000, 4173, 4200, 4321,
        5000, 5173, 5174, 5500,
        6006, 7000,
        8000, 8080, 8081, 8443, 8888,
        9000, 9090, 9229,
    )

    class UnavailableException(message: String, cause: Throwable? = null) : IOException(message, cause)
    class BadRequestException(message: String) : IllegalArgumentException(message)
    class TooLargeException(message: String) : IllegalArgumentException(message)

    data class Listener(
        val family: Int,
        val addr: String,
        val port: Int,
        val pid: Int? = null,
        val process: String? = null,
        val user: String? = null,
    ) {
        fun toMap(): Map<String, Any?> {
            val out = LinkedHashMap<String, Any?>(6)
            out["family"] = family
            out["addr"] = addr
            out["port"] = port
            if (pid != null) out["pid"] = pid
            if (process != null) out["process"] = process
            if (user != null) out["user"] = user
            return out
        }
    }

    data class ProcRow(
        val listener: Listener,
        val inode: Long,
    )

    private data class Owner(
        val pid: Int,
        val process: String?,
        val user: String?,
    )

    fun listPorts(
        procDir: File = File("/proc"),
        extraPorts: Collection<Int> = emptyList(),
        portLabels: Map<Int, String> = emptyMap(),
        portProbe: ((Int) -> Boolean)? = null,
    ): Map<String, Any?> {
        return try {
            val listeners = scanListeners(procDir)
            mapOf(
                "source" to "proc",
                "listeners" to listeners.map { it.toMap() },
            )
        } catch (_: UnavailableException) {
            val candidates = LinkedHashSet<Int>(COMMON_DEV_PORTS.size + extraPorts.size)
            candidates.addAll(COMMON_DEV_PORTS)
            for (p in extraPorts) {
                if (p in 1..65535) candidates.add(p)
            }
            val probeFn = portProbe ?: { p -> canConnectLoopback(p, HYBRID_PROBE_TIMEOUT_MS) }
            val probed = probeListeners(candidates, portLabels, probeFn)
            mapOf(
                "source" to "probe",
                "listeners" to probed.map { it.toMap() },
            )
        }
    }

    fun probeListeners(
        ports: Collection<Int>,
        portLabels: Map<Int, String> = emptyMap(),
        portProbe: (Int) -> Boolean = { p -> canConnectLoopback(p, HYBRID_PROBE_TIMEOUT_MS) },
    ): List<Listener> {
        val unique = ports.filter { it in 1..65535 }.distinct().sorted()
        if (unique.isEmpty()) return emptyList()
        val openPorts = if (unique.size <= 4) {
            unique.filter(portProbe)
        } else {
            val pool = Executors.newFixedThreadPool(minOf(8, unique.size))
            try {
                val futures = unique.map { port ->
                    pool.submit(Callable { if (portProbe(port)) port else null })
                }
                futures.mapNotNull { f ->
                    try {
                        f.get()
                    } catch (_: Throwable) {
                        null
                    }
                }
            } finally {
                pool.shutdownNow()
            }
        }
        return openPorts.map { port ->
            Listener(
                family = 4,
                addr = "127.0.0.1",
                port = port,
                process = portLabels[port],
            )
        }
    }

    fun scanListeners(procDir: File = File("/proc")): List<Listener> {
        val tcpFile = File(procDir, "net/tcp")
        val v4Text = try {
            tcpFile.readText()
        } catch (e: SecurityException) {
            throw UnavailableException("Cannot read /proc/net/tcp on this device", e)
        } catch (e: IOException) {
            throw UnavailableException("Cannot read /proc/net/tcp: ${e.message ?: "unavailable"}", e)
        }
        val v6Text = try {
            File(procDir, "net/tcp6").readText()
        } catch (_: Throwable) {
            ""
        }

        val rows = ArrayList<ProcRow>()
        rows.addAll(parseProcNet(v4Text, 4))
        if (v6Text.isNotEmpty()) {
            rows.addAll(parseProcNet(v6Text, 6))
        }

        val wantedInodes = rows.asSequence().map { it.inode }.filter { it > 0L }.toHashSet()
        val owners = if (wantedInodes.isEmpty()) emptyMap() else findSocketOwners(procDir, wantedInodes)

        val sorted = rows.map { row ->
            val owner = owners[row.inode]
            if (owner != null) {
                row.listener.copy(pid = owner.pid, process = owner.process, user = owner.user)
            } else {
                row.listener
            }
        }.sortedWith(
            compareBy<Listener>(
                { it.port },
                { it.family },
                { it.addr },
                { it.pid == null },
            ),
        )

        val deduped = ArrayList<Listener>(sorted.size)
        var lastKey: Triple<Int, String, Int>? = null
        for (l in sorted) {
            val key = Triple(l.family, l.addr, l.port)
            if (key != lastKey) {
                deduped.add(l)
                lastKey = key
            }
        }
        return deduped
    }

    fun parseProcNet(text: String, family: Int): List<ProcRow> {
        val out = ArrayList<ProcRow>()
        for (line in text.lineSequence()) {
            val row = parseRow(line, family)
            if (row != null) out.add(row)
        }
        return out
    }

    private fun parseRow(line: String, family: Int): ProcRow? {
        val parts = line.trim().split(Regex("\\s+"))
        if (parts.size <= 9) return null
        // 0: sl, 1: local_address, 2: rem_address, 3: st, 4: tx:rx, 5: tr:tm,
        // 6: retrnsmt, 7: uid, 8: timeout, 9: inode
        if (parts[3] != "0A") return null
        val inode = parts[9].toLongOrNull() ?: return null
        val colon = parts[1].indexOf(':')
        if (colon <= 0) return null
        val addrHex = parts[1].substring(0, colon)
        val portHex = parts[1].substring(colon + 1)
        if (portHex.length != 4) return null
        val port = portHex.toIntOrNull(16) ?: return null
        val addr = when (family) {
            4 -> parseIpv4Hex(addrHex) ?: return null
            else -> parseIpv6Hex(addrHex) ?: return null
        }
        return ProcRow(Listener(family = family, addr = addr, port = port), inode)
    }

    private fun wordToNeBytes(hex: String): ByteArray? {
        if (hex.length != 8) return null
        val v = hex.toLongOrNull(16) ?: return null
        return ByteBuffer.allocate(4)
            .order(ByteOrder.nativeOrder())
            .putInt(v.toInt())
            .array()
    }

    private fun parseIpv4Hex(hex: String): String? {
        val bytes = wordToNeBytes(hex) ?: return null
        return try {
            InetAddress.getByAddress(bytes).hostAddress
        } catch (_: Throwable) {
            null
        }
    }

    private fun parseIpv6Hex(hex: String): String? {
        if (hex.length != 32) return null
        val bytes = ByteArray(16)
        for (i in 0 until 4) {
            val w = wordToNeBytes(hex.substring(i * 8, i * 8 + 8)) ?: return null
            System.arraycopy(w, 0, bytes, i * 4, 4)
        }
        return formatIpv6(bytes)
    }

    /**
     * Formats 16 IPv6 address bytes using RFC 5952 zero compression so `::` and
     * `::1` match [isPreviewHost] on Dart's side.
     */
    fun formatIpv6(bytes: ByteArray): String? {
        if (bytes.size != 16) return null
        // Check IPv4-mapped ::ffff:a.b.c.d
        var allZero10 = true
        for (i in 0 until 10) {
            if (bytes[i].toInt() != 0) {
                allZero10 = false
                break
            }
        }
        if (allZero10 && bytes[10] == 0xff.toByte() && bytes[11] == 0xff.toByte()) {
            val v4 = InetAddress.getByAddress(bytes.copyOfRange(12, 16)).hostAddress
            return "::ffff:$v4"
        }

        val groups = IntArray(8) { i ->
            ((bytes[i * 2].toInt() and 0xff) shl 8) or (bytes[i * 2 + 1].toInt() and 0xff)
        }
        var bestStart = -1
        var bestLen = 0
        var curStart = -1
        var curLen = 0
        for (i in 0 until 8) {
            if (groups[i] == 0) {
                if (curStart == -1) {
                    curStart = i
                    curLen = 1
                } else {
                    curLen++
                }
                if (curLen > bestLen) {
                    bestStart = curStart
                    bestLen = curLen
                }
            } else {
                curStart = -1
                curLen = 0
            }
        }
        if (bestLen < 2) {
            bestStart = -1
            bestLen = 0
        }
        val sb = StringBuilder()
        var i = 0
        while (i < 8) {
            if (i == bestStart) {
                sb.append("::")
                i += bestLen
                continue
            }
            if (i > 0 && i != bestStart + bestLen) {
                sb.append(':')
            }
            sb.append(groups[i].toString(16))
            i++
        }
        return sb.toString()
    }

    private fun findSocketOwners(procDir: File, wanted: Set<Long>): Map<Long, Owner> {
        val found = HashMap<Long, Owner>()
        val entries = procDir.listFiles() ?: return found
        var scannedPids = 0
        var remainingFds = MAX_FDS

        for (dir in entries) {
            if (scannedPids >= MAX_PIDS || remainingFds <= 0 || found.size >= wanted.size) break
            val pid = dir.name.toIntOrNull() ?: continue
            val fdDir = File(dir, "fd")
            val fds = fdDir.listFiles() ?: continue
            scannedPids++

            var procName: String? = null
            for (fd in fds) {
                if (remainingFds <= 0 || found.size >= wanted.size) break
                remainingFds--
                val link = readLinkQuietly(fd) ?: continue
                if (!link.startsWith("socket:[") || !link.endsWith("]")) continue
                val inode = link.substring(8, link.length - 1).toLongOrNull() ?: continue
                if (!wanted.contains(inode) || found.containsKey(inode)) continue
                if (procName == null) {
                    procName = readCommQuietly(dir)
                }
                found[inode] = Owner(pid = pid, process = procName, user = null)
            }
        }
        return found
    }

    private fun readCommQuietly(pidDir: File): String? {
        return try {
            File(pidDir, "comm").readText().trim().takeIf { it.isNotEmpty() }
        } catch (_: Throwable) {
            null
        }
    }

    private fun readLinkQuietly(file: File): String? {
        return try {
            Os.readlink(file.absolutePath)
        } catch (_: Throwable) {
            try {
                Files.readSymbolicLink(file.toPath()).toString()
            } catch (_: Throwable) {
                null
            }
        }
    }

    fun probePort(host: String, port: Int, timeoutMs: Int = DEFAULT_PROBE_TIMEOUT_MS): Map<String, Any?> {
        if (port !in 1..65535) {
            throw BadRequestException("port must be 1..65535")
        }
        val addrs = resolveLoopbackAddresses(host)
        val open = addrs.any { addr -> canConnect(addr, port, timeoutMs) }
        return mapOf("open" to open)
    }

    private fun resolveLoopbackAddresses(rawHost: String): List<InetAddress> {
        val h = rawHost.trim().trimStart('[').trimEnd(']')
        if (h.equals("localhost", ignoreCase = true)) {
            return listOf(
                InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)),
                InetAddress.getByAddress(ByteArray(16).apply { this[15] = 1 }),
            )
        }
        val addr = try {
            InetAddress.getByName(h)
        } catch (e: Throwable) {
            throw BadRequestException("invalid host: $rawHost")
        }
        val isLoopback = when (addr) {
            is Inet4Address -> addr.isLoopbackAddress
            is Inet6Address -> addr.isLoopbackAddress
            else -> false
        }
        if (!isLoopback) {
            throw BadRequestException("host must be a loopback address")
        }
        return listOf(addr)
    }

    private fun canConnect(addr: InetAddress, port: Int, timeoutMs: Int): Boolean {
        return try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress(addr, port), timeoutMs.coerceIn(50, 3000))
                true
            }
        } catch (_: Throwable) {
            false
        }
    }

    fun verifyMade(
        items: List<Map<String, Any?>>,
        store: GuestFileStore,
        homePath: String,
        procDir: File = File("/proc"),
        portProbe: (Int) -> Boolean = { p -> canConnectLoopback(p) },
    ): Map<String, Any?> {
        if (items.size > MAX_MADE_ITEMS) {
            throw TooLargeException("at most $MAX_MADE_ITEMS items per call, got ${items.size}")
        }
        // Validate every item upfront before checking anything (matching made.rs).
        for (item in items) {
            if (!item.containsKey("id")) {
                throw BadRequestException("each item needs an id")
            }
            val rawPath = item["path"]
            val rawPort = item["port"]
            val hasPath = rawPath != null
            val hasPort = rawPort != null
            if (hasPath == hasPort) {
                throw BadRequestException("each item needs exactly one of path and port")
            }
            if (hasPath) {
                if (rawPath !is String) {
                    throw BadRequestException("path must be a string")
                }
                validateMadePath(rawPath, homePath)
            }
            if (hasPort) {
                val p = (rawPort as? Number)?.toInt() ?: -1
                if (p !in 1..65535) {
                    throw BadRequestException("port must be 1..=65535")
                }
            }
        }

        var scanned: List<Listener>? = null
        var scanUnavailable = false

        val results = ArrayList<Map<String, Any?>>(items.size)
        for (item in items) {
            val out = LinkedHashMap<String, Any?>()
            out["id"] = item["id"]
            val rawPath = item["path"] as? String
            if (rawPath != null) {
                out.putAll(store.statForMade(rawPath))
            } else {
                val port = (item["port"] as Number).toInt()
                if (scanned == null && !scanUnavailable) {
                    try {
                        scanned = scanListeners(procDir)
                    } catch (_: UnavailableException) {
                        scanUnavailable = true
                    }
                }
                if (scanned != null) {
                    val onPort = scanned.filter { it.port == port }
                    out["listening"] = onPort.isNotEmpty()
                    val owner = onPort.firstOrNull { it.pid != null }
                    if (owner != null) {
                        out["pid"] = owner.pid
                        if (owner.process != null) {
                            out["process"] = owner.process
                        }
                    }
                } else {
                    out["listening"] = portProbe(port)
                }
            }
            results.add(out)
        }
        return mapOf("results" to results)
    }

    private fun validateMadePath(path: String, homePath: String) {
        if (path.indexOf('\u0000') >= 0) {
            throw BadRequestException("a path contains a NUL byte")
        }
        val resolved = when {
            path == "~" -> homePath
            path.startsWith("~/") -> "$homePath/${path.substring(2)}"
            else -> path
        }
        if (!resolved.startsWith("/")) {
            throw BadRequestException("path \"$path\" is not absolute")
        }
    }

    private fun canConnectLoopback(port: Int, timeoutMs: Int = 300): Boolean {
        val v4 = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
        if (canConnect(v4, port, timeoutMs)) return true
        val v6 = InetAddress.getByAddress(ByteArray(16).apply { this[15] = 1 })
        return canConnect(v6, port, timeoutMs)
    }
}
