package dev.senzu.term

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.thothterm.dock.ThothDock
import com.thothterm.linux.RootfsManager
import com.thothterm.logging.LogCategory
import com.thothterm.logging.ThothLog
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.SocketTimeoutException
import java.nio.charset.StandardCharsets
import java.util.LinkedHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Application-scoped bridge between SenzuTerm's Flutter UI and the local
 * ThothDock container engine API ([ThothDock] + [ThothDockClient]).
 */
class ThothDockController private constructor(private val appContext: Context) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val DOCK_CHANNEL = "dev.senzu.term/dock"
        const val DOCK_EVENTS_CHANNEL = "dev.senzu.term/dock_events"
        private const val PULL_PROGRESS_MIN_INTERVAL_MS = 100L

        @Volatile
        private var instance: ThothDockController? = null

        fun init(context: Context): ThothDockController {
            return instance ?: synchronized(this) {
                instance ?: ThothDockController(context.applicationContext).also {
                    instance = it
                }
            }
        }

        fun get(): ThothDockController {
            return instance ?: throw IllegalStateException("ThothDockController not initialized")
        }

        internal fun jsonToMap(obj: JSONObject): Map<String, Any?> {
            val out = LinkedHashMap<String, Any?>(obj.length())
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                out[k] = jsonValue(obj.get(k))
            }
            return out
        }

        internal fun jsonToList(arr: JSONArray): List<Any?> {
            val out = ArrayList<Any?>(arr.length())
            for (i in 0 until arr.length()) {
                out.add(jsonValue(arr.get(i)))
            }
            return out
        }

        internal data class MappedError(
            val code: String,
            val message: String,
            val details: Any? = null,
        )

        internal fun mapClientError(e: Throwable): MappedError = when (e) {
            is ThothDockClient.ApiException -> {
                val code = when (e.status) {
                    404 -> "not_found"
                    409 -> "conflict"
                    501 -> "unsupported"
                    in 400..499 -> "invalid_request"
                    else -> "dock_error"
                }
                MappedError(
                    code = code,
                    message = e.message ?: "Container engine error",
                    details = mapOf("httpStatus" to e.status),
                )
            }
            is IllegalArgumentException -> MappedError(
                code = "invalid_request",
                message = e.message ?: "Invalid argument",
            )
            is SocketTimeoutException -> MappedError(
                code = "timeout",
                message = e.message ?: "Container operation timed out",
                details = mapOf("timeout" to true),
            )
            is IOException -> MappedError(
                code = "dock_io",
                message = e.message ?: "Failed to reach container engine",
            )
            else -> MappedError(
                code = "dock_error",
                message = e.message ?: "Unexpected container engine error",
            )
        }

        private fun jsonValue(value: Any?): Any? = when (value) {
            null, JSONObject.NULL -> null
            is JSONObject -> jsonToMap(value)
            is JSONArray -> jsonToList(value)
            else -> value
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newCachedThreadPool { r ->
        Thread(r, "SenzuTerm-dock-io").apply { isDaemon = true }
    }

    private var activeMessenger: BinaryMessenger? = null
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    private val streamLock = Any()
    private var activeLogStream: ThothDockClient.LogStream? = null
    private var activeLogThread: Thread? = null
    private val logGeneration = AtomicLong(0)

    private var activeEventStream: ThothDockClient.EventStream? = null
    private var activeEventThread: Thread? = null
    private val eventGeneration = AtomicLong(0)

    private val dockListener = ThothDock.Listener { status ->
        mainHandler.post {
            emitEvent("dock.status", buildStatusOnlyMap(status))
            if (status == ThothDock.Status.RUNNING && eventSink != null) {
                ensureDockerEventsLoop()
            } else if (status != ThothDock.Status.RUNNING) {
                stopDockerEventsLoop()
            }
        }
    }

    init {
        ThothDock.getIfInitialized()?.addListener(dockListener)
    }

    fun attach(messenger: BinaryMessenger) {
        if (activeMessenger === messenger) return
        detach(activeMessenger)
        activeMessenger = messenger
        methodChannel = MethodChannel(messenger, DOCK_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(messenger, DOCK_EVENTS_CHANNEL).also {
            it.setStreamHandler(this)
        }
    }

    fun detach(messenger: BinaryMessenger?) {
        if (messenger == null || activeMessenger !== messenger) return
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        methodChannel = null
        eventChannel = null
        eventSink = null
        stopLogStreamInternal()
        stopDockerEventsLoop()
        activeMessenger = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        val dock = ThothDock.getIfInitialized()
        if (dock != null) {
            emitEvent("dock.status", buildStatusOnlyMap(dock.status()))
            if (dock.status() == ThothDock.Status.RUNNING) {
                ensureDockerEventsLoop()
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
        stopLogStreamInternal()
        stopDockerEventsLoop()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> handleGetStatus(result)
            "start" -> handleStart(result)
            "stop" -> handleStop(result)
            "getInfo" -> runClientCall(result) { client ->
                val guardObj = try {
                    jsonToMap(client.processGuard())
                } catch (_: IOException) {
                    null
                }
                mapOf(
                    "version" to jsonToMap(client.version()),
                    "info" to jsonToMap(client.info()),
                    "processGuard" to guardObj,
                )
            }
            "listImages" -> runClientCall(result) { client ->
                mapOf("images" to jsonToList(client.listImages()))
            }
            "pullImage" -> handlePullImage(call, result)
            "inspectImage" -> {
                val name = call.argument<String>("name") ?: ""
                runClientCall(result) { client -> jsonToMap(client.inspectImage(name)) }
            }
            "removeImage" -> {
                val name = call.argument<String>("name") ?: ""
                val force = call.argument<Boolean>("force") ?: false
                runClientCall(result) { client ->
                    val res = client.removeImage(name, force)
                    mapOf(
                        "untagged" to res.untagged,
                        "deleted" to res.deleted,
                    )
                }
            }
            "listContainers" -> {
                val all = call.argument<Boolean>("all") ?: true
                runClientCall(result) { client ->
                    mapOf("containers" to jsonToList(client.listContainers(all)))
                }
            }
            "createContainer" -> handleCreateContainer(call, result)
            "inspectContainer" -> {
                val id = call.argument<String>("id") ?: ""
                runClientCall(result) { client -> jsonToMap(client.inspectContainer(id)) }
            }
            "startContainer" -> {
                val id = call.argument<String>("id") ?: ""
                runClientCall(result) { client ->
                    client.startContainer(id)
                    emptyMap<String, Any?>()
                }
            }
            "stopContainer" -> {
                val id = call.argument<String>("id") ?: ""
                val timeout = (call.argument<Number>("timeout")?.toInt() ?: 10).coerceIn(0, 120)
                runClientCall(result) { client ->
                    client.stopContainer(id, timeout)
                    emptyMap<String, Any?>()
                }
            }
            "restartContainer" -> {
                val id = call.argument<String>("id") ?: ""
                val timeout = (call.argument<Number>("timeout")?.toInt() ?: 10).coerceIn(0, 120)
                runClientCall(result) { client ->
                    client.restartContainer(id, timeout)
                    emptyMap<String, Any?>()
                }
            }
            "killContainer" -> {
                val id = call.argument<String>("id") ?: ""
                val signal = call.argument<String>("signal") ?: "SIGKILL"
                runClientCall(result) { client ->
                    client.killContainer(id, signal)
                    emptyMap<String, Any?>()
                }
            }
            "removeContainer" -> {
                val id = call.argument<String>("id") ?: ""
                val force = call.argument<Boolean>("force") ?: false
                runClientCall(result) { client ->
                    client.removeContainer(id, force)
                    emptyMap<String, Any?>()
                }
            }
            "pruneContainers" -> runClientCall(result) { client ->
                jsonToMap(client.pruneContainers())
            }
            "getContainerLogs" -> {
                val id = call.argument<String>("id") ?: ""
                val tail = (call.argument<Number>("tail")?.toInt() ?: 300).coerceIn(1, 2000)
                val timestamps = call.argument<Boolean>("timestamps") ?: false
                runClientCall(result) { client ->
                    mapOf("logs" to client.getContainerLogs(id, tail, timestamps))
                }
            }
            "startLogStream" -> handleStartLogStream(call, result)
            "stopLogStream" -> {
                stopLogStreamInternal()
                result.success(emptyMap<String, Any?>())
            }
            "execContainer" -> handleExecContainer(call, result)
            "listVolumes" -> runClientCall(result) { client ->
                jsonToMap(client.listVolumes())
            }
            "inspectVolume" -> {
                val name = call.argument<String>("name") ?: ""
                runClientCall(result) { client ->
                    jsonToMap(client.inspectVolume(name))
                }
            }
            "createVolume" -> {
                val name = call.argument<String>("name")
                @Suppress("UNCHECKED_CAST")
                val labels = call.argument<Map<String, String>>("labels") ?: emptyMap()
                runClientCall(result) { client ->
                    jsonToMap(client.createVolume(name, labels))
                }
            }
            "removeVolume" -> {
                val name = call.argument<String>("name") ?: ""
                val force = call.argument<Boolean>("force") ?: false
                runClientCall(result) { client ->
                    client.removeVolume(name, force)
                    emptyMap<String, Any?>()
                }
            }
            "pruneVolumes" -> runClientCall(result) { client ->
                jsonToMap(client.pruneVolumes())
            }
            "listNetworks" -> runClientCall(result) { client ->
                mapOf("networks" to jsonToList(client.listNetworks()))
            }
            "createNetwork" -> {
                val name = call.argument<String>("name") ?: ""
                val attachable = call.argument<Boolean>("attachable") ?: true
                runClientCall(result) { client ->
                    jsonToMap(client.createNetwork(name, attachable))
                }
            }
            "removeNetwork" -> {
                val id = call.argument<String>("id") ?: ""
                runClientCall(result) { client ->
                    client.removeNetwork(id)
                    emptyMap<String, Any?>()
                }
            }
            else -> result.notImplemented()
        }
    }

    // ---- Handlers ------------------------------------------------------------

    private fun handleGetStatus(result: MethodChannel.Result) {
        ioExecutor.execute {
            val dock = ThothDock.getIfInitialized()
            if (dock == null) {
                mainHandler.post {
                    result.success(
                        mapOf(
                            "bundled" to false,
                            "status" to "ABSENT",
                            "socketPath" to "",
                            "rootfsReady" to false,
                        ),
                    )
                }
                return@execute
            }
            val map = LinkedHashMap<String, Any?>(buildStatusOnlyMap(dock.status()))
            if (dock.status() == ThothDock.Status.RUNNING) {
                val client = ThothDockClient(dock.socketPath())
                try {
                    map["version"] = jsonToMap(client.version())
                } catch (_: IOException) {
                }
                try {
                    map["info"] = jsonToMap(client.info())
                } catch (_: IOException) {
                }
                try {
                    map["processGuard"] = jsonToMap(client.processGuard())
                } catch (_: IOException) {
                }
            }
            mainHandler.post { result.success(map) }
        }
    }

    private fun handleStart(result: MethodChannel.Result) {
        val dock = ThothDock.getIfInitialized()
        if (dock == null || !dock.isBundled) {
            result.error("dock_absent", "Container engine binaries are not bundled in this build.", null)
            return
        }
        val rootfs = RootfsManager.get()
        if (!rootfs.isSupportedDevice) {
            result.error("unsupported_device", "Containers requires an ARM64 (arm64-v8a) device.", null)
            return
        }
        if (!rootfs.isReady) {
            result.error("runtime_not_ready", "Debian 13 runtime must be ready before starting containers.", null)
            return
        }
        LocalRuntimeController.get().ensureDockServiceRunning()
        result.success(buildStatusOnlyMap(dock.status()))
    }

    private fun handleStop(result: MethodChannel.Result) {
        LocalRuntimeController.get().stopDockService()
        val dock = ThothDock.getIfInitialized()
        result.success(buildStatusOnlyMap(dock?.status() ?: ThothDock.Status.ABSENT))
    }

    private fun handlePullImage(call: MethodCall, result: MethodChannel.Result) {
        val reference = call.argument<String>("reference")?.trim() ?: ""
        if (reference.isEmpty()) {
            result.error("invalid_request", "Image reference is required.", null)
            return
        }
        runClientCall(result) { client ->
            var lastEmitAt = 0L
            var lastStatus = ""
            client.pullImage(reference) { p ->
                val now = System.currentTimeMillis()
                val statusChanged = p.status != lastStatus
                if (statusChanged || now - lastEmitAt >= PULL_PROGRESS_MIN_INTERVAL_MS) {
                    lastEmitAt = now
                    lastStatus = p.status
                    emitEvent(
                        "dock.pull_progress",
                        mapOf(
                            "reference" to reference,
                            "status" to p.status,
                            "layerId" to p.id,
                            "current" to p.current,
                            "total" to p.total,
                        ),
                    )
                }
            }
            emitEvent(
                "dock.pull_progress",
                mapOf(
                    "reference" to reference,
                    "status" to "Completed",
                    "done" to true,
                ),
            )
            mapOf("reference" to reference, "status" to "pulled")
        }
    }

    private fun handleCreateContainer(call: MethodCall, result: MethodChannel.Result) {
        val image = call.argument<String>("image")?.trim() ?: ""
        if (image.isEmpty()) {
            result.error("invalid_request", "Image is required.", null)
            return
        }
        val name = call.argument<String>("name")?.trim()?.takeIf { it.isNotEmpty() }
        val cmd = call.argument<List<String>>("cmd")?.filter { it.isNotEmpty() }
        val entrypoint = call.argument<List<String>>("entrypoint")?.filter { it.isNotEmpty() }
        val env = call.argument<List<String>>("env")?.filter { it.isNotBlank() }
        val workingDir = call.argument<String>("workingDir")?.trim()?.takeIf { it.isNotEmpty() }
        val user = call.argument<String>("user")?.trim()?.takeIf { it.isNotEmpty() }
        val hostname = call.argument<String>("hostname")?.trim()?.takeIf { it.isNotEmpty() }
        val tty = call.argument<Boolean>("tty") ?: false
        val openStdin = call.argument<Boolean>("openStdin") ?: false
        val binds = call.argument<List<String>>("binds")?.filter { it.isNotBlank() } ?: emptyList()
        val ports = call.argument<List<String>>("ports")?.filter { it.isNotBlank() } ?: emptyList()
        val networkMode = call.argument<String>("networkMode")?.trim()?.takeIf { it.isNotEmpty() }
        val restartPolicy = call.argument<String>("restartPolicy")?.trim()?.takeIf { it.isNotEmpty() }
        val autoRemove = call.argument<Boolean>("autoRemove") ?: false

        runClientCall(result) { client ->
            val exposedPorts = JSONObject()
            val portBindings = JSONObject()
            for (spec in ports) {
                val parsed = parsePortSpec(spec)
                exposedPorts.put(parsed.containerKey, JSONObject())
                val list = portBindings.optJSONArray(parsed.containerKey) ?: JSONArray().also {
                    portBindings.put(parsed.containerKey, it)
                }
                list.put(
                    JSONObject().apply {
                        put("HostIp", parsed.hostIp)
                        put("HostPort", parsed.hostPort)
                    },
                )
            }

            val hostConfig = JSONObject().apply {
                if (binds.isNotEmpty()) put("Binds", JSONArray(binds))
                if (portBindings.length() > 0) put("PortBindings", portBindings)
                if (networkMode != null) put("NetworkMode", networkMode)
                if (restartPolicy != null && restartPolicy != "no") {
                    put(
                        "RestartPolicy",
                        JSONObject().apply {
                            put("Name", restartPolicy)
                            put("MaximumRetryCount", if (restartPolicy == "on-failure") 5 else 0)
                        },
                    )
                }
                put("AutoRemove", autoRemove)
            }

            val body = JSONObject().apply {
                put("Image", image)
                if (!cmd.isNullOrEmpty()) put("Cmd", JSONArray(cmd))
                if (!entrypoint.isNullOrEmpty()) put("Entrypoint", JSONArray(entrypoint))
                if (!env.isNullOrEmpty()) put("Env", JSONArray(env))
                if (workingDir != null) put("WorkingDir", workingDir)
                if (user != null) put("User", user)
                if (hostname != null) put("Hostname", hostname)
                put("Tty", tty)
                put("OpenStdin", openStdin)
                if (exposedPorts.length() > 0) put("ExposedPorts", exposedPorts)
                put("HostConfig", hostConfig)
            }

            val resp = client.createContainer(name, body)
            jsonToMap(resp)
        }
    }

    private fun handleExecContainer(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id")?.trim() ?: ""
        val cmd = call.argument<List<String>>("cmd")?.filter { it.isNotEmpty() } ?: emptyList()
        val workingDir = call.argument<String>("workingDir")?.trim()?.takeIf { it.isNotEmpty() }
        val user = call.argument<String>("user")?.trim()?.takeIf { it.isNotEmpty() }
        val env = call.argument<List<String>>("env")?.filter { it.isNotBlank() } ?: emptyList()
        runClientCall(result) { client ->
            val out = client.execCommand(
                idOrName = id,
                cmd = cmd,
                workingDir = workingDir,
                user = user,
                env = env,
            )
            mapOf(
                "exitCode" to out.exitCode,
                "stdout" to out.stdout,
                "stderr" to out.stderr,
                "truncated" to out.truncated,
            )
        }
    }

    private fun handleStartLogStream(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id")?.trim() ?: ""
        val tail = (call.argument<Number>("tail")?.toInt() ?: 200).coerceIn(1, 2000)
        val timestamps = call.argument<Boolean>("timestamps") ?: false
        val dock = ThothDock.getIfInitialized()
        if (dock == null || !dock.isBundled || dock.status() != ThothDock.Status.RUNNING) {
            result.error("dock_unavailable", "Container engine is not running.", null)
            return
        }
        try {
            ThothDockClient.validateContainerIdOrName(id)
        } catch (e: IllegalArgumentException) {
            result.error("invalid_request", e.message, null)
            return
        }

        stopLogStreamInternal()
        val gen = logGeneration.incrementAndGet()
        val t = Thread({
            val client = ThothDockClient(dock.socketPath())
            var stream: ThothDockClient.LogStream? = null
            try {
                stream = client.openLogStream(id, tail, timestamps)
                synchronized(streamLock) {
                    if (logGeneration.get() != gen) {
                        stream.close()
                        return@Thread
                    }
                    activeLogStream = stream
                }
                while (logGeneration.get() == gen && !Thread.currentThread().isInterrupted) {
                    val chunk = stream.next() ?: break
                    if (chunk.isNotEmpty()) {
                        emitEvent(
                            "dock.log_chunk",
                            mapOf(
                                "containerId" to id,
                                "text" to String(chunk, StandardCharsets.UTF_8),
                            ),
                        )
                    }
                }
            } catch (e: IOException) {
                if (logGeneration.get() == gen && !Thread.currentThread().isInterrupted) {
                    emitEvent(
                        "dock.log_error",
                        mapOf(
                            "containerId" to id,
                            "message" to (e.message ?: "Log stream closed"),
                        ),
                    )
                }
            } finally {
                stream?.close()
                synchronized(streamLock) {
                    if (activeLogStream === stream) activeLogStream = null
                }
            }
        }, "SenzuTerm-dock-logs")
        t.isDaemon = true
        synchronized(streamLock) {
            activeLogThread = t
        }
        t.start()
        result.success(emptyMap<String, Any?>())
    }

    private fun stopLogStreamInternal() {
        logGeneration.incrementAndGet()
        synchronized(streamLock) {
            activeLogStream?.close()
            activeLogStream = null
            activeLogThread?.interrupt()
            activeLogThread = null
        }
    }

    private fun ensureDockerEventsLoop() {
        val dock = ThothDock.getIfInitialized() ?: return
        if (dock.status() != ThothDock.Status.RUNNING) return
        synchronized(streamLock) {
            if (activeEventThread?.isAlive == true) return
            val gen = eventGeneration.incrementAndGet()
            val t = Thread({
                val client = ThothDockClient(dock.socketPath())
                var stream: ThothDockClient.EventStream? = null
                try {
                    stream = client.openEventStream()
                    synchronized(streamLock) {
                        if (eventGeneration.get() != gen) {
                            stream.close()
                            return@Thread
                        }
                        activeEventStream = stream
                    }
                    while (eventGeneration.get() == gen && !Thread.currentThread().isInterrupted) {
                        val ev = stream.nextEvent() ?: break
                        emitEvent(
                            "dock.event",
                            mapOf("payload" to jsonToMap(ev)),
                        )
                    }
                } catch (_: IOException) {
                    // Normal when daemon stops or EventSink cancels.
                } finally {
                    stream?.close()
                    synchronized(streamLock) {
                        if (activeEventStream === stream) activeEventStream = null
                        if (activeEventThread === Thread.currentThread()) activeEventThread = null
                    }
                }
            }, "SenzuTerm-dock-events")
            t.isDaemon = true
            activeEventThread = t
            t.start()
        }
    }

    private fun stopDockerEventsLoop() {
        eventGeneration.incrementAndGet()
        synchronized(streamLock) {
            activeEventStream?.close()
            activeEventStream = null
            activeEventThread?.interrupt()
            activeEventThread = null
        }
    }

    // ---- Helpers -------------------------------------------------------------

    private fun runClientCall(result: MethodChannel.Result, block: (ThothDockClient) -> Any?) {
        val dock = ThothDock.getIfInitialized()
        if (dock == null || !dock.isBundled) {
            result.error("dock_absent", "Container engine is not bundled in this build.", null)
            return
        }
        val status = dock.status()
        if (status != ThothDock.Status.RUNNING) {
            result.error("dock_not_running", "Container engine is ${status.name.lowercase()}.", null)
            return
        }
        val client = ThothDockClient(dock.socketPath())
        ioExecutor.execute {
            try {
                val value = block(client)
                mainHandler.post { result.success(value) }
            } catch (e: Throwable) {
                val mapped = mapClientError(e)
                when (e) {
                    is ThothDockClient.ApiException ->
                        ThothLog.w(LogCategory.RUNTIME, "ThothDock API error ${e.status}: ${e.message}")
                    is SocketTimeoutException ->
                        ThothLog.w(LogCategory.RUNTIME, "ThothDock timeout: ${e.message}")
                    is IOException ->
                        ThothLog.w(LogCategory.RUNTIME, "ThothDock I/O error: ${e.message}")
                    is IllegalArgumentException -> {}
                    else ->
                        ThothLog.e(LogCategory.RUNTIME, "ThothDock unexpected error", e)
                }
                mainHandler.post { result.error(mapped.code, mapped.message, mapped.details) }
            }
        }
    }

    private fun buildStatusOnlyMap(status: ThothDock.Status): Map<String, Any?> {
        val dock = ThothDock.getIfInitialized()
        val rootfsReady = try {
            RootfsManager.get().isReady
        } catch (_: Throwable) {
            false
        }
        return mapOf(
            "bundled" to (dock?.isBundled ?: false),
            "status" to status.name,
            "socketPath" to (dock?.socketPath() ?: ""),
            "rootfsReady" to rootfsReady,
        )
    }

    private fun emitEvent(type: String, payload: Map<String, Any?> = emptyMap()) {
        if (eventSink == null) return
        val event = LinkedHashMap<String, Any?>(payload.size + 1)
        event["event"] = type
        event.putAll(payload)
        if (Looper.myLooper() == Looper.getMainLooper()) {
            eventSink?.success(event)
        } else {
            mainHandler.post { eventSink?.success(event) }
        }
    }

    private data class ParsedPort(val hostIp: String, val hostPort: String, val containerKey: String)

    private fun parsePortSpec(raw: String): ParsedPort {
        val trimmed = raw.trim()
        val slashIdx = trimmed.indexOf('/')
        val proto = if (slashIdx >= 0) trimmed.substring(slashIdx + 1).lowercase().ifEmpty { "tcp" } else "tcp"
        val main = if (slashIdx >= 0) trimmed.substring(0, slashIdx) else trimmed
        val parts = main.split(':')
        return when (parts.size) {
            2 -> {
                val hostPort = parts[0].trim()
                val containerPort = parts[1].trim()
                validatePortNumber(hostPort)
                validatePortNumber(containerPort)
                ParsedPort("127.0.0.1", hostPort, "$containerPort/$proto")
            }
            3 -> {
                val hostIp = parts[0].trim().ifEmpty { "127.0.0.1" }
                val hostPort = parts[1].trim()
                val containerPort = parts[2].trim()
                validatePortNumber(hostPort)
                validatePortNumber(containerPort)
                ParsedPort(hostIp, hostPort, "$containerPort/$proto")
            }
            else -> throw IllegalArgumentException("Invalid port mapping '$raw' (use host:container, e.g. 8080:80)")
        }
    }

    private fun validatePortNumber(raw: String) {
        val n = raw.toIntOrNull() ?: throw IllegalArgumentException("Invalid port number '$raw'")
        if (n < 1 || n > 65535) throw IllegalArgumentException("Port $n out of range (1..65535)")
    }
}
