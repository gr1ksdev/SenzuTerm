package dev.senzu.term

import android.net.LocalSocket
import android.net.LocalSocketAddress
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.io.OutputStream
import java.net.SocketTimeoutException
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.Locale

/**
 * Pure HTTP/1.0-over-Unix-socket client for ThothDock's Docker Engine API v1.41 subset.
 *
 * Uses a pluggable [SocketTransport] so protocol parsing, NDJSON pull progress,
 * Docker 8-byte multiplexed log/exec framing, and error handling can be tested
 * cleanly in JVM unit tests without an Android device.
 */
class ThothDockClient(
    private val transport: SocketTransport,
) {
    constructor(socketPath: String) : this(AndroidLocalSocketTransport(socketPath))

    interface SocketConnection : Closeable {
        val input: InputStream
        val output: OutputStream
    }

    interface SocketTransport {
        @Throws(IOException::class)
        fun connect(timeoutMs: Int): SocketConnection
    }

    class AndroidLocalSocketTransport(private val socketPath: String) : SocketTransport {
        override fun connect(timeoutMs: Int): SocketConnection {
            val s = LocalSocket()
            try {
                s.connect(LocalSocketAddress(socketPath, LocalSocketAddress.Namespace.FILESYSTEM))
                s.soTimeout = timeoutMs
            } catch (e: IOException) {
                try {
                    s.close()
                } catch (_: IOException) {
                }
                throw e
            }
            return object : SocketConnection {
                override val input: InputStream = s.inputStream
                override val output: OutputStream = s.outputStream
                override fun close() = s.close()
            }
        }
    }

    data class Response(val status: Int, val body: ByteArray) {
        fun text(): String = String(body, StandardCharsets.UTF_8)
    }

    class ApiException(val status: Int, message: String) : IOException(message)

    data class PullProgressEvent(
        val status: String,
        val id: String?,
        val current: Long,
        val total: Long,
    )

    data class ImageDeleteResult(
        val untagged: List<String>,
        val deleted: List<String>,
    )

    data class ExecOutput(
        val exitCode: Int?,
        val stdout: String,
        val stderr: String,
        val truncated: Boolean,
    )

    class LogStream(
        private val conn: SocketConnection,
        private val tty: Boolean,
    ) : Closeable {
        @Throws(IOException::class)
        fun next(): ByteArray? = if (tty) readRaw(conn.input) else nextDemuxFrame(conn.input)?.second

        override fun close() {
            try {
                conn.close()
            } catch (_: IOException) {
            }
        }
    }

    class EventStream(
        private val conn: SocketConnection,
    ) : Closeable {
        private val reader = BufferedReader(InputStreamReader(conn.input, StandardCharsets.UTF_8))

        @Throws(IOException::class)
        fun nextEvent(): JSONObject? {
            while (true) {
                val line = reader.readLine() ?: return null
                val trimmed = line.trim()
                if (trimmed.isEmpty()) continue
                return try {
                    JSONObject(trimmed)
                } catch (_: JSONException) {
                    continue
                }
            }
        }

        override fun close() {
            try {
                conn.close()
            } catch (_: IOException) {
            }
        }
    }

    companion object {
        const val MAX_BODY = 8 shl 20
        const val MAX_HEADER = 64 shl 10
        const val MAX_FRAME = 1 shl 20
        const val MAX_EXEC_CAPTURE_BYTES = 512 shl 10

        private val SAFE_ID_OR_NAME = Regex("^[A-Za-z0-9][A-Za-z0-9_.-]*$")

        fun validateContainerIdOrName(value: String): String {
            val trimmed = value.trim()
            if (trimmed.isEmpty() || !SAFE_ID_OR_NAME.matches(trimmed)) {
                throw IllegalArgumentException("Invalid container identifier: $value")
            }
            return trimmed
        }

        fun validateSimpleName(value: String, kind: String): String {
            val trimmed = value.trim()
            if (trimmed.isEmpty() || !SAFE_ID_OR_NAME.matches(trimmed)) {
                throw IllegalArgumentException("Invalid $kind name: $value")
            }
            return trimmed
        }

        fun urlEncode(value: String): String =
            URLEncoder.encode(value, StandardCharsets.UTF_8.name()).replace("+", "%20")

        fun encodeRequest(
            method: String,
            path: String,
            jsonBody: String? = null,
            extraHeaders: Map<String, String> = emptyMap(),
        ): ByteArray {
            val bodyBytes = jsonBody?.toByteArray(StandardCharsets.UTF_8) ?: ByteArray(0)
            val sb = StringBuilder()
            sb.append(method).append(' ').append(path).append(" HTTP/1.0\r\n")
            sb.append("Host: thothdock\r\n")
            for ((k, v) in extraHeaders) {
                sb.append(k).append(": ").append(v).append("\r\n")
            }
            if (jsonBody != null) {
                sb.append("Content-Type: application/json\r\n")
            }
            sb.append("Content-Length: ").append(bodyBytes.size).append("\r\n\r\n")
            val headBytes = sb.toString().toByteArray(StandardCharsets.US_ASCII)
            val all = ByteArray(headBytes.size + bodyBytes.size)
            System.arraycopy(headBytes, 0, all, 0, headBytes.size)
            System.arraycopy(bodyBytes, 0, all, headBytes.size, bodyBytes.size)
            return all
        }

        @Throws(IOException::class)
        fun readHead(input: InputStream, headersOut: StringBuilder? = null): Int {
            val head = ByteArrayOutputStream()
            var state = 0
            while (state < 4) {
                val b = input.read()
                if (b < 0) throw EOFException("connection closed before response headers ended")
                head.write(b)
                if (head.size() > MAX_HEADER) throw IOException("response headers too large")
                state = when {
                    (state == 0 || state == 2) && b == '\r'.code -> state + 1
                    (state == 1 || state == 3) && b == '\n'.code -> state + 1
                    b == '\r'.code -> 1
                    else -> 0
                }
            }
            val text = head.toString("ISO-8859-1")
            val lines = text.split("\r\n")
            val statusParts = lines[0].split(" ", limit = 3)
            if (statusParts.size < 2 || !statusParts[0].startsWith("HTTP/")) {
                throw IOException("malformed HTTP status line: ${lines[0]}")
            }
            val code = statusParts[1].toIntOrNull()
                ?: throw IOException("malformed HTTP status code: ${statusParts[1]}")
            if (headersOut != null) {
                for (i in 1 until lines.size) {
                    headersOut.append(lines[i].lowercase(Locale.ROOT)).append('\n')
                }
            }
            return code
        }

        @Throws(IOException::class)
        fun parseResponse(input: InputStream): Response {
            val headers = StringBuilder()
            val status = readHead(input, headers)
            val h = headers.toString()
            val body = ByteArrayOutputStream()
            if (h.contains("transfer-encoding: chunked")) {
                while (true) {
                    val line = readAsciiLine(input)
                    val semi = line.indexOf(';')
                    val rawLen = (if (semi >= 0) line.substring(0, semi) else line).trim()
                    val size = rawLen.toLongOrNull(16) ?: throw IOException("malformed chunk size")
                    if (size == 0L) break
                    if (body.size() + size > MAX_BODY) throw IOException("response too large")
                    copyExact(input, body, size)
                    readAsciiLine(input)
                }
            } else {
                var length = -1L
                for (line in h.split("\n")) {
                    if (line.startsWith("content-length:")) {
                        length = line.substring(15).trim().toLongOrNull()
                            ?: throw IOException("malformed Content-Length")
                    }
                }
                if (length > MAX_BODY) throw IOException("response too large")
                if (length >= 0) {
                    copyExact(input, body, length)
                } else {
                    val buf = ByteArray(8192)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        if (body.size() + n > MAX_BODY) throw IOException("response too large")
                        body.write(buf, 0, n)
                    }
                }
            }
            return Response(status, body.toByteArray())
        }

        /**
         * Reads a single Docker Engine multiplexed stream frame `[streamType,0,0,0,BE32(len)]`.
         * Returns `(streamType, payload)` or null cleanly on EOF at a frame boundary.
         */
        @Throws(IOException::class)
        fun nextDemuxFrame(input: InputStream): Pair<Int, ByteArray>? {
            val hdr = ByteArray(8)
            var got = 0
            while (got < 8) {
                val n = input.read(hdr, got, 8 - got)
                if (n < 0) {
                    if (got == 0) return null
                    throw EOFException("truncated stream frame header")
                }
                got += n
            }
            val streamType = hdr[0].toInt() and 0xff
            val size = ((hdr[4].toLong() and 0xffL) shl 24) or
                ((hdr[5].toLong() and 0xffL) shl 16) or
                ((hdr[6].toLong() and 0xffL) shl 8) or
                (hdr[7].toLong() and 0xffL)
            if (size < 0 || size > MAX_FRAME) {
                throw IOException("stream frame of $size bytes refused")
            }
            val payload = ByteArray(size.toInt())
            var off = 0
            while (off < payload.size) {
                val n = input.read(payload, off, payload.size - off)
                if (n < 0) throw EOFException("truncated stream frame payload")
                off += n
            }
            return streamType to payload
        }

        private fun readRaw(input: InputStream): ByteArray? {
            val buf = ByteArray(8192)
            val n = input.read(buf)
            if (n < 0) return null
            return buf.copyOf(n)
        }

        private fun copyExact(input: InputStream, out: ByteArrayOutputStream, count: Long) {
            val buf = ByteArray(8192)
            var remaining = count
            while (remaining > 0) {
                val n = input.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
                if (n < 0) throw EOFException("response body truncated")
                out.write(buf, 0, n)
                remaining -= n
            }
        }

        private fun readAsciiLine(input: InputStream): String {
            val sb = StringBuilder()
            while (true) {
                val b = input.read()
                if (b < 0) throw EOFException("truncated chunked body")
                if (b == '\n'.code) break
                if (b != '\r'.code) sb.append(b.toChar())
                if (sb.length > 64) throw IOException("malformed chunk header")
            }
            return sb.toString()
        }

        fun ensureOk(resp: Response): Response {
            if (resp.status in 200..299) return resp
            var message = "HTTP ${resp.status}"
            try {
                val obj = JSONObject(resp.text())
                val m = obj.optString("message", "")
                if (m.isNotBlank()) message = m
            } catch (_: JSONException) {
            }
            throw ApiException(resp.status, message)
        }
    }

    // ---- Low-level requests --------------------------------------------------

    @Throws(IOException::class)
    fun request(method: String, path: String, jsonBody: String? = null, timeoutMs: Int = 15_000): Response {
        return try {
            requestOnce(method, path, jsonBody, timeoutMs)
        } catch (e: SocketTimeoutException) {
            throw e
        } catch (e: IOException) {
            if (method != "GET") throw e
            requestOnce(method, path, jsonBody, timeoutMs)
        }
    }

    private fun requestOnce(method: String, path: String, jsonBody: String?, timeoutMs: Int): Response {
        transport.connect(timeoutMs).use { conn ->
            conn.output.write(encodeRequest(method, path, jsonBody))
            conn.output.flush()
            return parseResponse(conn.input)
        }
    }

    @Throws(IOException::class)
    fun getObject(path: String, timeoutMs: Int = 8_000): JSONObject {
        val r = ensureOk(request("GET", path, null, timeoutMs))
        return try {
            JSONObject(r.text())
        } catch (e: JSONException) {
            throw IOException("Unreadable JSON object from $path", e)
        }
    }

    @Throws(IOException::class)
    fun getArray(path: String, timeoutMs: Int = 8_000): JSONArray {
        val r = ensureOk(request("GET", path, null, timeoutMs))
        return try {
            JSONArray(r.text())
        } catch (e: JSONException) {
            throw IOException("Unreadable JSON array from $path", e)
        }
    }

    @Throws(IOException::class)
    fun act(method: String, path: String, jsonBody: String? = null, timeoutMs: Int = 30_000) {
        val r = request(method, path, jsonBody, timeoutMs)
        if (r.status == 304) return
        ensureOk(r)
    }

    // ---- System & diagnostics ------------------------------------------------

    fun ping(): Boolean {
        return try {
            val r = requestOnce("GET", "/_ping", null, 2_000)
            r.status == 200
        } catch (_: IOException) {
            false
        }
    }

    @Throws(IOException::class)
    fun version(): JSONObject = getObject("/version")

    @Throws(IOException::class)
    fun info(): JSONObject = getObject("/info")

    @Throws(IOException::class)
    fun processGuard(): JSONObject = getObject("/thothdock/process-guard")

    // ---- Images --------------------------------------------------------------

    @Throws(IOException::class)
    fun listImages(): JSONArray = getArray("/images/json")

    @Throws(IOException::class)
    fun inspectImage(nameOrId: String): JSONObject {
        val ref = nameOrId.trim()
        if (ref.isEmpty() || ref.contains("..")) throw IllegalArgumentException("Invalid image reference: $nameOrId")
        val encoded = ref.split('/').joinToString("/") { urlEncode(it) }
        return getObject("/images/$encoded/json")
    }

    @Throws(IOException::class)
    fun removeImage(nameOrId: String, force: Boolean = false, timeoutMs: Int = 30_000): ImageDeleteResult {
        val ref = nameOrId.trim()
        if (ref.isEmpty() || ref.contains("..")) throw IllegalArgumentException("Invalid image reference: $nameOrId")
        val encoded = ref.split('/').joinToString("/") { urlEncode(it) }
        val q = if (force) "?force=1" else ""
        val resp = ensureOk(request("DELETE", "/images/$encoded$q", null, timeoutMs))
        val text = resp.text().trim()
        if (text.isEmpty()) {
            return ImageDeleteResult(emptyList(), emptyList())
        }
        val untagged = mutableListOf<String>()
        val deleted = mutableListOf<String>()
        try {
            val arr = JSONArray(text)
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val u = obj.optString("Untagged").takeIf { it.isNotBlank() }
                val d = obj.optString("Deleted").takeIf { it.isNotBlank() }
                if (u != null) untagged.add(u)
                if (d != null) deleted.add(d)
            }
        } catch (_: JSONException) {
        }
        return ImageDeleteResult(untagged, deleted)
    }

    /**
     * Pulls [reference] via `POST /images/create?fromImage=...` streaming NDJSON
     * progress events until completion or error.
     */
    @Throws(IOException::class)
    fun pullImage(
        reference: String,
        timeoutMs: Int = 10 * 60_000,
        onProgress: (PullProgressEvent) -> Unit = {},
    ) {
        val trimmed = reference.trim()
        if (trimmed.isEmpty()) throw IllegalArgumentException("Image reference is required")
        val path = "/images/create?fromImage=${urlEncode(trimmed)}"
        transport.connect(timeoutMs).use { conn ->
            conn.output.write(encodeRequest("POST", path, null))
            conn.output.flush()
            val headers = StringBuilder()
            val status = readHead(conn.input, headers)
            if (status !in 200..299) {
                val errBody = ByteArrayOutputStream()
                val buf = ByteArray(4096)
                while (true) {
                    val n = conn.input.read(buf)
                    if (n <= 0) break
                    if (errBody.size() + n > MAX_BODY) break
                    errBody.write(buf, 0, n)
                }
                ensureOk(Response(status, errBody.toByteArray()))
                return
            }

            val reader = BufferedReader(InputStreamReader(conn.input, StandardCharsets.UTF_8))
            while (true) {
                val line = reader.readLine() ?: break
                val t = line.trim()
                if (t.isEmpty()) continue
                val obj = try {
                    JSONObject(t)
                } catch (_: JSONException) {
                    continue
                }
                val errMsg = obj.optJSONObject("errorDetail")?.optString("message")
                    ?.takeIf { it.isNotBlank() }
                    ?: obj.optString("error").takeIf { it.isNotBlank() }
                if (errMsg != null) {
                    throw ApiException(500, errMsg)
                }
                val progressDetail = obj.optJSONObject("progressDetail")
                onProgress(
                    PullProgressEvent(
                        status = obj.optString("status", ""),
                        id = obj.optString("id").takeIf { it.isNotBlank() },
                        current = progressDetail?.optLong("current", 0L) ?: 0L,
                        total = progressDetail?.optLong("total", 0L) ?: 0L,
                    ),
                )
            }
        }
    }

    // ---- Containers ----------------------------------------------------------

    @Throws(IOException::class)
    fun listContainers(all: Boolean = true): JSONArray =
        getArray("/containers/json?all=${if (all) "1" else "0"}")

    @Throws(IOException::class)
    fun inspectContainer(idOrName: String): JSONObject =
        getObject("/containers/${validateContainerIdOrName(idOrName)}/json")

    @Throws(IOException::class)
    fun createContainer(name: String?, body: JSONObject): JSONObject {
        val query = if (!name.isNullOrBlank()) {
            "?name=${urlEncode(validateSimpleName(name, "container"))}"
        } else {
            ""
        }
        val r = ensureOk(request("POST", "/containers/create$query", body.toString(), 60_000))
        return try {
            JSONObject(r.text())
        } catch (e: JSONException) {
            throw IOException("Unreadable create container response", e)
        }
    }

    @Throws(IOException::class)
    fun startContainer(idOrName: String) {
        act("POST", "/containers/${validateContainerIdOrName(idOrName)}/start", null, 30_000)
    }

    @Throws(IOException::class)
    fun stopContainer(idOrName: String, timeoutSeconds: Int = 10) {
        act("POST", "/containers/${validateContainerIdOrName(idOrName)}/stop?t=$timeoutSeconds", null, (timeoutSeconds + 20) * 1000)
    }

    @Throws(IOException::class)
    fun restartContainer(idOrName: String, timeoutSeconds: Int = 10) {
        act("POST", "/containers/${validateContainerIdOrName(idOrName)}/restart?t=$timeoutSeconds", null, (timeoutSeconds + 30) * 1000)
    }

    @Throws(IOException::class)
    fun killContainer(idOrName: String, signal: String = "SIGKILL") {
        act("POST", "/containers/${validateContainerIdOrName(idOrName)}/kill?signal=${urlEncode(signal)}", null, 20_000)
    }

    @Throws(IOException::class)
    fun removeContainer(idOrName: String, force: Boolean = false, timeoutMs: Int = 30_000) {
        val q = if (force) "?force=1" else ""
        act("DELETE", "/containers/${validateContainerIdOrName(idOrName)}$q", null, timeoutMs)
    }

    @Throws(IOException::class)
    fun pruneContainers(): JSONObject {
        val r = ensureOk(request("POST", "/containers/prune", null, 30_000))
        return JSONObject(r.text())
    }

    // ---- Logs ----------------------------------------------------------------

    @Throws(IOException::class)
    fun getContainerLogs(idOrName: String, tail: Int = 300, timestamps: Boolean = false): String {
        val safeId = validateContainerIdOrName(idOrName)
        val info = inspectContainer(safeId)
        val tty = info.optJSONObject("Config")?.optBoolean("Tty") ?: false
        val path = "/containers/$safeId/logs?stdout=1&stderr=1&follow=0&tail=$tail&timestamps=${if (timestamps) "1" else "0"}"
        val out = ByteArrayOutputStream()
        transport.connect(15_000).use { conn ->
            conn.output.write(encodeRequest("GET", path, null))
            conn.output.flush()
            val status = readHead(conn.input, null)
            if (status != 200) {
                val errResp = parseErrorBodyAfterHead(status, conn.input)
                ensureOk(errResp)
            }
            if (tty) {
                val buf = ByteArray(8192)
                while (true) {
                    val n = conn.input.read(buf)
                    if (n < 0) break
                    val take = minOf(n, MAX_EXEC_CAPTURE_BYTES - out.size())
                    if (take > 0) out.write(buf, 0, take)
                    if (out.size() >= MAX_EXEC_CAPTURE_BYTES) break
                }
            } else {
                while (true) {
                    val frame = nextDemuxFrame(conn.input) ?: break
                    val payload = frame.second
                    val take = minOf(payload.size, MAX_EXEC_CAPTURE_BYTES - out.size())
                    if (take > 0) out.write(payload, 0, take)
                    if (out.size() >= MAX_EXEC_CAPTURE_BYTES) break
                }
            }
        }
        return String(out.toByteArray(), StandardCharsets.UTF_8)
    }

    @Throws(IOException::class)
    fun openLogStream(idOrName: String, tail: Int = 200, timestamps: Boolean = false): LogStream {
        val safeId = validateContainerIdOrName(idOrName)
        val tty = try {
            inspectContainer(safeId).optJSONObject("Config")?.optBoolean("Tty") ?: false
        } catch (_: IOException) {
            false
        }
        val conn = transport.connect(0)
        try {
            val path = "/containers/$safeId/logs?stdout=1&stderr=1&follow=1&tail=$tail&timestamps=${if (timestamps) "1" else "0"}"
            conn.output.write(encodeRequest("GET", path, null))
            conn.output.flush()
            val status = readHead(conn.input, null)
            if (status != 200) {
                val errResp = parseErrorBodyAfterHead(status, conn.input)
                ensureOk(errResp)
            }
            return LogStream(conn, tty)
        } catch (e: IOException) {
            try {
                conn.close()
            } catch (_: IOException) {
            }
            throw e
        }
    }

    // ---- Exec ----------------------------------------------------------------

    /**
     * Runs [cmd] inside running container [idOrName] using Docker Engine's
     * `/containers/{id}/exec`, `/exec/{id}/start`, and `/exec/{id}/json` endpoints.
     */
    @Throws(IOException::class)
    fun execCommand(
        idOrName: String,
        cmd: List<String>,
        workingDir: String? = null,
        user: String? = null,
        env: List<String> = emptyList(),
        timeoutMs: Int = 60_000,
    ): ExecOutput {
        val safeId = validateContainerIdOrName(idOrName)
        if (cmd.isEmpty()) throw IllegalArgumentException("Exec command is required")

        val createBody = JSONObject().apply {
            put("AttachStdin", false)
            put("AttachStdout", true)
            put("AttachStderr", true)
            put("Tty", false)
            put("Cmd", JSONArray(cmd))
            if (!workingDir.isNullOrBlank()) put("WorkingDir", workingDir.trim())
            if (!user.isNullOrBlank()) put("User", user.trim())
            if (env.isNotEmpty()) put("Env", JSONArray(env))
        }
        val created = ensureOk(
            request("POST", "/containers/$safeId/exec", createBody.toString(), 15_000),
        )
        val execId = try {
            JSONObject(created.text()).getString("Id")
        } catch (e: JSONException) {
            throw IOException("Invalid exec creation response", e)
        }

        val stdout = ByteArrayOutputStream()
        val stderr = ByteArrayOutputStream()
        var truncated = false

        val startBody = JSONObject().apply {
            put("Detach", false)
            put("Tty", false)
        }
        transport.connect(timeoutMs).use { conn ->
            conn.output.write(
                encodeRequest(
                    method = "POST",
                    path = "/exec/$execId/start",
                    jsonBody = startBody.toString(),
                    extraHeaders = mapOf("Connection" to "Upgrade", "Upgrade" to "tcp"),
                ),
            )
            conn.output.flush()
            val status = readHead(conn.input, null)
            if (status != 101 && status != 200) {
                val errResp = parseErrorBodyAfterHead(status, conn.input)
                ensureOk(errResp)
            }
            while (true) {
                val frame = nextDemuxFrame(conn.input) ?: break
                val (streamType, payload) = frame
                val target = if (streamType == 2) stderr else stdout
                val remaining = MAX_EXEC_CAPTURE_BYTES - target.size()
                if (remaining > 0) {
                    val take = minOf(remaining, payload.size)
                    target.write(payload, 0, take)
                    if (take < payload.size) truncated = true
                } else {
                    truncated = true
                }
            }
        }

        val exitCode = try {
            val inspect = getObject("/exec/$execId/json", timeoutMs = 10_000)
            if (inspect.isNull("ExitCode")) null else inspect.getInt("ExitCode")
        } catch (_: IOException) {
            null
        }

        return ExecOutput(
            exitCode = exitCode,
            stdout = String(stdout.toByteArray(), StandardCharsets.UTF_8),
            stderr = String(stderr.toByteArray(), StandardCharsets.UTF_8),
            truncated = truncated,
        )
    }

    // ---- Volumes -------------------------------------------------------------

    @Throws(IOException::class)
    fun listVolumes(): JSONObject = getObject("/volumes")

    @Throws(IOException::class)
    fun inspectVolume(name: String): JSONObject =
        getObject("/volumes/${validateSimpleName(name, "volume")}")

    @Throws(IOException::class)
    fun createVolume(name: String?, labels: Map<String, String> = emptyMap()): JSONObject {
        val body = JSONObject().apply {
            if (!name.isNullOrBlank()) put("Name", validateSimpleName(name, "volume"))
            if (labels.isNotEmpty()) put("Labels", JSONObject(labels))
        }
        val r = ensureOk(request("POST", "/volumes/create", body.toString(), 15_000))
        return JSONObject(r.text())
    }

    @Throws(IOException::class)
    fun removeVolume(name: String, force: Boolean = false, timeoutMs: Int = 20_000) {
        val safeName = validateSimpleName(name, "volume")
        val q = if (force) "?force=1" else ""
        act("DELETE", "/volumes/$safeName$q", null, timeoutMs)
    }

    @Throws(IOException::class)
    fun pruneVolumes(): JSONObject {
        val r = ensureOk(request("POST", "/volumes/prune", null, 20_000))
        return JSONObject(r.text())
    }

    // ---- Networks ------------------------------------------------------------

    @Throws(IOException::class)
    fun listNetworks(): JSONArray = getArray("/networks")

    @Throws(IOException::class)
    fun createNetwork(name: String, attachable: Boolean = true): JSONObject {
        val body = JSONObject().apply {
            put("Name", validateSimpleName(name, "network"))
            put("Attachable", attachable)
        }
        val r = ensureOk(request("POST", "/networks/create", body.toString(), 15_000))
        return JSONObject(r.text())
    }

    @Throws(IOException::class)
    fun removeNetwork(idOrName: String) {
        act("DELETE", "/networks/${validateSimpleName(idOrName, "network")}", null, 15_000)
    }

    // ---- Events stream -------------------------------------------------------

    @Throws(IOException::class)
    fun openEventStream(): EventStream {
        val conn = transport.connect(0)
        try {
            conn.output.write(encodeRequest("GET", "/events", null))
            conn.output.flush()
            val status = readHead(conn.input, null)
            if (status != 200) {
                val errResp = parseErrorBodyAfterHead(status, conn.input)
                ensureOk(errResp)
            }
            return EventStream(conn)
        } catch (e: IOException) {
            try {
                conn.close()
            } catch (_: IOException) {
            }
            throw e
        }
    }

    private fun parseErrorBodyAfterHead(status: Int, input: InputStream): Response {
        val buf = ByteArrayOutputStream()
        val tmp = ByteArray(4096)
        while (true) {
            val n = try {
                input.read(tmp)
            } catch (_: IOException) {
                -1
            }
            if (n <= 0) break
            if (buf.size() + n > 64 * 1024) break
            buf.write(tmp, 0, n)
        }
        return Response(status, buf.toByteArray())
    }
}
