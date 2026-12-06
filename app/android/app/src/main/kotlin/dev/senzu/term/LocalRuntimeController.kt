package dev.senzu.term

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.StatFs
import androidx.core.content.ContextCompat
import com.thothterm.dock.ThothDock
import com.thothterm.linux.GardenRuntime
import com.thothterm.linux.GardenTermSession
import com.thothterm.linux.OptionalSetup
import com.thothterm.linux.RootfsLifecycle
import com.thothterm.linux.RootfsManager
import com.thothterm.linux.SetupState
import com.thothterm.logging.LogCategory
import com.thothterm.logging.ThothLog
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import jackpal.androidterm.TermService
import jackpal.androidterm.emulatorview.UpdateCallback
import jackpal.androidterm.util.TermSettings
import java.io.File
import java.nio.charset.StandardCharsets
import java.util.LinkedHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Application-scoped coordinator between SenzuTerm's Flutter UI and the
 * on-device ARM64 PRoot Linux runtimes (Debian 13 embedded + Arch Linux ARM
 * downloaded on demand) sharing one foreground [TermService].
 *
 * Lives in [SenzuApplication] so active PTY sessions and [TermService] survive
 * [MainActivity] configuration changes, navigation, and backgrounding.
 */
class LocalRuntimeController private constructor(private val appContext: Context) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val RUNTIME_CHANNEL = "dev.senzu.term/runtime"
        const val EVENTS_CHANNEL = "dev.senzu.term/events"
        const val LOCAL_DEBIAN_ID = "local"
        const val LOCAL_ARCH_ID = "local-arch"
        const val ARCH_DISTRO_ASSET = "garden/arch/distro.properties"
        const val ARCH_PALETTE_ASSET = "garden/arch/palette.properties"

        private const val UPDATE_COALESCE_MS = 32L
        private const val PROGRESS_EMIT_INTERVAL_MS = 120L
        private const val STATE_FILE_NAME = "local_runtime_state.json"
        private const val ARCH_STATE_FILE_NAME = "local_runtime_state_arch.json"

        @Volatile
        private var instance: LocalRuntimeController? = null

        fun init(context: Context): LocalRuntimeController {
            return instance ?: synchronized(this) {
                instance ?: LocalRuntimeController(context.applicationContext).also {
                    instance = it
                }
            }
        }

        fun get(): LocalRuntimeController {
            return instance ?: throw IllegalStateException("LocalRuntimeController not initialized")
        }
    }

    private data class LocalWorkspace(
        val id: String,
        val number: Int,
        var label: String,
        var focused: Boolean,
        @Volatile var worktree: Map<String, Any?>? = null,
    )

    private data class LocalTab(
        val id: String,
        val workspaceId: String,
        val number: Int,
        var label: String,
        var focused: Boolean,
    )

    private class LocalPane(
        val id: String,
        val workspaceId: String,
        val tabId: String,
        val session: GardenTermSession,
        var cwd: String,
        var label: String?,
        @Volatile var cols: Int,
        @Volatile var rows: Int,
        var focused: Boolean,
    ) {
        @Volatile var closed: Boolean = false
        val updatePending = AtomicBoolean(false)
        val resizePending = AtomicBoolean(false)
        val inspectPending = AtomicBoolean(false)
        val resizeLock = Any()
        var appliedCols: Int = cols
        var appliedRows: Int = rows
        @Volatile var lastTitle: String = ""
        @Volatile var exitCode: Int? = null
        @Volatile var updateRunnable: Runnable? = null
        @Volatile var inspectRunnable: Runnable? = null
        @Volatile var lastSnapshotRevision: Long = -1L
        @Volatile var lastSnapshotKey: String = ""
        @Volatile var lastSnapshotPayload: Map<String, Any?>? = null
        @Volatile var lastOutputAtMs: Long = 0L
        @Volatile var foregroundCwd: String = cwd
        @Volatile var agent: String? = null
        @Volatile var agentStatus: String = "idle"
        @Volatile var agentSession: Map<String, Any?>? = null
        @Volatile var completionSeq: Int? = null
        @Volatile var foregroundProcesses: List<Map<String, Any?>> = emptyList()
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newCachedThreadPool { r ->
        Thread(r, "SenzuTerm-local-io").apply { isDaemon = true }
    }
    private val writeExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "SenzuTerm-local-write").apply { isDaemon = true }
    }
    private val resizeExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "SenzuTerm-local-resize").apply { isDaemon = true }
    }

    private var activeMessenger: BinaryMessenger? = null
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    private var termService: TermService? = null
    private var serviceBound = false
    @Volatile
    private var dockKeepAlive = false
    @Volatile
    private var appInBackground = false

    private val debianInstance = LocalRuntimeInstance(
        machineId = LOCAL_DEBIAN_ID,
        rootfsProvider = { RootfsManager.get() },
        wsPrefix = "ws-local-",
        tabPrefix = "tab-local-",
        panePrefix = "pane-local-",
        defaultWorkspaceLabel = "Debian 13",
        numberedWorkspacePrefix = "Debian",
        execSubdir = "exec",
        stateFileName = STATE_FILE_NAME,
        snapshotVersion = "local-debian-13",
    )

    private val archInstance = LocalRuntimeInstance(
        machineId = LOCAL_ARCH_ID,
        rootfsProvider = {
            RootfsManager.forAsset(appContext, ARCH_DISTRO_ASSET, ARCH_PALETTE_ASSET)
        },
        wsPrefix = "ws-arch-",
        tabPrefix = "tab-arch-",
        panePrefix = "pane-arch-",
        defaultWorkspaceLabel = "Arch Linux",
        numberedWorkspacePrefix = "Arch",
        execSubdir = "exec-arch",
        stateFileName = ARCH_STATE_FILE_NAME,
        snapshotVersion = "local-arch-aarch64",
    )

    private val instances = listOf(debianInstance, archInstance)
    private val instancesById = mapOf(
        LOCAL_DEBIAN_ID to debianInstance,
        LOCAL_ARCH_ID to archInstance,
    )

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val binder = service as? TermService.TSBinder ?: return
            val ts = binder.service
            termService = ts
            for (inst in instances) {
                inst.flushPendingServiceSessions(ts)
            }
            for (inst in instances) {
                inst.emitRuntimeState()
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            termService = null
            serviceBound = false
            for (inst in instances) {
                inst.emitRuntimeState()
            }
        }
    }

    init {
        for (inst in instances) {
            inst.bindRootfsListeners()
        }
    }

    fun attach(messenger: BinaryMessenger) {
        if (activeMessenger === messenger) return
        detach(activeMessenger)
        activeMessenger = messenger
        methodChannel = MethodChannel(messenger, RUNTIME_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(messenger, EVENTS_CHANNEL).also {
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
        activeMessenger = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        for (inst in instances) {
            inst.emitRuntimeState()
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun resolveInstance(call: MethodCall): LocalRuntimeInstance? {
        val explicitId = (call.argument<String>("machineId") ?: call.argument<String>("machine_id"))
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
        if (explicitId != null) {
            return instancesById[explicitId]
        }
        val paneId = call.argument<String>("pane_id")
            ?: call.argument<String>("paneId")
            ?: call.argument<String>("target_pane_id")
            ?: call.argument<String>("targetPaneId")
        if (paneId != null) {
            instances.firstOrNull { it.hasPane(paneId) }?.let { return it }
        }
        val tabId = call.argument<String>("tab_id") ?: call.argument<String>("tabId")
        if (tabId != null) {
            instances.firstOrNull { it.hasTab(tabId) }?.let { return it }
        }
        val wsId = call.argument<String>("workspace_id") ?: call.argument<String>("workspaceId")
        if (wsId != null) {
            instances.firstOrNull { it.hasWorkspace(wsId) }?.let { return it }
        }
        val execId = call.argument<String>("exec_id")
        if (execId != null) {
            instances.firstOrNull { it.hasExec(execId) }?.let { return it }
        }
        return debianInstance
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "setAppBackground") {
            handleSetAppBackground(call, result)
            return
        }
        val target = resolveInstance(call)
        if (target == null) {
            val badId = call.argument<String>("machineId") ?: call.argument<String>("machine_id")
            result.error("invalid_request", "Unknown local machine: $badId", null)
            return
        }
        target.onMethodCall(call, result)
    }

    private fun handleSetAppBackground(call: MethodCall, result: MethodChannel.Result) {
        val background = call.argument<Boolean>("background") ?: false
        val explicitId = (call.argument<String>("machineId") ?: call.argument<String>("machine_id"))
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
        if (explicitId != null) {
            val target = instancesById[explicitId]
            if (target == null) {
                result.error("invalid_request", "Unknown local machine: $explicitId", null)
                return
            }
            appInBackground = background
            target.applyAppBackground(background)
        } else {
            appInBackground = background
            for (inst in instances) {
                inst.applyAppBackground(background)
            }
        }
        result.success(emptyMap<String, Any?>())
    }

    fun ensureDockServiceRunning() {
        val rootfs = debianInstance.safeRootfs() ?: return
        if (!rootfs.isSupportedDevice || !rootfs.isReady) return
        dockKeepAlive = true
        ensureServiceStartedAndBound()
        ThothDock.getIfInitialized()?.ensureRunning()
    }

    fun stopDockService() {
        dockKeepAlive = false
        ThothDock.getIfInitialized()?.stop()
        maybeStopServiceIfIdle()
    }

    private fun ensureServiceStartedAndBound() {
        val intent = Intent(appContext, TermService::class.java)
        try {
            ContextCompat.startForegroundService(appContext, intent)
        } catch (e: Throwable) {
            ThothLog.w(LogCategory.SESSION, "Could not start foreground TermService: ${e.message}")
        }
        if (!serviceBound) {
            serviceBound = appContext.bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
        }
    }

    private fun maybeStopServiceIfIdle() {
        if (instances.any { it.hasPanes() } || dockKeepAlive) return
        if (serviceBound) {
            try {
                appContext.unbindService(serviceConnection)
            } catch (_: IllegalArgumentException) {
            }
            serviceBound = false
        }
        termService = null
        try {
            appContext.stopService(Intent(appContext, TermService::class.java))
        } catch (_: Throwable) {
        }
    }

    private fun emitEvent(
        instance: LocalRuntimeInstance,
        type: String,
        payload: Map<String, Any?> = emptyMap(),
    ) {
        val sink = eventSink ?: return
        val event = LinkedHashMap<String, Any?>(payload.size + 2)
        event["event"] = type
        event["machineId"] = instance.machineId
        event.putAll(payload)
        if (Looper.myLooper() == Looper.getMainLooper()) {
            sink.success(event)
        } else {
            mainHandler.post { eventSink?.success(event) }
        }
    }

    // ---- Per-distro runtime instance ----------------------------------------

    private inner class LocalRuntimeInstance(
        val machineId: String,
        private val rootfsProvider: () -> RootfsManager,
        private val wsPrefix: String,
        private val tabPrefix: String,
        private val panePrefix: String,
        private val defaultWorkspaceLabel: String,
        private val numberedWorkspacePrefix: String,
        private val execSubdir: String,
        private val stateFileName: String,
        private val snapshotVersion: String,
    ) {
        val execHost = LocalExecHost(
            ioExecutor = ioExecutor,
            execSubdir = execSubdir,
            rootfsProvider = rootfsProvider,
            threadPrefix = "SenzuTerm-$machineId-exec",
        ) { type, payload ->
            emitEvent(this, type, payload)
        }

        private val workspaces = LinkedHashMap<String, LocalWorkspace>()
        private val tabs = LinkedHashMap<String, LocalTab>()
        private val panes = LinkedHashMap<String, LocalPane>()
        private val pendingServiceSessions = ArrayList<LocalPane>()

        private val nextWorkspaceSeq = AtomicInteger(1)
        private val nextTabSeq = AtomicInteger(1)
        private val nextPaneSeq = AtomicInteger(1)
        private val extraProbePorts = ConcurrentHashMap.newKeySet<Int>()

        private val stateFile: File get() = File(appContext.filesDir, stateFileName)
        private val persistStateRunnable = Runnable { writeSavedStateNow() }

        @Volatile
        private var periodicInspectScheduled = false
        private val periodicInspectRunnable = object : Runnable {
            override fun run() {
                if (panes.isEmpty() || appInBackground) {
                    periodicInspectScheduled = false
                    return
                }
                val snapshotPanes = ArrayList(panes.values)
                ioExecutor.execute {
                    for (p in snapshotPanes) {
                        if (!p.closed) inspectPaneNow(p)
                    }
                }
                mainHandler.postDelayed(this, 2000L)
            }
        }

        @Volatile private var listenersBound = false
        @Volatile private var rootfsRunning = false
        @Volatile private var rootfsFailed = false
        @Volatile private var rootfsMessage = ""
        @Volatile private var rootfsPercent = 0
        @Volatile private var rootfsDownloadPercent = -1
        @Volatile private var rootfsEntries = 0L
        @Volatile private var rootfsError: String? = null
        @Volatile private var rootfsAttention: RootfsLifecycle.Condition? = null
        private var lastProgressEmitAt = 0L

        private val rootfsListener = object : RootfsManager.Listener {
            override fun onStatus(message: String) {
                rootfsRunning = true
                rootfsFailed = false
                rootfsError = null
                rootfsAttention = null
                rootfsMessage = message
                postRuntimeState(force = true)
            }

            override fun onDownloadProgress(percent: Int) {
                rootfsRunning = true
                rootfsDownloadPercent = percent
                postRuntimeState(force = false)
            }

            override fun onProgress(percent: Int, entries: Long) {
                rootfsRunning = true
                rootfsDownloadPercent = -1
                rootfsPercent = percent
                rootfsEntries = entries
                postRuntimeState(force = false)
            }

            override fun onComplete() {
                rootfsRunning = false
                rootfsFailed = false
                rootfsError = null
                rootfsAttention = null
                rootfsDownloadPercent = -1
                rootfsPercent = 100
                postRuntimeState(force = true)
            }

            override fun onError(message: String, cause: Throwable?) {
                rootfsRunning = false
                rootfsFailed = true
                rootfsDownloadPercent = -1
                rootfsError = cause?.message?.takeIf { it.isNotBlank() } ?: message
                rootfsMessage = message
                postRuntimeState(force = true)
            }

            override fun onAttentionNeeded(condition: RootfsLifecycle.Condition) {
                rootfsRunning = false
                rootfsDownloadPercent = -1
                rootfsAttention = condition
                postRuntimeState(force = true)
            }
        }

        fun hasPanes(): Boolean = panes.isNotEmpty()
        fun hasPane(paneId: String): Boolean = panes.containsKey(paneId)
        fun hasTab(tabId: String): Boolean = tabs.containsKey(tabId)
        fun hasWorkspace(wsId: String): Boolean = workspaces.containsKey(wsId)
        fun hasExec(execId: String): Boolean = execHost.hasExec(execId)

        fun safeRootfs(): RootfsManager? = try {
            rootfsProvider()
        } catch (_: Throwable) {
            null
        }

        private fun distroName(rootfs: RootfsManager): String {
            return rootfs.image()?.distroName() ?: defaultWorkspaceLabel
        }

        fun bindRootfsListeners() {
            if (listenersBound) return
            try {
                val rootfs = rootfsProvider()
                rootfs.setListener(rootfsListener)
                rootfs.optionalSetup().addListener(
                    OptionalSetup.Listener { _ -> postRuntimeState(force = true) },
                )
                listenersBound = true
            } catch (e: IllegalStateException) {
                ThothLog.w(
                    LogCategory.ROOTFS,
                    "RootfsManager not ready during $machineId listener init: ${e.message}",
                )
            }
        }

        fun flushPendingServiceSessions(ts: TermService) {
            if (pendingServiceSessions.isEmpty()) return
            val copy = ArrayList(pendingServiceSessions)
            pendingServiceSessions.clear()
            for (pane in copy) {
                if (!pane.closed && pane.session.isRunning) {
                    attachSessionToService(ts, pane)
                }
            }
        }

        fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
            when (call.method) {
                "getRuntimeState" -> result.success(buildRuntimeStateMap())
                "initializeRuntime" -> handleInitializeRuntime(result)
                "ensureRuntimeReady" -> handleEnsureRuntimeReady(result)
                "retryOptionalSetup" -> {
                    bindRootfsListeners()
                    rootfsProvider().retryOptionalSetup()
                    result.success(buildRuntimeStateMap())
                }
                "requestReset" -> handleRequestReset(result)
                "cancelReset" -> handleCancelReset(result)
                "getSnapshot" -> result.success(buildSnapshotMap())
                "getSessionInfo" -> result.success(buildSessionInfoMap())
                "createSession" -> handleCreateSession(call, result)
                "splitPane" -> handleSplitPane(call, result)
                "getPaneProcessInfo" -> handleGetPaneProcessInfo(call, result)
                "setWorkspaceWorktree" -> handleSetWorkspaceWorktree(call, result)
                "readPane" -> handleReadPane(call, result)
                "sendText" -> handleSendText(call, result)
                "sendKeys" -> handleSendKeys(call, result)
                "sendInput" -> handleSendInput(call, result)
                "sendMouseWheel" -> handleSendMouseWheel(call, result)
                "resizePane" -> handleResizePane(call, result)
                "closePane" -> handleClosePane(call, result)
                "closeTab" -> handleCloseTab(call, result)
                "closeWorkspace" -> handleCloseWorkspace(call, result)
                "renameWorkspace" -> handleRenameWorkspace(call, result)
                "renameTab" -> handleRenameTab(call, result)
                "renamePane" -> handleRenamePane(call, result)
                "restoreSavedSessions" -> handleRestoreSavedSessions(result)
                "shutdownRuntime" -> handleShutdownRuntime(result)
                "execOpen" -> handleExecOpen(call, result)
                "execWrite" -> handleExecWrite(call, result)
                "execCloseInput" -> handleExecCloseInput(call, result)
                "execClose" -> handleExecClose(call, result)
                "portsList" -> handlePortsList(call, result)
                "portsProbe" -> handlePortsProbe(call, result)
                "madeVerify" -> handleMadeVerify(call, result)
                "fsStat" -> handleFsStat(call, result)
                "fsList" -> handleFsList(call, result)
                "fsRead" -> handleFsRead(call, result)
                "fsRealPath" -> handleFsRealPath(call, result)
                "fsMakeDirs" -> handleFsMakeDirs(call, result)
                "fsRemove" -> handleFsRemove(call, result)
                "fsWriteFromLocal" -> handleFsWriteFromLocal(call, result)
                "fsThumb" -> handleFsThumb(call, result)
                "fsSearch" -> handleFsSearch(call, result)
                else -> result.notImplemented()
            }
        }

        // ---- Runtime lifecycle ------------------------------------------------

        private fun handleInitializeRuntime(result: MethodChannel.Result) {
            bindRootfsListeners()
            val rootfs = rootfsProvider()
            val name = distroName(rootfs)
            if (!rootfs.isSupportedDevice) {
                result.error("unsupported_device", "$name local runtime requires an ARM64 (arm64-v8a) device.", null)
                return
            }
            rootfs.setListener(rootfsListener)
            val condition = rootfs.condition()
            if (condition == RootfsLifecycle.Condition.INSTALLED_HEALTHY) {
                rootfsRunning = false
                rootfsFailed = false
                rootfsDownloadPercent = -1
                rootfsError = null
                result.success(buildRuntimeStateMap())
                return
            }
            if (condition == RootfsLifecycle.Condition.INSTALLED_DAMAGED ||
                condition == RootfsLifecycle.Condition.EXPLICIT_RESET_REQUESTED
            ) {
                rootfsAttention = condition
            }
            if (!rootfsRunning) {
                rootfsFailed = false
                rootfsError = null
                rootfsPercent = 0
                rootfsDownloadPercent = -1
                rootfsEntries = 0L
            }
            rootfs.start()
            result.success(buildRuntimeStateMap())
        }

        private fun handleEnsureRuntimeReady(result: MethodChannel.Result) {
            bindRootfsListeners()
            val rootfs = rootfsProvider()
            val name = distroName(rootfs)
            if (!rootfs.isSupportedDevice) {
                result.error("unsupported_device", "$name local runtime requires an ARM64 (arm64-v8a) device.", null)
                return
            }
            rootfs.setListener(rootfsListener)
            if (!rootfs.isReady) {
                val cond = rootfs.condition()
                if (cond != RootfsLifecycle.Condition.INSTALLED_DAMAGED &&
                    cond != RootfsLifecycle.Condition.EXPLICIT_RESET_REQUESTED
                ) {
                    if (!rootfsRunning) {
                        rootfsFailed = false
                        rootfsError = null
                        rootfsPercent = 0
                        rootfsDownloadPercent = -1
                        rootfsEntries = 0L
                    }
                    rootfs.start()
                }
            }
            result.success(buildRuntimeStateMap())
        }

        private fun handleRequestReset(result: MethodChannel.Result) {
            ioExecutor.execute {
                try {
                    clearSavedStateNow()
                    execHost.stop()
                    bindRootfsListeners()
                    val rootfs = rootfsProvider()
                    rootfs.requestReset()
                    mainHandler.post {
                        rootfs.setListener(rootfsListener)
                        rootfsPercent = 0
                        rootfsDownloadPercent = -1
                        rootfsEntries = 0L
                        rootfs.start()
                        result.success(buildRuntimeStateMap())
                    }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("reset_failed", e.message ?: "Failed to request reset", null)
                    }
                }
            }
        }

        private fun handleCancelReset(result: MethodChannel.Result) {
            ioExecutor.execute {
                try {
                    rootfsProvider().cancelReset()
                    mainHandler.post {
                        rootfsAttention = null
                        emitRuntimeState()
                        result.success(buildRuntimeStateMap())
                    }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("cancel_reset_failed", e.message ?: "Failed to cancel reset", null)
                    }
                }
            }
        }

        private fun postRuntimeState(force: Boolean) {
            val now = System.currentTimeMillis()
            if (!force && now - lastProgressEmitAt < PROGRESS_EMIT_INTERVAL_MS) return
            lastProgressEmitAt = now
            mainHandler.post { emitRuntimeState() }
        }

        fun emitRuntimeState() {
            emitEvent(this, "runtime.state", mapOf("runtime" to buildRuntimeStateMap()))
        }

        private fun buildRuntimeStateMap(): Map<String, Any?> {
            val rootfs = rootfsProvider()
            val condition = rootfs.condition()
            val setupState = SetupState.of(rootfsRunning, condition, rootfs.optionalSetup().status())
            val freeMb = try {
                StatFs(appContext.filesDir.absolutePath).availableBytes / (1024L * 1024L)
            } catch (_: Throwable) {
                0L
            }
            val savedCount = if (panes.isNotEmpty()) {
                0
            } else {
                LocalStatePersistence.readFromFile(stateFile)?.panes?.size ?: 0
            }
            val image = rootfs.image()
            return mapOf(
                "machineId" to machineId,
                "distroName" to (image?.distroName() ?: defaultWorkspaceLabel),
                "editionName" to (image?.editionName() ?: defaultWorkspaceLabel),
                "packageManager" to (image?.packageManager() ?: "dpkg"),
                "imageSourceUrl" to (image?.sourceUrl() ?: ""),
                "supported" to rootfs.isSupportedDevice,
                "embedded" to rootfs.isRootfsEmbedded,
                "ready" to (condition == RootfsLifecycle.Condition.INSTALLED_HEALTHY && !rootfsRunning),
                "running" to rootfsRunning,
                "failed" to rootfsFailed,
                "condition" to condition.name,
                "setupState" to setupState.name,
                "terminalUsable" to setupState.terminalUsable(),
                "needsDownload" to rootfs.needsImageDownload(),
                "downloadSizeMb" to rootfs.downloadSizeMb(),
                "imageVersion" to rootfs.imageVersion(),
                "message" to rootfsMessage,
                "percent" to rootfsPercent,
                "downloadPercent" to rootfsDownloadPercent,
                "entries" to rootfsEntries,
                "error" to rootfsError,
                "attentionCondition" to rootfsAttention?.name,
                "optionalStatus" to rootfs.optionalSetup().status().name,
                "optionalError" to rootfs.optionalSetup().failure(),
                "activeSessionCount" to panes.size,
                "savedSessionCount" to savedCount,
                "freeStorageMb" to freeMb,
                "serviceBound" to (termService != null),
                "rootfsPath" to rootfs.prootRootfsPath(),
                "homePath" to GardenRuntime.LINUX_HOME,
            )
        }

        // ---- Session & PTY lifecycle -----------------------------------------

        private fun handleCreateSession(call: MethodCall, result: MethodChannel.Result) {
            val rootfs = rootfsProvider()
            val name = distroName(rootfs)
            if (!rootfs.isSupportedDevice) {
                result.error("unsupported_device", "$name local runtime requires ARM64.", null)
                return
            }
            if (!rootfs.isReady) {
                result.error("runtime_not_ready", "$name runtime is not ready yet.", null)
                return
            }

            val requestedWsId = call.argument<String>("workspaceId") ?: call.argument<String>("workspace_id")
            val requestedTabId = call.argument<String>("tabId") ?: call.argument<String>("tab_id")
            val requestedLabel = call.argument<String>("label")?.trim()?.takeIf { it.isNotEmpty() }
            val requestedCwd = call.argument<String>("cwd")?.trim()?.takeIf { it.isNotEmpty() }
                ?: GardenRuntime.LINUX_HOME
            val cols = (call.argument<Number>("cols")?.toInt() ?: 80).coerceIn(10, 400)
            val rows = (call.argument<Number>("rows")?.toInt() ?: 24).coerceIn(4, 200)

            ensureServiceStartedAndBound()

            ioExecutor.execute {
                try {
                    val settings = object : TermSettings(appContext) {
                        override fun getTermType(): String = "xterm-256color"
                    }
                    val session = GardenTermSession(settings, rootfs)
                    session.setUseBackgroundInputProcessing(true)
                    mainHandler.post {
                        try {
                            val created = registerNewPane(
                                session = session,
                                requestedWsId = requestedWsId,
                                requestedTabId = requestedTabId,
                                label = requestedLabel,
                                cwd = requestedCwd,
                                cols = cols,
                                rows = rows,
                            )
                            result.success(created)
                        } catch (e: Throwable) {
                            ioExecutor.execute { session.finish() }
                            result.error("create_session_failed", e.message ?: "Failed to attach local session", null)
                        }
                    }
                } catch (e: Throwable) {
                    ThothLog.e(LogCategory.SHELL, "Failed to create GardenTermSession ($machineId)", e)
                    mainHandler.post {
                        emitEvent(
                            this,
                            "runtime.error",
                            mapOf("message" to (e.message ?: "Failed to start $name shell")),
                        )
                        result.error("create_session_failed", e.message ?: "Failed to start $name shell", null)
                    }
                }
            }
        }

        private fun registerNewPane(
            session: GardenTermSession,
            requestedWsId: String?,
            requestedTabId: String?,
            label: String?,
            cwd: String,
            cols: Int,
            rows: Int,
        ): Map<String, Any?> {
            var workspaceCreated = false
            var tabCreated = false

            var targetWs: LocalWorkspace? = requestedWsId?.let { workspaces[it] }
            if (requestedTabId != null && targetWs == null) {
                val existingTab = tabs[requestedTabId]
                if (existingTab != null) {
                    targetWs = workspaces[existingTab.workspaceId]
                }
            }
            if (targetWs == null) {
                val wsNum = nextWorkspaceSeq.getAndIncrement()
                val wsId = requestedWsId?.takeIf { it.isNotBlank() } ?: "$wsPrefix$wsNum"
                val wsLabel = if (wsNum == 1 && label == null) {
                    defaultWorkspaceLabel
                } else {
                    label ?: "$numberedWorkspacePrefix $wsNum"
                }
                targetWs = LocalWorkspace(
                    id = wsId,
                    number = wsNum,
                    label = wsLabel,
                    focused = true,
                )
                for (ws in workspaces.values) ws.focused = false
                workspaces[wsId] = targetWs
                workspaceCreated = true
            } else {
                for (ws in workspaces.values) ws.focused = (ws.id == targetWs.id)
            }

            var targetTab: LocalTab? = requestedTabId?.let { tabs[it] }?.takeIf { it.workspaceId == targetWs.id }
            if (targetTab == null) {
                val tabNum = nextTabSeq.getAndIncrement()
                val tabId = requestedTabId?.takeIf { it.isNotBlank() } ?: "$tabPrefix$tabNum"
                val siblingCount = tabs.values.count { it.workspaceId == targetWs.id } + 1
                targetTab = LocalTab(
                    id = tabId,
                    workspaceId = targetWs.id,
                    number = tabNum,
                    label = label ?: "Shell $siblingCount",
                    focused = true,
                )
                for (t in tabs.values) {
                    if (t.workspaceId == targetWs.id) t.focused = false
                }
                tabs[tabId] = targetTab
                tabCreated = true
            } else {
                for (t in tabs.values) {
                    if (t.workspaceId == targetWs.id) t.focused = (t.id == targetTab.id)
                }
            }

            val paneNum = nextPaneSeq.getAndIncrement()
            val paneId = "$panePrefix$paneNum"
            val pane = LocalPane(
                id = paneId,
                workspaceId = targetWs.id,
                tabId = targetTab.id,
                session = session,
                cwd = cwd,
                label = label,
                cols = cols,
                rows = rows,
                focused = true,
            )
            for (p in panes.values) p.focused = false
            panes[paneId] = pane

            session.setHandle(paneId)
            val initialTitle = session.getTitle("bash")?.takeIf { it.isNotBlank() } ?: "bash"
            pane.lastTitle = initialTitle

            val updateCallback = UpdateCallback {
                schedulePaneUpdate(pane)
            }
            session.setUpdateCallback(updateCallback)

            session.setTitleChangedListener {
                val nextTitle = session.getTitle("bash")?.takeIf { it.isNotBlank() } ?: "bash"
                if (nextTitle != pane.lastTitle) {
                    pane.lastTitle = nextTitle
                    emitEvent(
                        this,
                        "pane.title_changed",
                        mapOf("pane_id" to pane.id, "title" to nextTitle),
                    )
                }
                schedulePaneUpdate(pane)
            }

            session.setProcessExitListener { _, exitCode ->
                pane.exitCode = exitCode
                handlePaneFinished(pane, exitedNaturally = true)
            }

            val service = termService
            if (service != null) {
                attachSessionToService(service, pane)
            } else {
                pendingServiceSessions.add(pane)
                session.setFinishCallback {
                    mainHandler.post {
                        handlePaneFinished(pane, exitedNaturally = true)
                    }
                }
            }

            session.initializeEmulator(cols, rows)
            ensurePeriodicInspectRunning()
            schedulePaneInspect(pane)

            val wsMap = workspaceToMap(targetWs)
            val tabMap = tabToMap(targetTab)
            val paneMap = paneToMap(pane)

            if (workspaceCreated) emitEvent(this, "workspace.created", mapOf("workspace" to wsMap))
            if (tabCreated) emitEvent(this, "tab.created", mapOf("tab" to tabMap))
            emitEvent(this, "pane.created", mapOf("pane" to paneMap))
            schedulePersistState()
            emitRuntimeState()

            if (cwd != GardenRuntime.LINUX_HOME && cwd.startsWith("/")) {
                val rootfs = rootfsProvider()
                if (rootfs.isReady) {
                    val hostDir = File(rootfs.prootRootfsPath(), cwd.removePrefix("/"))
                    if (hostDir.isDirectory) {
                        val quoted = "'${cwd.replace("'", "'\\''")}'"
                        val cdBytes = "cd $quoted && clear\n".toByteArray(StandardCharsets.UTF_8)
                        mainHandler.postDelayed({
                            if (!pane.closed && pane.session.isRunning) {
                                writeExecutor.execute {
                                    try {
                                        if (!pane.closed && pane.session.isRunning) {
                                            pane.session.write(cdBytes, 0, cdBytes.size)
                                        }
                                    } catch (_: Throwable) {
                                    }
                                }
                            }
                        }, 180L)
                    }
                }
            }

            return mapOf(
                "workspace" to wsMap,
                "tab" to tabMap,
                "root_pane" to paneMap,
            )
        }

        private fun handleSplitPane(call: MethodCall, result: MethodChannel.Result) {
            val rootfs = rootfsProvider()
            val name = distroName(rootfs)
            if (!rootfs.isSupportedDevice) {
                result.error("unsupported_device", "$name local runtime requires ARM64.", null)
                return
            }
            if (!rootfs.isReady) {
                result.error("runtime_not_ready", "$name runtime is not ready yet.", null)
                return
            }
            val targetPaneId = call.argument<String>("target_pane_id") ?: call.argument<String>("targetPaneId")
            val targetPane = targetPaneId?.let { panes[it] }
            if (targetPane == null || targetPane.closed) {
                result.error("pane_not_found", "Pane $targetPaneId not found", null)
                return
            }
            val wsId = call.argument<String>("workspace_id") ?: targetPane.workspaceId
            val tabId = targetPane.tabId
            val requestedCwd = call.argument<String>("cwd")?.trim()?.takeIf { it.isNotEmpty() }
                ?: targetPane.foregroundCwd
            val cols = targetPane.cols.coerceIn(10, 400)
            val rows = targetPane.rows.coerceIn(4, 200)

            ensureServiceStartedAndBound()
            ioExecutor.execute {
                try {
                    val settings = object : TermSettings(appContext) {
                        override fun getTermType(): String = "xterm-256color"
                    }
                    val session = GardenTermSession(settings, rootfs)
                    session.setUseBackgroundInputProcessing(true)
                    mainHandler.post {
                        try {
                            val created = registerNewPane(
                                session = session,
                                requestedWsId = wsId,
                                requestedTabId = tabId,
                                label = null,
                                cwd = requestedCwd,
                                cols = cols,
                                rows = rows,
                            )
                            val paneMap = created["root_pane"]
                            result.success(mapOf("pane" to paneMap))
                        } catch (e: Throwable) {
                            ioExecutor.execute { session.finish() }
                            result.error("create_session_failed", e.message ?: "Failed to split local pane", null)
                        }
                    }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("create_session_failed", e.message ?: "Failed to split local pane", null)
                    }
                }
            }
        }

        private fun handleGetPaneProcessInfo(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            ioExecutor.execute {
                val inspection = inspectPaneNow(pane)
                mainHandler.post {
                    result.success(
                        mapOf(
                            "process_info" to mapOf(
                                "foreground_processes" to (inspection?.foregroundProcesses ?: pane.foregroundProcesses),
                            ),
                        ),
                    )
                }
            }
        }

        private fun handleSetWorkspaceWorktree(call: MethodCall, result: MethodChannel.Result) {
            val wsId = call.argument<String>("workspace_id") ?: call.argument<String>("workspaceId")
            val ws = wsId?.let { workspaces[it] }
            if (ws == null) {
                result.error("workspace_not_found", "Workspace $wsId not found", null)
                return
            }
            @Suppress("UNCHECKED_CAST")
            val wt = call.argument<Map<String, Any?>>("worktree")
            ws.worktree = wt
            schedulePersistState()
            emitEvent(this, "workspace.updated", mapOf("workspace" to workspaceToMap(ws)))
            result.success(mapOf("workspace" to workspaceToMap(ws)))
        }

        private fun ensurePeriodicInspectRunning() {
            if (periodicInspectScheduled || panes.isEmpty() || appInBackground) return
            periodicInspectScheduled = true
            mainHandler.postDelayed(periodicInspectRunnable, 2000L)
        }

        private fun attachSessionToService(service: TermService, pane: LocalPane) {
            service.addSession(pane.session) { session ->
                service.removeSession(session)
                mainHandler.post {
                    handlePaneFinished(pane, exitedNaturally = true)
                }
            }
        }

        private fun schedulePaneUpdate(pane: LocalPane) {
            if (pane.closed) return
            pane.lastOutputAtMs = System.currentTimeMillis()
            schedulePaneInspect(pane)
            if (!pane.updatePending.compareAndSet(false, true)) return
            val runnable = Runnable {
                pane.updatePending.set(false)
                if (!pane.closed) {
                    emitEvent(this, "pane.updated", mapOf("pane_id" to pane.id, "pane" to paneToMap(pane)))
                }
            }
            pane.updateRunnable = runnable
            mainHandler.postDelayed(runnable, UPDATE_COALESCE_MS)
        }

        private fun schedulePaneInspect(pane: LocalPane) {
            if (pane.closed) return
            if (!pane.inspectPending.compareAndSet(false, true)) return
            val runnable = Runnable {
                pane.inspectPending.set(false)
                if (pane.closed) return@Runnable
                ioExecutor.execute {
                    if (!pane.closed) inspectPaneNow(pane)
                }
            }
            pane.inspectRunnable = runnable
            mainHandler.postDelayed(runnable, 220L)
        }

        private fun inspectPaneNow(pane: LocalPane): LocalProcessInspector.PaneInspection? {
            if (pane.closed) return null
            val rootfs = rootfsProvider()
            if (!rootfs.isReady) return null
            val rootfsDir = File(rootfs.prootRootfsPath())
            val termTitle = pane.session.getTitle("bash")?.takeIf { it.isNotBlank() }
                ?: pane.lastTitle.ifBlank { "bash" }
            val screenLines = try {
                val snap = pane.session.captureSnapshot(24, false, false, false, false)
                snap.text.lines()
            } catch (_: Throwable) {
                emptyList()
            }
            val inspection = LocalProcessInspector.inspectPane(
                rootPid = pane.session.processId,
                rootfsDir = rootfsDir,
                homePath = GardenRuntime.LINUX_HOME,
                fallbackCwd = pane.cwd,
                terminalTitle = termTitle,
                screenLines = screenLines,
                lastOutputAtMs = pane.lastOutputAtMs,
            )

            val prevAgent = pane.agent
            val prevStatus = pane.agentStatus
            val prevCwd = pane.foregroundCwd
            val prevSession = pane.agentSession

            var nextStatus = inspection.agentStatus
            var nextCompletionSeq = pane.completionSeq
            if (inspection.agent != null) {
                if (nextStatus == "idle" && (prevStatus == "working" || prevStatus == "blocked")) {
                    nextStatus = "done"
                    nextCompletionSeq = (nextCompletionSeq ?: 0) + 1
                } else if (nextStatus == "idle" && prevStatus == "done") {
                    nextStatus = "done"
                }
            } else {
                nextStatus = "idle"
                nextCompletionSeq = null
            }

            pane.foregroundProcesses = inspection.foregroundProcesses
            val cwdChanged = !inspection.foregroundCwd.isNullOrEmpty() && inspection.foregroundCwd != pane.cwd
            if (!inspection.foregroundCwd.isNullOrEmpty()) {
                pane.foregroundCwd = inspection.foregroundCwd
                pane.cwd = inspection.foregroundCwd
            }
            pane.agent = inspection.agent
            pane.agentStatus = nextStatus
            pane.agentSession = inspection.agentSession
            pane.completionSeq = nextCompletionSeq

            val agentChanged = prevAgent != inspection.agent
            val statusChanged = prevStatus != nextStatus
            val metaChanged = agentChanged ||
                statusChanged ||
                prevCwd != pane.foregroundCwd ||
                prevSession != inspection.agentSession

            if (cwdChanged) {
                schedulePersistState()
            }
            if (agentChanged && inspection.agent != null) {
                emitEvent(
                    this,
                    "pane.agent_detected",
                    mapOf(
                        "pane_id" to pane.id,
                        "agent" to inspection.agent,
                        "pane" to paneToMap(pane),
                    ),
                )
            }
            if (statusChanged) {
                emitEvent(
                    this,
                    "pane.agent_status_changed",
                    mapOf(
                        "pane_id" to pane.id,
                        "agent_status" to nextStatus,
                        "pane" to paneToMap(pane),
                    ),
                )
            }
            if (metaChanged) {
                emitEvent(this, "pane.updated", mapOf("pane_id" to pane.id, "pane" to paneToMap(pane)))
            }
            return inspection
        }

        private fun handlePaneFinished(pane: LocalPane, exitedNaturally: Boolean) {
            if (pane.closed) return
            pane.closed = true
            pane.updateRunnable?.let { mainHandler.removeCallbacks(it) }
            pane.updateRunnable = null
            pane.inspectRunnable?.let { mainHandler.removeCallbacks(it) }
            pane.inspectRunnable = null
            pendingServiceSessions.remove(pane)

            val removedPane = panes.remove(pane.id)
            if (removedPane != null) {
                if (exitedNaturally) {
                    emitEvent(
                        this,
                        "pane.exited",
                        mapOf(
                            "pane_id" to pane.id,
                            "exit_code" to (pane.exitCode ?: pane.session.exitCode ?: 0),
                        ),
                    )
                }
                emitEvent(this, "pane.closed", mapOf("pane_id" to pane.id))
            }

            cleanupEmptyContainers(pane.tabId, pane.workspaceId)
            schedulePersistState()
            maybeStopServiceIfIdle()
            emitRuntimeState()
        }

        private fun cleanupEmptyContainers(tabId: String, workspaceId: String) {
            val tabHasPanes = panes.values.any { it.tabId == tabId }
            if (!tabHasPanes && tabs.remove(tabId) != null) {
                emitEvent(this, "tab.closed", mapOf("tab_id" to tabId))
            }
            val wsHasTabs = tabs.values.any { it.workspaceId == workspaceId }
            if (!wsHasTabs && workspaces.remove(workspaceId) != null) {
                emitEvent(this, "workspace.closed", mapOf("workspace_id" to workspaceId))
            }
        }

        // ---- Pane read / input / resize / management ------------------------

        private fun handleReadPane(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }

            val source = call.argument<String>("source") ?: "recent"
            val maxLines = (call.argument<Number>("lines")?.toInt() ?: 300).coerceIn(1, 2000)
            val stripAnsi = call.argument<Boolean>("strip_ansi") ?: false
            val ansi = !stripAnsi
            val includeCursor = call.argument<Boolean>("include_cursor") ?: true

            val includeScrollback = source != "visible"
            val unwrapLines = source == "recent_unwrapped"
            val cacheKey = "$maxLines:$includeScrollback:$unwrapLines:$ansi:$includeCursor"
            val cachedRev = pane.session.screenRevision
            val cachedPayload = pane.lastSnapshotPayload
            if (cachedPayload != null && pane.lastSnapshotRevision == cachedRev && pane.lastSnapshotKey == cacheKey) {
                result.success(cachedPayload)
                return
            }

            ioExecutor.execute {
                try {
                    if (pane.closed) {
                        mainHandler.post { result.error("pane_not_found", "Pane $paneId not found", null) }
                        return@execute
                    }
                    val revBefore = pane.session.screenRevision
                    val snapshot = pane.session.captureSnapshot(
                        maxLines,
                        includeScrollback,
                        unwrapLines,
                        ansi,
                        includeCursor,
                    )
                    val payload = mapOf(
                        "read" to mapOf(
                            "text" to snapshot.text,
                            "truncated" to snapshot.truncated,
                            "columns" to snapshot.columns,
                            "rows" to snapshot.rows,
                            "cursor_col" to snapshot.cursorCol,
                            "cursor_row" to snapshot.cursorRow,
                            "cursor_visible" to snapshot.cursorVisible,
                            "alternate_screen" to snapshot.alternateScreen,
                            "mouse_tracking" to (snapshot.mouseTrackingMode != 0),
                            "mouse_sgr" to snapshot.mouseSgr,
                            "cursor_keys_app_mode" to snapshot.cursorKeysApplicationMode,
                            "bracketed_paste" to snapshot.bracketedPaste,
                            "clear_seq" to snapshot.clearSeq,
                        ),
                    )
                    pane.lastSnapshotKey = cacheKey
                    pane.lastSnapshotPayload = payload
                    pane.lastSnapshotRevision = revBefore
                    mainHandler.post { result.success(payload) }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("read_failed", e.message ?: "Failed to read terminal pane", null)
                    }
                }
            }
        }

        private fun handleSendText(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed || !pane.session.isRunning) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            val text = call.argument<String>("text") ?: ""
            if (text.isEmpty()) {
                result.success(emptyMap<String, Any?>())
                return
            }
            val bytes = text.toByteArray(StandardCharsets.UTF_8)
            enqueueWrite(pane, bytes, result)
        }

        private fun handleSendKeys(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed || !pane.session.isRunning) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            val keys = call.argument<List<String>>("keys") ?: emptyList()
            if (keys.isEmpty()) {
                result.success(emptyMap<String, Any?>())
                return
            }
            writeExecutor.execute {
                try {
                    if (!pane.closed && pane.session.isRunning) {
                        val appCursor = pane.session.isCursorKeysApplicationMode()
                        val bytes = LocalKeyEncoder.encodeKeys(keys, appCursor)
                        if (bytes.isNotEmpty()) {
                            pane.session.write(bytes, 0, bytes.size)
                        }
                    }
                    mainHandler.post { result.success(emptyMap<String, Any?>()) }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("write_failed", e.message ?: "Failed to write to terminal", null)
                    }
                }
            }
        }

        private fun handleSendInput(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed || !pane.session.isRunning) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            val text = call.argument<String>("text") ?: ""
            val keys = call.argument<List<String>>("keys") ?: emptyList()
            if (text.isEmpty() && keys.isEmpty()) {
                result.success(emptyMap<String, Any?>())
                return
            }
            writeExecutor.execute {
                try {
                    if (!pane.closed && pane.session.isRunning) {
                        val appCursor = pane.session.isCursorKeysApplicationMode()
                        val textBytes = if (text.isNotEmpty()) text.toByteArray(StandardCharsets.UTF_8) else ByteArray(0)
                        val keyBytes = if (keys.isNotEmpty()) LocalKeyEncoder.encodeKeys(keys, appCursor) else ByteArray(0)
                        val combined = ByteArray(textBytes.size + keyBytes.size)
                        System.arraycopy(textBytes, 0, combined, 0, textBytes.size)
                        System.arraycopy(keyBytes, 0, combined, textBytes.size, keyBytes.size)
                        if (combined.isNotEmpty()) {
                            pane.session.write(combined, 0, combined.size)
                        }
                    }
                    mainHandler.post { result.success(emptyMap<String, Any?>()) }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("write_failed", e.message ?: "Failed to write to terminal", null)
                    }
                }
            }
        }

        private fun handleSendMouseWheel(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed || !pane.session.isRunning) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            val col = (call.argument<Number>("col")?.toInt() ?: 1).coerceAtLeast(1)
            val row = (call.argument<Number>("row")?.toInt() ?: 1).coerceAtLeast(1)
            val deltaLines = call.argument<Number>("delta_lines")?.toInt()
                ?: call.argument<Number>("deltaLines")?.toInt()
                ?: 0
            if (deltaLines == 0) {
                result.success(emptyMap<String, Any?>())
                return
            }
            writeExecutor.execute {
                try {
                    if (!pane.closed && pane.session.isRunning) {
                        pane.session.sendMouseWheel(col, row, deltaLines)
                    }
                    mainHandler.post { result.success(emptyMap<String, Any?>()) }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("write_failed", e.message ?: "Failed to send scroll input", null)
                    }
                }
            }
        }

        private fun enqueueWrite(pane: LocalPane, bytes: ByteArray, result: MethodChannel.Result) {
            if (bytes.isEmpty()) {
                result.success(emptyMap<String, Any?>())
                return
            }
            writeExecutor.execute {
                try {
                    if (!pane.closed && pane.session.isRunning) {
                        pane.session.write(bytes, 0, bytes.size)
                    }
                    mainHandler.post { result.success(emptyMap<String, Any?>()) }
                } catch (e: Throwable) {
                    mainHandler.post {
                        result.error("write_failed", e.message ?: "Failed to write to terminal", null)
                    }
                }
            }
        }

        private fun handleResizePane(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null || pane.closed) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            val cols = (call.argument<Number>("cols")?.toInt() ?: pane.cols).coerceIn(10, 400)
            val rows = (call.argument<Number>("rows")?.toInt() ?: pane.rows).coerceIn(4, 200)
            val changed = synchronized(pane.resizeLock) {
                if (pane.cols != cols || pane.rows != rows) {
                    pane.cols = cols
                    pane.rows = rows
                    true
                } else {
                    false
                }
            }
            if (changed && pane.resizePending.compareAndSet(false, true)) {
                resizeExecutor.execute {
                    pane.resizePending.set(false)
                    if (pane.closed) return@execute
                    val targetCols: Int
                    val targetRows: Int
                    val shouldApply: Boolean
                    synchronized(pane.resizeLock) {
                        targetCols = pane.cols
                        targetRows = pane.rows
                        shouldApply = targetCols != pane.appliedCols || targetRows != pane.appliedRows
                        if (shouldApply) {
                            pane.appliedCols = targetCols
                            pane.appliedRows = targetRows
                        }
                    }
                    if (shouldApply) {
                        pane.session.updateSize(targetCols, targetRows)
                        schedulePaneUpdate(pane)
                    }
                }
            }
            result.success(mapOf("columns" to cols, "rows" to rows))
        }

        private fun handleClosePane(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val pane = paneId?.let { panes[it] }
            if (pane == null) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            closePaneInternal(pane)
            result.success(emptyMap<String, Any?>())
        }

        private fun handleCloseTab(call: MethodCall, result: MethodChannel.Result) {
            val tabId = call.argument<String>("tab_id") ?: call.argument<String>("tabId")
            val tab = tabId?.let { tabs[it] }
            if (tab == null) {
                result.error("tab_not_found", "Tab $tabId not found", null)
                return
            }
            val tabPanes = panes.values.filter { it.tabId == tab.id }
            for (pane in tabPanes) {
                closePaneInternal(pane)
            }
            tabs.remove(tab.id)?.let {
                emitEvent(this, "tab.closed", mapOf("tab_id" to it.id))
            }
            cleanupEmptyContainers(tab.id, tab.workspaceId)
            maybeStopServiceIfIdle()
            result.success(emptyMap<String, Any?>())
        }

        private fun handleCloseWorkspace(call: MethodCall, result: MethodChannel.Result) {
            val wsId = call.argument<String>("workspace_id") ?: call.argument<String>("workspaceId")
            val ws = wsId?.let { workspaces[it] }
            if (ws == null) {
                result.error("workspace_not_found", "Workspace $wsId not found", null)
                return
            }
            val wsPanes = panes.values.filter { it.workspaceId == ws.id }
            for (pane in wsPanes) {
                closePaneInternal(pane)
            }
            val wsTabs = tabs.values.filter { it.workspaceId == ws.id }
            for (t in wsTabs) {
                tabs.remove(t.id)
                emitEvent(this, "tab.closed", mapOf("tab_id" to t.id))
            }
            workspaces.remove(ws.id)
            emitEvent(this, "workspace.closed", mapOf("workspace_id" to ws.id))
            maybeStopServiceIfIdle()
            result.success(emptyMap<String, Any?>())
        }

        private fun closePaneInternal(pane: LocalPane) {
            handlePaneFinished(pane, exitedNaturally = false)
            val ts = termService
            ts?.removeSession(pane.session)
            ioExecutor.execute {
                try {
                    pane.session.finish()
                } catch (_: Throwable) {
                }
            }
        }

        private fun handleRenameWorkspace(call: MethodCall, result: MethodChannel.Result) {
            val wsId = call.argument<String>("workspace_id") ?: call.argument<String>("workspaceId")
            val label = (call.argument<String>("label") ?: "").trim()
            val ws = wsId?.let { workspaces[it] }
            if (ws == null) {
                result.error("workspace_not_found", "Workspace $wsId not found", null)
                return
            }
            ws.label = label.ifEmpty { "$numberedWorkspacePrefix ${ws.number}" }
            schedulePersistState()
            emitEvent(this, "workspace.renamed", mapOf("workspace_id" to ws.id, "label" to ws.label))
            result.success(emptyMap<String, Any?>())
        }

        private fun handleRenameTab(call: MethodCall, result: MethodChannel.Result) {
            val tabId = call.argument<String>("tab_id") ?: call.argument<String>("tabId")
            val label = (call.argument<String>("label") ?: "").trim()
            val tab = tabId?.let { tabs[it] }
            if (tab == null) {
                result.error("tab_not_found", "Tab $tabId not found", null)
                return
            }
            tab.label = label.ifEmpty { "Shell ${tab.number}" }
            schedulePersistState()
            emitEvent(this, "tab.renamed", mapOf("tab_id" to tab.id, "label" to tab.label))
            result.success(emptyMap<String, Any?>())
        }

        private fun handleRenamePane(call: MethodCall, result: MethodChannel.Result) {
            val paneId = call.argument<String>("pane_id") ?: call.argument<String>("paneId")
            val rawLabel = call.argument<String>("label")?.trim()
            val pane = paneId?.let { panes[it] }
            if (pane == null) {
                result.error("pane_not_found", "Pane $paneId not found", null)
                return
            }
            pane.label = rawLabel?.takeIf { it.isNotEmpty() }
            schedulePersistState()
            emitEvent(this, "pane.updated", mapOf("pane_id" to pane.id))
            result.success(emptyMap<String, Any?>())
        }

        fun applyAppBackground(background: Boolean) {
            if (background) {
                periodicInspectScheduled = false
                mainHandler.removeCallbacks(periodicInspectRunnable)
                writeSavedStateNow()
            } else if (panes.isNotEmpty()) {
                ensurePeriodicInspectRunning()
                for (p in panes.values) {
                    if (!p.closed) schedulePaneInspect(p)
                }
            }
        }

        private fun handleRestoreSavedSessions(result: MethodChannel.Result) {
            val rootfs = rootfsProvider()
            if (!rootfs.isSupportedDevice || !rootfs.isReady || panes.isNotEmpty()) {
                result.success(buildSnapshotMap())
                return
            }
            val saved = LocalStatePersistence.readFromFile(stateFile)
            if (saved == null || saved.isEmpty) {
                result.success(buildSnapshotMap())
                return
            }
            // Clear before spawning so a broken binary/cwd cannot cause a startup loop.
            clearSavedStateNow()
            ensureServiceStartedAndBound()

            val wsById = saved.workspaces.associateBy { it.id }
            val tabById = saved.tabs.associateBy { it.id }

            ioExecutor.execute {
                val sessions = ArrayList<Pair<LocalStatePersistence.SavedPane, GardenTermSession>>(saved.panes.size)
                for (sp in saved.panes) {
                    try {
                        val settings = object : TermSettings(appContext) {
                            override fun getTermType(): String = "xterm-256color"
                        }
                        val session = GardenTermSession(settings, rootfs)
                        session.setUseBackgroundInputProcessing(true)
                        sessions.add(sp to session)
                    } catch (e: Throwable) {
                        ThothLog.w(LogCategory.SHELL, "Could not restore pane ${sp.id} ($machineId): ${e.message}")
                    }
                }
                mainHandler.post {
                    for ((sp, session) in sessions) {
                        try {
                            val savedWs = wsById[sp.workspaceId]
                            val savedTab = tabById[sp.tabId]
                            val existingWs = workspaces[sp.workspaceId]
                            if (existingWs == null && savedWs != null) {
                                val wsNum = maxOf(savedWs.number, nextWorkspaceSeq.get())
                                nextWorkspaceSeq.set(wsNum + 1)
                                val ws = LocalWorkspace(
                                    id = savedWs.id,
                                    number = wsNum,
                                    label = savedWs.label,
                                    focused = savedWs.focused,
                                    worktree = savedWs.worktree,
                                )
                                workspaces[ws.id] = ws
                                emitEvent(this, "workspace.created", mapOf("workspace" to workspaceToMap(ws)))
                            }
                            val existingTab = tabs[sp.tabId]
                            if (existingTab == null && savedTab != null) {
                                val tabNum = maxOf(savedTab.number, nextTabSeq.get())
                                nextTabSeq.set(tabNum + 1)
                                val tab = LocalTab(
                                    id = savedTab.id,
                                    workspaceId = sp.workspaceId,
                                    number = tabNum,
                                    label = savedTab.label,
                                    focused = savedTab.focused,
                                )
                                tabs[tab.id] = tab
                                emitEvent(this, "tab.created", mapOf("tab" to tabToMap(tab)))
                            }
                            registerNewPane(
                                session = session,
                                requestedWsId = sp.workspaceId,
                                requestedTabId = sp.tabId,
                                label = sp.label,
                                cwd = sp.cwd,
                                cols = 80,
                                rows = 24,
                            )
                        } catch (_: Throwable) {
                            ioExecutor.execute { session.finish() }
                        }
                    }
                    result.success(buildSnapshotMap())
                }
            }
        }

        private fun schedulePersistState() {
            mainHandler.removeCallbacks(persistStateRunnable)
            mainHandler.postDelayed(persistStateRunnable, 250L)
        }

        private fun clearSavedStateNow() {
            mainHandler.removeCallbacks(persistStateRunnable)
            ioExecutor.execute {
                try {
                    if (stateFile.exists()) stateFile.delete()
                } catch (_: Throwable) {
                }
            }
        }

        private fun writeSavedStateNow() {
            val snap = LocalStatePersistence.SavedSnapshot(
                workspaces = workspaces.values.map { ws ->
                    LocalStatePersistence.SavedWorkspace(
                        id = ws.id,
                        number = ws.number,
                        label = ws.label,
                        focused = ws.focused,
                        worktree = ws.worktree,
                    )
                },
                tabs = tabs.values.map { tab ->
                    LocalStatePersistence.SavedTab(
                        id = tab.id,
                        workspaceId = tab.workspaceId,
                        number = tab.number,
                        label = tab.label,
                        focused = tab.focused,
                    )
                },
                panes = panes.values.filter { !it.closed }.map { pane ->
                    LocalStatePersistence.SavedPane(
                        id = pane.id,
                        workspaceId = pane.workspaceId,
                        tabId = pane.tabId,
                        cwd = pane.cwd,
                        label = pane.label,
                        focused = pane.focused,
                    )
                },
            )
            val file = stateFile
            ioExecutor.execute {
                try {
                    LocalStatePersistence.writeToFile(file, snap)
                } catch (_: Throwable) {
                }
            }
        }

        private fun handleShutdownRuntime(result: MethodChannel.Result) {
            clearSavedStateNow()
            if (machineId == LOCAL_DEBIAN_ID) {
                dockKeepAlive = false
                ThothDock.getIfInitialized()?.stop()
            }
            val all = ArrayList(panes.values)
            for (pane in all) {
                closePaneInternal(pane)
            }
            tabs.clear()
            workspaces.clear()
            ioExecutor.execute { execHost.stop() }
            maybeStopServiceIfIdle()
            emitRuntimeState()
            result.success(buildRuntimeStateMap())
        }

        // ---- Non-PTY exec channels (Herdr ACP keepers & probes) --------------

        private fun handleExecOpen(call: MethodCall, result: MethodChannel.Result) {
            val execId = call.argument<String>("exec_id")?.takeIf { it.isNotBlank() }
            val command = call.argument<String>("command")?.takeIf { it.isNotBlank() }
            if (execId == null || command == null) {
                result.error("invalid_request", "exec_id and command are required", null)
                return
            }
            val rootfs = rootfsProvider()
            val name = distroName(rootfs)
            if (!rootfs.isSupportedDevice) {
                result.error("unsupported_device", "$name local runtime requires ARM64.", null)
                return
            }
            if (!rootfs.isReady) {
                result.error("runtime_not_ready", "$name runtime is not ready yet.", null)
                return
            }
            ioExecutor.execute {
                try {
                    execHost.openExec(execId, command)
                    mainHandler.post { result.success(emptyMap<String, Any?>()) }
                } catch (e: Throwable) {
                    ThothLog.e(LogCategory.SHELL, "Failed to open local exec $execId ($machineId)", e)
                    mainHandler.post {
                        result.error("exec_failed", e.message ?: "Failed to run local command", null)
                    }
                }
            }
        }

        private fun handleExecWrite(call: MethodCall, result: MethodChannel.Result) {
            val execId = call.argument<String>("exec_id")?.takeIf { it.isNotBlank() }
            val bytes = call.argument<ByteArray>("bytes")
            if (execId == null || bytes == null) {
                result.error("invalid_request", "exec_id and bytes are required", null)
                return
            }
            execHost.write(execId, bytes) { err ->
                mainHandler.post {
                    if (err != null) {
                        result.error("write_failed", err.message ?: "Failed to write to exec stdin", null)
                    } else {
                        result.success(emptyMap<String, Any?>())
                    }
                }
            }
        }

        private fun handleExecCloseInput(call: MethodCall, result: MethodChannel.Result) {
            val execId = call.argument<String>("exec_id")?.takeIf { it.isNotBlank() }
            if (execId == null) {
                result.error("invalid_request", "exec_id is required", null)
                return
            }
            execHost.closeInput(execId) {
                mainHandler.post { result.success(emptyMap<String, Any?>()) }
            }
        }

        private fun handleExecClose(call: MethodCall, result: MethodChannel.Result) {
            val execId = call.argument<String>("exec_id")?.takeIf { it.isNotBlank() }
            if (execId == null) {
                result.error("invalid_request", "exec_id is required", null)
                return
            }
            execHost.close(execId) {
                mainHandler.post { result.success(emptyMap<String, Any?>()) }
            }
        }

        // ---- Snapshot & serialization ---------------------------------------

        private fun buildSnapshotMap(): Map<String, Any?> {
            return mapOf(
                "version" to snapshotVersion,
                "workspaces" to workspaces.values.map { workspaceToMap(it) },
                "tabs" to tabs.values.map { tabToMap(it) },
                "panes" to panes.values.map { paneToMap(it) },
                "agents" to emptyList<Any>(),
            )
        }

        private fun buildSessionInfoMap(): Map<String, Any?> {
            return mapOf(
                "active_sessions" to panes.size,
                "service_bound" to (termService != null),
                "pids" to panes.values.map { it.session.processId },
                "snapshot" to buildSnapshotMap(),
            )
        }

        private fun rollupStatus(statuses: Iterable<String>): String {
            fun rank(s: String): Int = when (s) {
                "blocked" -> 4
                "done" -> 3
                "working" -> 2
                else -> 1
            }
            var best = "idle"
            var bestRank = 1
            for (s in statuses) {
                val r = rank(s)
                if (r > bestRank) {
                    bestRank = r
                    best = s
                }
            }
            return best
        }

        private fun workspaceToMap(ws: LocalWorkspace): Map<String, Any?> {
            val wsTabs = tabs.values.count { it.workspaceId == ws.id }
            val wsPanes = panes.values.filter { it.workspaceId == ws.id }
            val map = LinkedHashMap<String, Any?>(10)
            map["workspace_id"] = ws.id
            map["number"] = ws.number
            map["label"] = ws.label
            map["focused"] = ws.focused
            map["pane_count"] = wsPanes.size
            map["tab_count"] = wsTabs
            map["agent_status"] = rollupStatus(wsPanes.map { it.agentStatus })
            ws.worktree?.let { map["worktree"] = it }
            return map
        }

        private fun tabToMap(tab: LocalTab): Map<String, Any?> {
            val tabPanes = panes.values.filter { it.tabId == tab.id }
            return mapOf(
                "tab_id" to tab.id,
                "workspace_id" to tab.workspaceId,
                "number" to tab.number,
                "label" to tab.label,
                "focused" to tab.focused,
                "pane_count" to tabPanes.size,
                "agent_status" to rollupStatus(tabPanes.map { it.agentStatus }),
            )
        }

        private fun paneToMap(pane: LocalPane): Map<String, Any?> {
            val termTitle = pane.session.getTitle("bash")?.takeIf { it.isNotBlank() }
                ?: pane.lastTitle.ifBlank { "bash" }
            val map = LinkedHashMap<String, Any?>(14)
            map["pane_id"] = pane.id
            map["workspace_id"] = pane.workspaceId
            map["tab_id"] = pane.tabId
            map["focused"] = pane.focused
            map["cwd"] = pane.cwd
            map["foreground_cwd"] = pane.foregroundCwd
            map["terminal_title"] = termTitle
            map["terminal_title_stripped"] = termTitle
            map["label"] = pane.label
            map["agent"] = pane.agent
            map["agent_status"] = pane.agentStatus
            pane.completionSeq?.let { map["completion_seq"] = it }
            pane.agentSession?.let { map["agent_session"] = it }
            return map
        }

        // ---- Sandboxed rootfs file operations -------------------------------

        private fun guestFileStore(): GuestFileStore {
            val rootfs = rootfsProvider()
            if (!rootfs.isReady) {
                throw GuestFileStore.FsException("not_found", "${distroName(rootfs)} rootfs is not ready")
            }
            return GuestFileStore(
                rootfsDir = File(rootfs.prootRootfsPath()),
                homePath = GardenRuntime.LINUX_HOME,
            )
        }

        private fun handleFsStat(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: "."
            runFsTask(result) {
                guestFileStore().stat(path)
            }
        }

        private fun handleFsList(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: GardenRuntime.LINUX_HOME
            runFsTask(result) {
                guestFileStore().list(path)
            }
        }

        private fun handleFsRead(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: ""
            val offset = call.argument<Number>("offset")?.toLong() ?: 0L
            val length = call.argument<Number>("length")?.toInt() ?: GuestFileStore.REMOTE_READ_CAP
            runFsTask(result) {
                guestFileStore().read(path, offset, length)
            }
        }

        private fun handleFsRealPath(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: "."
            runFsTask(result) {
                guestFileStore().realPath(path)
            }
        }

        private fun handleFsMakeDirs(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: ""
            runFsTask(result) {
                guestFileStore().makeDirs(path)
                emptyMap<String, Any?>()
            }
        }

        private fun handleFsRemove(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: ""
            runFsTask(result) {
                guestFileStore().remove(path)
                emptyMap<String, Any?>()
            }
        }

        private fun handlePortsList(call: MethodCall, result: MethodChannel.Result) {
            val rawExtra = call.argument<List<Any?>>("extra_ports") ?: emptyList()
            @Suppress("UNCHECKED_CAST")
            val rawLabels = call.argument<Map<Any?, Any?>>("port_labels") ?: emptyMap()
            val extra = LinkedHashSet<Int>(extraProbePorts)
            for (item in rawExtra) {
                val p = (item as? Number)?.toInt() ?: continue
                if (p in 1..65535) extra.add(p)
            }
            val labels = HashMap<Int, String>()
            for ((k, v) in rawLabels) {
                val p = when (k) {
                    is Number -> k.toInt()
                    is String -> k.toIntOrNull()
                    else -> null
                } ?: continue
                val label = (v as? String)?.trim()?.takeIf { it.isNotEmpty() } ?: continue
                labels[p] = label
            }
            ioExecutor.execute {
                try {
                    val res = LocalPortsInspector.listPorts(
                        extraPorts = extra,
                        portLabels = labels,
                    )
                    mainHandler.post { result.success(res) }
                } catch (e: LocalPortsInspector.UnavailableException) {
                    mainHandler.post { result.error("unavailable", e.message ?: "Ports unavailable", null) }
                } catch (e: Throwable) {
                    mainHandler.post { result.error("failed", e.message ?: "Failed to list ports", null) }
                }
            }
        }

        private fun handlePortsProbe(call: MethodCall, result: MethodChannel.Result) {
            val host = call.argument<String>("host") ?: "127.0.0.1"
            val port = (call.argument<Number>("port")?.toInt() ?: 0)
            ioExecutor.execute {
                try {
                    val res = LocalPortsInspector.probePort(host, port)
                    if (res["open"] == true && port in 1..65535) {
                        extraProbePorts.add(port)
                    }
                    mainHandler.post { result.success(res) }
                } catch (e: LocalPortsInspector.BadRequestException) {
                    mainHandler.post { result.error("bad_request", e.message ?: "Invalid port probe", null) }
                } catch (e: Throwable) {
                    mainHandler.post { result.error("failed", e.message ?: "Port probe failed", null) }
                }
            }
        }

        private fun handleMadeVerify(call: MethodCall, result: MethodChannel.Result) {
            @Suppress("UNCHECKED_CAST")
            val items = call.argument<List<Map<String, Any?>>>("items") ?: emptyList()
            ioExecutor.execute {
                try {
                    val store = guestFileStore()
                    val res = LocalPortsInspector.verifyMade(items, store, GardenRuntime.LINUX_HOME)
                    mainHandler.post { result.success(res) }
                } catch (e: LocalPortsInspector.TooLargeException) {
                    mainHandler.post { result.error("too_large", e.message ?: "Too many items", null) }
                } catch (e: LocalPortsInspector.BadRequestException) {
                    mainHandler.post { result.error("bad_request", e.message ?: "Invalid verify request", null) }
                } catch (e: GuestFileStore.FsException) {
                    mainHandler.post { result.error(e.code, e.message, null) }
                } catch (e: Throwable) {
                    mainHandler.post { result.error("failed", e.message ?: "Verify failed", null) }
                }
            }
        }

        private fun handleFsWriteFromLocal(call: MethodCall, result: MethodChannel.Result) {
            val localPath = call.argument<String>("localPath") ?: ""
            val remotePath = call.argument<String>("remotePath") ?: ""
            runFsTask(result) {
                guestFileStore().writeFromLocal(localPath, remotePath)
                emptyMap<String, Any?>()
            }
        }

        private fun handleFsThumb(call: MethodCall, result: MethodChannel.Result) {
            val path = call.argument<String>("path") ?: ""
            val maxPx = (call.argument<Number>("max_px")?.toInt() ?: 256)
            val quality = (call.argument<Number>("quality")?.toInt() ?: 70)
            val expectedSize = call.argument<Number>("expected_size")?.toLong()
            val expectedMtimeMs = call.argument<Number>("expected_mtime_ms")?.toLong()
            runFsTask(result) {
                guestFileStore().thumb(
                    path = path,
                    maxPx = maxPx,
                    quality = quality,
                    expectedSize = expectedSize,
                    expectedMtimeMs = expectedMtimeMs,
                )
            }
        }

        private fun handleFsSearch(call: MethodCall, result: MethodChannel.Result) {
            val root = call.argument<String>("root") ?: GardenRuntime.LINUX_HOME
            val query = call.argument<String>("query") ?: ""
            val kind = call.argument<String>("kind") ?: "any"
            val modifiedWithinS = call.argument<Number>("within")?.toLong()
            val maxResults = (call.argument<Number>("max")?.toInt() ?: GuestFileStore.DEFAULT_SEARCH_MAX_RESULTS)
            val maxDepth = (call.argument<Number>("depth")?.toInt() ?: GuestFileStore.DEFAULT_SEARCH_MAX_DEPTH)
            val hidden = call.argument<Boolean>("hidden") ?: false
            @Suppress("UNCHECKED_CAST")
            val ignore = call.argument<List<String>>("ignore") ?: GuestFileStore.DEFAULT_SEARCH_IGNORE
            runFsTask(result) {
                guestFileStore().search(
                    root = root,
                    query = query,
                    kind = kind,
                    modifiedWithinSeconds = modifiedWithinS,
                    maxResults = maxResults,
                    maxDepth = maxDepth,
                    hidden = hidden,
                    ignore = ignore,
                )
            }
        }

        private fun <T> runFsTask(result: MethodChannel.Result, block: () -> T) {
            ioExecutor.execute {
                try {
                    val value = block()
                    mainHandler.post { result.success(value) }
                } catch (e: GuestFileStore.FsException) {
                    mainHandler.post { result.error(e.code, e.message, null) }
                } catch (e: Throwable) {
                    mainHandler.post { result.error("failed", e.message ?: "Filesystem error", null) }
                }
            }
        }
    }
}
