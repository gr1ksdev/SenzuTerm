package dev.senzu.term

import android.system.Os
import org.json.JSONObject
import java.io.File
import java.nio.file.Files

/**
 * Inspects local PRoot pane process trees (`/proc/<pid>`) to provide:
 * - live `foreground_cwd` / `cwd`
 * - `pane.process_info` (`foreground_processes`)
 * - running CLI agent detection (`omp`, `claude`, `codex`, `opencode`)
 * - agent `agent_status` (`working`, `blocked`, `done`, `idle`) and `agent_session`
 */
object LocalProcessInspector {

    private const val MAX_PROCESSES = 128
    private const val ACTIVE_OUTPUT_WINDOW_MS = 2800L

    private val SHELL_NAMES = setOf("bash", "sh", "zsh", "dash", "fish", "ash", "proot", "env")
    private val SPINNER_REGEX = Regex("[\\u2800-\\u28FF]")
    private val PROMPT_NUMBERED_REGEX = Regex("^\\s*(?:[❯›>\\*]\\s*)?1\\.\\s+\\S+")
    private val PROMPT_INLINE_YN_REGEX = Regex("\\[(?:y/N|Y/n|yes/no)\\]|\\((?:y/N|Y/n|yes/no)\\)\\s*[:?]?\\s*$")
    private val PROMPT_CONTINUE_REGEX = Regex("(?i)press enter to continue")
    private val WORKING_HINT_REGEX = Regex(
        "(?i)(?:esc to interrupt|ctrl\\+c to interrupt|thinking\\.{0,3}$|working\\.{0,3}$|generating\\.{0,3}$)",
    )
    private val BLOCKED_QUESTION_REGEX = Regex(
        "(?i)(?:do you want to proceed|would you like to|allow once|always allow|requires approval|trust the|approve this|waiting for confirmation)",
    )

    data class ProcEntry(
        val pid: Int,
        val ppid: Int,
        val tpgid: Int,
        val name: String,
        val argv0: String?,
        val cmdline: String?,
        val cwd: String?,
        val children: List<Int>,
    ) {
        fun toProcessInfoMap(): Map<String, Any?> = linkedMapOf<String, Any?>(
            "pid" to pid,
            "name" to name,
            "argv0" to argv0,
            "cmdline" to cmdline,
            "cwd" to cwd,
        )
    }

    data class PaneInspection(
        val foregroundCwd: String?,
        val agent: String?,
        val agentStatus: String,
        val agentSession: Map<String, Any?>?,
        val foregroundProcesses: List<Map<String, Any?>>,
    )

    fun inspectPane(
        rootPid: Int,
        rootfsDir: File,
        homePath: String,
        fallbackCwd: String,
        terminalTitle: String,
        screenLines: List<String>,
        lastOutputAtMs: Long,
        nowMs: Long = System.currentTimeMillis(),
        procDir: File = File("/proc"),
    ): PaneInspection {
        val tree = readProcessTree(rootPid, rootfsDir, procDir)
        val fg = selectForegroundProcesses(rootPid, tree)
        val nonProot = fg.filter { !isProotProcess(it) }
        val chosen = if (nonProot.isNotEmpty()) nonProot else fg

        val liveCwd = chosen.lastOrNull { !it.cwd.isNullOrEmpty() }?.cwd
            ?: tree.values.lastOrNull { !isProotProcess(it) && !it.cwd.isNullOrEmpty() }?.cwd
            ?: fallbackCwd

        val agent = detectAgentKind(chosen, terminalTitle)
        val status = if (agent != null) {
            detectAgentStatus(
                terminalTitle = terminalTitle,
                screenLines = screenLines,
                lastOutputAtMs = lastOutputAtMs,
                nowMs = nowMs,
            )
        } else {
            "idle"
        }

        val session = if (agent != null) {
            detectAgentSession(agent, chosen, rootfsDir, homePath)
        } else {
            null
        }

        return PaneInspection(
            foregroundCwd = liveCwd,
            agent = agent,
            agentStatus = status,
            agentSession = session,
            foregroundProcesses = chosen.map { it.toProcessInfoMap() },
        )
    }

    private fun readProcessTree(
        rootPid: Int,
        rootfsDir: File,
        procDir: File,
    ): Map<Int, ProcEntry> {
        if (rootPid <= 0) return emptyMap()
        val rootCanonical = try {
            rootfsDir.canonicalPath
        } catch (_: Throwable) {
            rootfsDir.absolutePath
        }

        val seen = LinkedHashMap<Int, ProcEntry>()
        val queue = ArrayDeque<Int>()
        queue.addLast(rootPid)

        while (queue.isNotEmpty() && seen.size < MAX_PROCESSES) {
            val pid = queue.removeFirst()
            if (seen.containsKey(pid)) continue
            val entry = readProcEntry(pid, rootCanonical, procDir) ?: continue
            seen[pid] = entry
            for (child in entry.children) {
                if (!seen.containsKey(child)) {
                    queue.addLast(child)
                }
            }
        }

        // Fallback if /proc/<pid>/task/*/children is empty or restricted: scan /proc/<other>/stat ppid.
        if (seen.size <= 1) {
            val pidDirs = procDir.listFiles() ?: emptyArray()
            var extraAdded = true
            while (extraAdded && seen.size < MAX_PROCESSES) {
                extraAdded = false
                for (dir in pidDirs) {
                    if (seen.size >= MAX_PROCESSES) break
                    val pid = dir.name.toIntOrNull() ?: continue
                    if (seen.containsKey(pid)) continue
                    val stat = parseStat(File(dir, "stat")) ?: continue
                    if (seen.containsKey(stat.ppid)) {
                        val full = readProcEntry(pid, rootCanonical, procDir)
                        if (full != null) {
                            seen[pid] = full
                            extraAdded = true
                        }
                    }
                }
            }
        }
        return seen
    }

    private data class StatTuple(val comm: String, val ppid: Int, val tpgid: Int)

    private fun parseStat(statFile: File): StatTuple? {
        val text = try {
            statFile.readText()
        } catch (_: Throwable) {
            return null
        }
        val lparen = text.indexOf('(')
        val rparen = text.lastIndexOf(')')
        if (lparen < 0 || rparen <= lparen) return null
        val comm = text.substring(lparen + 1, rparen)
        val rest = text.substring(rparen + 1).trim().split(Regex("\\s+"))
        // rest[0]=state, rest[1]=ppid, rest[2]=pgrp, rest[3]=session, rest[4]=tty_nr, rest[5]=tpgid
        if (rest.size < 6) return null
        val ppid = rest[1].toIntOrNull() ?: return null
        val tpgid = rest[5].toIntOrNull() ?: -1
        return StatTuple(comm = comm, ppid = ppid, tpgid = tpgid)
    }

    private fun readProcEntry(pid: Int, rootCanonical: String, procDir: File): ProcEntry? {
        val pidDir = File(procDir, pid.toString())
        if (!pidDir.isDirectory) return null
        val stat = parseStat(File(pidDir, "stat")) ?: return null
        val comm = try {
            File(pidDir, "comm").readText().trim().ifEmpty { stat.comm }
        } catch (_: Throwable) {
            stat.comm
        }
        val argv = readCmdlineArgs(File(pidDir, "cmdline"))
        val argv0 = argv.firstOrNull()
        val cmdline = if (argv.isNotEmpty()) argv.joinToString(" ") else null
        val rawCwd = readLinkQuietly(File(pidDir, "cwd"))
        val guestCwd = rawCwd?.let { mapHostPathToGuest(it, rootCanonical) }

        val children = ArrayList<Int>()
        val taskDir = File(pidDir, "task")
        val tids = taskDir.listFiles() ?: emptyArray()
        for (tid in tids) {
            val childText = try {
                File(tid, "children").readText().trim()
            } catch (_: Throwable) {
                ""
            }
            if (childText.isNotEmpty()) {
                for (tok in childText.split(Regex("\\s+"))) {
                    tok.toIntOrNull()?.let { children.add(it) }
                }
            }
        }

        return ProcEntry(
            pid = pid,
            ppid = stat.ppid,
            tpgid = stat.tpgid,
            name = comm,
            argv0 = argv0,
            cmdline = cmdline,
            cwd = guestCwd,
            children = children,
        )
    }

    private fun readCmdlineArgs(cmdlineFile: File): List<String> {
        val bytes = try {
            cmdlineFile.readBytes()
        } catch (_: Throwable) {
            return emptyList()
        }
        if (bytes.isEmpty()) return emptyList()
        val args = ArrayList<String>()
        var start = 0
        for (i in bytes.indices) {
            if (bytes[i].toInt() == 0) {
                if (i > start) {
                    args.add(String(bytes, start, i - start, Charsets.UTF_8))
                }
                start = i + 1
            }
        }
        if (start < bytes.size) {
            args.add(String(bytes, start, bytes.size - start, Charsets.UTF_8))
        }
        return args
    }

    fun mapHostPathToGuest(hostPath: String, rootCanonical: String): String {
        val normalizedRoot = rootCanonical.trimEnd('/')
        if (normalizedRoot.isEmpty()) return hostPath
        if (hostPath == normalizedRoot) return "/"
        if (hostPath.startsWith("$normalizedRoot/")) {
            return hostPath.substring(normalizedRoot.length)
        }
        return hostPath
    }

    private fun selectForegroundProcesses(rootPid: Int, tree: Map<Int, ProcEntry>): List<ProcEntry> {
        if (tree.isEmpty()) return emptyList()
        val nonProot = tree.values.filter { !isProotProcess(it) }
        val pool = if (nonProot.isNotEmpty()) nonProot else tree.values.toList()
        val tpgid = pool.firstOrNull { it.tpgid > 0 }?.tpgid ?: -1
        if (tpgid > 0) {
            val inFgGroup = pool.filter { it.pid == tpgid || it.ppid == tpgid }
            if (inFgGroup.isNotEmpty()) return inFgGroup
        }
        // Fallback: deepest non-shell leaves, else deepest entries.
        val parentPids = pool.map { it.ppid }.toSet()
        val leaves = pool.filter { !parentPids.contains(it.pid) }
        val nonShell = pool.filter { !isShell(it) }
        return when {
            leaves.isNotEmpty() && leaves.any { !isShell(it) } -> leaves.filter { !isShell(it) }
            nonShell.isNotEmpty() -> nonShell
            leaves.isNotEmpty() -> leaves
            else -> listOfNotNull(tree[rootPid])
        }
    }

    private fun isProotProcess(p: ProcEntry): Boolean {
        val base = basename(p.argv0 ?: p.name)
        return base.startsWith("proot") || p.name.startsWith("proot")
    }

    private fun isShell(p: ProcEntry): Boolean {
        val base = basename(p.argv0 ?: p.name).trimStart('-')
        return SHELL_NAMES.contains(base)
    }

    private fun basename(raw: String): String {
        val trimmed = raw.trim()
        val slash = trimmed.lastIndexOf('/')
        return if (slash >= 0) trimmed.substring(slash + 1) else trimmed
    }

    internal fun detectAgentKind(processes: List<ProcEntry>, terminalTitle: String): String? {
        for (p in processes) {
            val baseArgv = basename(p.argv0 ?: "").lowercase()
            val name = p.name.lowercase()
            val firstCmd = basename((p.cmdline ?: "").trim().split(Regex("\\s+")).firstOrNull() ?: "").lowercase()
            val cmd = (p.cmdline ?: "").lowercase()

            if (baseArgv == "omp" || firstCmd == "omp" || name == "omp" || cmd.contains("oh-my-pi")) {
                return "omp"
            }
            if (baseArgv == "claude" || firstCmd == "claude" || name == "claude" ||
                cmd.contains("@anthropic-ai/claude-code")
            ) {
                return "claude"
            }
            if (baseArgv == "codex" || firstCmd == "codex" || name == "codex" ||
                cmd.contains("@openai/codex")
            ) {
                return "codex"
            }
            if (baseArgv == "opencode" || firstCmd == "opencode" || name == "opencode") {
                return "opencode"
            }
        }
        val t = terminalTitle.trim()
        if (t.startsWith("π")) {
            return "omp"
        }
        return null
    }

    internal fun detectAgentStatus(
        terminalTitle: String,
        screenLines: List<String>,
        lastOutputAtMs: Long,
        nowMs: Long,
    ): String {
        val tail = screenLines
            .map { it.trimEnd() }
            .filter { it.isNotBlank() }
            .takeLast(14)

        if (tail.isNotEmpty()) {
            val lastLines = tail.takeLast(6)
            val joined = lastLines.joinToString("\n")
            val lastLine = lastLines.last()
            val hasPromptPattern = PROMPT_CONTINUE_REGEX.containsMatchIn(lastLine) ||
                PROMPT_INLINE_YN_REGEX.containsMatchIn(lastLine) ||
                (BLOCKED_QUESTION_REGEX.containsMatchIn(joined) &&
                    lastLines.any {
                        PROMPT_NUMBERED_REGEX.containsMatchIn(it) ||
                            it.trimStart().startsWith("❯") ||
                            it.trimStart().startsWith("●") ||
                            it.trimStart().startsWith("○")
                    })
            if (hasPromptPattern) {
                return "blocked"
            }
            if (lastLines.any { WORKING_HINT_REGEX.containsMatchIn(it) }) {
                return "working"
            }
        }

        if (SPINNER_REGEX.containsMatchIn(terminalTitle)) {
            return "working"
        }
        if (lastOutputAtMs > 0L && nowMs - lastOutputAtMs <= ACTIVE_OUTPUT_WINDOW_MS) {
            return "working"
        }
        return "idle"
    }

    private fun detectAgentSession(
        agent: String,
        processes: List<ProcEntry>,
        rootfsDir: File,
        homePath: String,
    ): Map<String, Any?>? {
        val homeRel = homePath.trimStart('/')
        val guestHomeDir = File(rootfsDir, homeRel)
        return when (agent) {
            "claude" -> {
                for (p in processes) {
                    val sessionFile = File(guestHomeDir, ".claude/sessions/${p.pid}.json")
                    if (!sessionFile.isFile) continue
                    try {
                        val obj = JSONObject(sessionFile.readText())
                        if (obj.optString("kind") == "interactive" && obj.optInt("pid", -1) == p.pid) {
                            val id = obj.optString("sessionId")
                            if (id.isNotEmpty()) {
                                return mapOf(
                                    "agent" to "claude",
                                    "kind" to "id",
                                    "value" to id,
                                    "source" to "proc",
                                )
                            }
                        }
                    } catch (_: Throwable) {
                    }
                }
                null
            }
            "omp" -> {
                // Find most recently modified .omp session jsonl if updated within 2 minutes.
                val sessionsRoot = File(guestHomeDir, ".omp/agent/sessions")
                if (sessionsRoot.isDirectory) {
                    findNewestRecentJsonl(sessionsRoot, 2 * 60 * 1000L)?.let { file ->
                        val canonicalFile = try {
                            file.canonicalPath
                        } catch (_: Throwable) {
                            file.absolutePath
                        }
                        val canonicalRoot = try {
                            rootfsDir.canonicalPath
                        } catch (_: Throwable) {
                            rootfsDir.absolutePath
                        }
                        val rel = mapHostPathToGuest(canonicalFile, canonicalRoot)
                        if (rel.startsWith("/") && rel != canonicalFile) {
                            return mapOf(
                                "agent" to "omp",
                                "kind" to "path",
                                "value" to rel,
                                "source" to "fs",
                            )
                        }
                    }
                }
                null
            }
            else -> null
        }
    }

    private fun findNewestRecentJsonl(root: File, maxAgeMs: Long): File? {
        val now = System.currentTimeMillis()
        var best: File? = null
        var bestMtime = 0L
        val dirs = root.listFiles() ?: return null
        for (entry in dirs.take(40)) {
            if (entry.isFile && entry.name.endsWith(".jsonl")) {
                val m = entry.lastModified()
                if (now - m <= maxAgeMs && m > bestMtime) {
                    best = entry
                    bestMtime = m
                }
            } else if (entry.isDirectory) {
                val sub = entry.listFiles() ?: continue
                for (child in sub.take(40)) {
                    if (child.isFile && child.name.endsWith(".jsonl")) {
                        val m = child.lastModified()
                        if (now - m <= maxAgeMs && m > bestMtime) {
                            best = child
                            bestMtime = m
                        }
                    }
                }
            }
        }
        return best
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
}
