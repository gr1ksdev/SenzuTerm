package dev.senzu.term

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteOrder
import java.nio.file.Files

class LocalPortsAndProcessInspectorTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun parseProcNetDecodesIpv4AndIpv6ListeningSockets() {
        val isLittleEndian = ByteOrder.nativeOrder() == ByteOrder.LITTLE_ENDIAN
        // 127.0.0.1 in little-endian u32 hex is 0100007F; big-endian is 7F000001.
        val v4LoopbackHex = if (isLittleEndian) "0100007F" else "7F000001"
        val v4Sample = """
              sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
               0: $v4LoopbackHex:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 10000 0 12345 1 0 0 0
               1: $v4LoopbackHex:0050 $v4LoopbackHex:C350 01 00000000:00000000 00:00000000 00000000 10000 0 99999 1 0 0 0
        """.trimIndent()

        val v4Rows = LocalPortsInspector.parseProcNet(v4Sample, 4)
        assertEquals(1, v4Rows.size)
        assertEquals(4, v4Rows.single().listener.family)
        assertEquals("127.0.0.1", v4Rows.single().listener.addr)
        assertEquals(8080, v4Rows.single().listener.port)
        assertEquals(12345L, v4Rows.single().inode)

        val v6LoopbackHex = if (isLittleEndian) {
            "00000000000000000000000001000000"
        } else {
            "00000000000000000000000000000001"
        }
        val v6AnyHex = "00000000000000000000000000000000"
        val v6Sample = """
              sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
               0: $v6LoopbackHex:0BB8 00000000000000000000000000000000:0000 0A 0 0 0 0 1000 0 22222
               1: $v6AnyHex:1388 00000000000000000000000000000000:0000 0A 0 0 0 0 1000 0 33333
        """.trimIndent()

        val v6Rows = LocalPortsInspector.parseProcNet(v6Sample, 6)
        assertEquals(2, v6Rows.size)
        assertEquals("::1", v6Rows[0].listener.addr)
        assertEquals(3000, v6Rows[0].listener.port)
        assertEquals("::", v6Rows[1].listener.addr)
        assertEquals(5000, v6Rows[1].listener.port)
    }

    @Test
    fun probePortRejectsNonLoopbackHostsAndInvalidPorts() {
        try {
            LocalPortsInspector.probePort("192.168.1.50", 8080)
            fail("expected BadRequestException for non-loopback host")
        } catch (_: LocalPortsInspector.BadRequestException) {
        }

        try {
            LocalPortsInspector.probePort("127.0.0.1", 0)
            fail("expected BadRequestException for port 0")
        } catch (_: LocalPortsInspector.BadRequestException) {
        }
    }

    @Test
    fun verifyMadeValidatesUpfrontAndFallsBackWhenProcUnavailable() {
        val rootfs = tempFolder.newFolder("rootfs")
        File(rootfs, "home/senzu").mkdirs()
        File(rootfs, "home/senzu/app.html").writeText("<p>ok</p>")
        val store = GuestFileStore(rootfs, "/home/senzu", ops = GuestFileStoreTest.JvmTestPosixOps())
        val missingProc = File(tempFolder.root, "no_proc")

        // Relative path rejects upfront before inspecting anything
        try {
            LocalPortsInspector.verifyMade(
                items = listOf(mapOf("id" to "p1", "path" to "relative.txt")),
                store = store,
                homePath = "/home/senzu",
                procDir = missingProc,
            )
            fail("expected BadRequestException")
        } catch (_: LocalPortsInspector.BadRequestException) {
        }

        // Over 200 items fails TooLargeException
        val tooMany = (1..201).map { mapOf("id" to "i$it", "port" to 3000) }
        try {
            LocalPortsInspector.verifyMade(tooMany, store, "/home/senzu", missingProc)
            fail("expected TooLargeException")
        } catch (_: LocalPortsInspector.TooLargeException) {
        }

        // Valid mixed check uses fallback portProbe when /proc/net/tcp is absent
        val res = LocalPortsInspector.verifyMade(
            items = listOf(
                mapOf("id" to "f1", "path" to "/home/senzu/app.html"),
                mapOf("id" to "f2", "path" to "/home/senzu/missing.html"),
                mapOf("id" to "s1", "port" to 8765),
                mapOf("id" to "s2", "port" to 8766),
            ),
            store = store,
            homePath = "/home/senzu",
            procDir = missingProc,
            portProbe = { port -> port == 8765 },
        )

        @Suppress("UNCHECKED_CAST")
        val results = res["results"] as List<Map<String, Any?>>
        assertEquals(4, results.size)
        assertEquals(true, results[0]["exists"])
        assertEquals("file", results[0]["kind"])
        assertEquals(false, results[1]["exists"])
        assertEquals(true, results[2]["listening"])
        assertEquals(false, results[3]["listening"])
    }

    @Test
    fun processInspectorDetectsAgentsStatusAndGuestPaths() {
        assertEquals("/home/senzu/repo", LocalProcessInspector.mapHostPathToGuest("/data/rootfs/home/senzu/repo", "/data/rootfs/"))
        assertEquals("/", LocalProcessInspector.mapHostPathToGuest("/data/rootfs", "/data/rootfs"))

        val ompProc = LocalProcessInspector.ProcEntry(
            pid = 42,
            ppid = 10,
            tpgid = 42,
            name = "node",
            argv0 = "omp",
            cmdline = "omp --resume",
            cwd = "/home/senzu",
            children = emptyList(),
        )
        val claudeProc = LocalProcessInspector.ProcEntry(
            pid = 43,
            ppid = 10,
            tpgid = 43,
            name = "claude",
            argv0 = "/home/senzu/.local/bin/claude",
            cmdline = "claude",
            cwd = "/home/senzu",
            children = emptyList(),
        )
        assertEquals("omp", LocalProcessInspector.detectAgentKind(listOf(ompProc), ""))
        assertEquals("claude", LocalProcessInspector.detectAgentKind(listOf(claudeProc), ""))
        assertEquals("omp", LocalProcessInspector.detectAgentKind(emptyList(), "π - myproject"))
        assertNull(LocalProcessInspector.detectAgentKind(emptyList(), "bash"))

        assertEquals(
            "blocked",
            LocalProcessInspector.detectAgentStatus(
                terminalTitle = "π",
                screenLines = listOf("Do you want to proceed?", "❯ 1. Yes", "  2. No"),
                lastOutputAtMs = 0L,
                nowMs = 10_000L,
            ),
        )
        assertEquals(
            "working",
            LocalProcessInspector.detectAgentStatus(
                terminalTitle = "⠋ omp",
                screenLines = emptyList(),
                lastOutputAtMs = 0L,
                nowMs = 10_000L,
            ),
        )
        assertEquals(
            "working",
            LocalProcessInspector.detectAgentStatus(
                terminalTitle = "omp",
                screenLines = emptyList(),
                lastOutputAtMs = 9_000L,
                nowMs = 10_000L,
            ),
        )
        assertEquals(
            "idle",
            LocalProcessInspector.detectAgentStatus(
                terminalTitle = "omp",
                screenLines = listOf("> "),
                lastOutputAtMs = 1_000L,
                nowMs = 10_000L,
            ),
        )
    }

    @Test
    fun inspectPaneReadsSyntheticProcTreeAndClaudeSession() {
        val rootfs = tempFolder.newFolder("rootfs")
        val guestWork = File(rootfs, "home/senzu/proj").apply { mkdirs() }
        val claudeSessions = File(rootfs, "home/senzu/.claude/sessions").apply { mkdirs() }
        File(claudeSessions, "200.json").writeText("""{"pid":200,"sessionId":"sess-uuid-9","kind":"interactive"}""")

        val fakeProc = tempFolder.newFolder("proc")
        // Root PID 100 (proot/bash) -> child 200 (claude)
        val p100 = File(fakeProc, "100").apply { mkdirs() }
        File(p100, "stat").writeText("100 (bash) S 1 100 100 0 200 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0")
        File(p100, "comm").writeText("bash\n")
        File(p100, "cmdline").writeBytes("bash\u0000".toByteArray())
        File(p100, "task/100").mkdirs()
        File(File(p100, "task/100"), "children").writeText("200")
        Files.createSymbolicLink(File(p100, "cwd").toPath(), File(rootfs, "home/senzu").toPath())

        val p200 = File(fakeProc, "200").apply { mkdirs() }
        File(p200, "stat").writeText("200 (claude) S 100 200 100 0 200 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0")
        File(p200, "comm").writeText("claude\n")
        File(p200, "cmdline").writeBytes("claude\u0000--continue\u0000".toByteArray())
        File(p200, "task/200").mkdirs()
        File(File(p200, "task/200"), "children").writeText("")
        Files.createSymbolicLink(File(p200, "cwd").toPath(), guestWork.toPath())

        val inspection = LocalProcessInspector.inspectPane(
            rootPid = 100,
            rootfsDir = rootfs,
            homePath = "/home/senzu",
            fallbackCwd = "/home/senzu",
            terminalTitle = "claude",
            screenLines = listOf("Working... esc to interrupt"),
            lastOutputAtMs = 0L,
            nowMs = 50_000L,
            procDir = fakeProc,
        )

        assertEquals("/home/senzu/proj", inspection.foregroundCwd)
        assertEquals("claude", inspection.agent)
        assertEquals("working", inspection.agentStatus)
        assertEquals("sess-uuid-9", inspection.agentSession?.get("value"))
        assertEquals("id", inspection.agentSession?.get("kind"))
        assertFalse(inspection.foregroundProcesses.isEmpty())
        assertEquals("claude", inspection.foregroundProcesses.single()["name"])
    }

    @Test
    fun listPortsFallsBackToProbeWhenProcUnavailable() {
        val missingProc = File(tempFolder.root, "no_proc_dir")
        val probed = ArrayList<Int>()
        val res = LocalPortsInspector.listPorts(
            procDir = missingProc,
            extraPorts = listOf(8085),
            portLabels = mapOf(3000 to "vite", 8085 to "docker:nginx"),
            portProbe = { port ->
                probed.add(port)
                port == 3000 || port == 8085
            },
        )
        assertEquals("probe", res["source"])
        assertTrue(probed.containsAll(LocalPortsInspector.COMMON_DEV_PORTS))
        assertTrue(probed.contains(8085))
        @Suppress("UNCHECKED_CAST")
        val listeners = res["listeners"] as List<Map<String, Any?>>
        assertEquals(2, listeners.size)
        assertEquals(3000, listeners[0]["port"])
        assertEquals("127.0.0.1", listeners[0]["addr"])
        assertEquals("vite", listeners[0]["process"])
        assertEquals(8085, listeners[1]["port"])
        assertEquals("docker:nginx", listeners[1]["process"])
    }

    @Test
    fun localStatePersistenceRoundTripsAndDeletesWhenEmpty() {
        val stateFile = File(tempFolder.newFolder("state"), "local_runtime_state.json")
        val snapshot = LocalStatePersistence.SavedSnapshot(
            workspaces = listOf(
                LocalStatePersistence.SavedWorkspace(
                    id = "ws-1",
                    number = 1,
                    label = "app",
                    focused = true,
                    worktree = mapOf(
                        "repo_key" to "/home/senzu/app",
                        "repo_name" to "app",
                        "is_linked_worktree" to false,
                    ),
                ),
            ),
            tabs = listOf(
                LocalStatePersistence.SavedTab(
                    id = "tab-1",
                    workspaceId = "ws-1",
                    number = 1,
                    label = "Shell 1",
                    focused = true,
                ),
            ),
            panes = listOf(
                LocalStatePersistence.SavedPane(
                    id = "pane-1",
                    workspaceId = "ws-1",
                    tabId = "tab-1",
                    cwd = "/home/senzu/app",
                    label = "vite",
                    focused = true,
                ),
            ),
        )

        LocalStatePersistence.writeToFile(stateFile, snapshot)
        assertTrue(stateFile.isFile)
        val restored = LocalStatePersistence.readFromFile(stateFile)
        assertEquals(1, restored?.workspaces?.size)
        assertEquals("app", restored?.workspaces?.single()?.label)
        assertEquals("/home/senzu/app", restored?.workspaces?.single()?.worktree?.get("repo_key"))
        assertEquals(1, restored?.tabs?.size)
        assertEquals(1, restored?.panes?.size)
        assertEquals("/home/senzu/app", restored?.panes?.single()?.cwd)
        assertEquals("vite", restored?.panes?.single()?.label)
        assertTrue(restored?.panes?.single()?.focused == true)

        LocalStatePersistence.writeToFile(
            stateFile,
            LocalStatePersistence.SavedSnapshot(emptyList(), emptyList(), emptyList()),
        )
        assertFalse(stateFile.exists())
        assertNull(LocalStatePersistence.readFromFile(stateFile))
    }
}
