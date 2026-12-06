package dev.senzu.term

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets

/**
 * Persists lightweight metadata for open local workspaces, tabs, and panes
 * (label, cwd, worktree provenance, focus) so local terminal sessions can be
 * restored cleanly if Android kills the background process.
 */
object LocalStatePersistence {

    const val SCHEMA_VERSION = 1

    data class SavedPane(
        val id: String,
        val workspaceId: String,
        val tabId: String,
        val cwd: String,
        val label: String?,
        val focused: Boolean,
    )

    data class SavedTab(
        val id: String,
        val workspaceId: String,
        val number: Int,
        val label: String,
        val focused: Boolean,
    )

    data class SavedWorkspace(
        val id: String,
        val number: Int,
        val label: String,
        val focused: Boolean,
        val worktree: Map<String, Any?>? = null,
    )

    data class SavedSnapshot(
        val workspaces: List<SavedWorkspace>,
        val tabs: List<SavedTab>,
        val panes: List<SavedPane>,
    ) {
        val isEmpty: Boolean get() = workspaces.isEmpty() || panes.isEmpty()
    }

    fun encode(snapshot: SavedSnapshot): String {
        val root = JSONObject()
        root.put("version", SCHEMA_VERSION)
        val wsArr = JSONArray()
        for (ws in snapshot.workspaces) {
            val obj = JSONObject()
            obj.put("id", ws.id)
            obj.put("number", ws.number)
            obj.put("label", ws.label)
            obj.put("focused", ws.focused)
            if (ws.worktree != null) {
                obj.put("worktree", mapToJson(ws.worktree))
            }
            wsArr.put(obj)
        }
        root.put("workspaces", wsArr)

        val tabArr = JSONArray()
        for (tab in snapshot.tabs) {
            val obj = JSONObject()
            obj.put("id", tab.id)
            obj.put("workspace_id", tab.workspaceId)
            obj.put("number", tab.number)
            obj.put("label", tab.label)
            obj.put("focused", tab.focused)
            tabArr.put(obj)
        }
        root.put("tabs", tabArr)

        val paneArr = JSONArray()
        for (pane in snapshot.panes) {
            val obj = JSONObject()
            obj.put("id", pane.id)
            obj.put("workspace_id", pane.workspaceId)
            obj.put("tab_id", pane.tabId)
            obj.put("cwd", pane.cwd)
            if (pane.label != null) obj.put("label", pane.label)
            obj.put("focused", pane.focused)
            paneArr.put(obj)
        }
        root.put("panes", paneArr)
        return root.toString()
    }

    fun decode(raw: String, defaultWorkspacePrefix: String = "Workspace"): SavedSnapshot? {
        if (raw.isBlank()) return null
        return try {
            val root = JSONObject(raw)
            if (root.optInt("version", 0) != SCHEMA_VERSION) return null

            val workspaces = ArrayList<SavedWorkspace>()
            val wsArr = root.optJSONArray("workspaces") ?: JSONArray()
            for (i in 0 until wsArr.length()) {
                val obj = wsArr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").takeIf { it.isNotEmpty() } ?: continue
                val wtObj = obj.optJSONObject("worktree")
                workspaces.add(
                    SavedWorkspace(
                        id = id,
                        number = obj.optInt("number", i + 1),
                        label = obj.optString("label", "$defaultWorkspacePrefix ${i + 1}"),
                        focused = obj.optBoolean("focused", false),
                        worktree = wtObj?.let { jsonToMap(it) },
                    ),
                )
            }

            val tabs = ArrayList<SavedTab>()
            val tabArr = root.optJSONArray("tabs") ?: JSONArray()
            for (i in 0 until tabArr.length()) {
                val obj = tabArr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").takeIf { it.isNotEmpty() } ?: continue
                val wsId = obj.optString("workspace_id", "").takeIf { it.isNotEmpty() } ?: continue
                tabs.add(
                    SavedTab(
                        id = id,
                        workspaceId = wsId,
                        number = obj.optInt("number", i + 1),
                        label = obj.optString("label", "Shell ${i + 1}"),
                        focused = obj.optBoolean("focused", false),
                    ),
                )
            }

            val panes = ArrayList<SavedPane>()
            val paneArr = root.optJSONArray("panes") ?: JSONArray()
            for (i in 0 until paneArr.length()) {
                val obj = paneArr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "").takeIf { it.isNotEmpty() } ?: continue
                val wsId = obj.optString("workspace_id", "").takeIf { it.isNotEmpty() } ?: continue
                val tabId = obj.optString("tab_id", "").takeIf { it.isNotEmpty() } ?: continue
                val cwd = obj.optString("cwd", "").takeIf { it.startsWith("/") } ?: "/home/senzu"
                val label = if (obj.has("label") && !obj.isNull("label")) {
                    obj.optString("label", "").takeIf { it.isNotEmpty() }
                } else {
                    null
                }
                panes.add(
                    SavedPane(
                        id = id,
                        workspaceId = wsId,
                        tabId = tabId,
                        cwd = cwd,
                        label = label,
                        focused = obj.optBoolean("focused", false),
                    ),
                )
            }
            SavedSnapshot(workspaces = workspaces, tabs = tabs, panes = panes)
        } catch (_: Throwable) {
            null
        }
    }

    fun writeToFile(file: File, snapshot: SavedSnapshot) {
        if (snapshot.isEmpty) {
            if (file.exists()) file.delete()
            return
        }
        file.parentFile?.mkdirs()
        val tmp = File(file.parentFile, ".${file.name}.tmp")
        FileOutputStream(tmp).use { fos ->
            fos.write(encode(snapshot).toByteArray(StandardCharsets.UTF_8))
            fos.fd.sync()
        }
        if (!tmp.renameTo(file)) {
            tmp.copyTo(file, overwrite = true)
            tmp.delete()
        }
    }

    fun readFromFile(file: File): SavedSnapshot? {
        if (!file.isFile) return null
        return try {
            decode(file.readText(StandardCharsets.UTF_8))
        } catch (_: Throwable) {
            null
        }
    }

    private fun mapToJson(map: Map<String, Any?>): JSONObject {
        val obj = JSONObject()
        for ((k, v) in map) {
            obj.put(k, toJsonValue(v))
        }
        return obj
    }

    private fun toJsonValue(value: Any?): Any = when (value) {
        null -> JSONObject.NULL
        is Map<*, *> -> {
            val nested = JSONObject()
            for ((k, v) in value) {
                if (k is String) nested.put(k, toJsonValue(v))
            }
            nested
        }
        is Iterable<*> -> {
            val arr = JSONArray()
            for (item in value) arr.put(toJsonValue(item))
            arr
        }
        else -> value
    }

    private fun jsonToMap(obj: JSONObject): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>(obj.length())
        val keys = obj.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            out[key] = fromJsonValue(obj.get(key))
        }
        return out
    }

    private fun fromJsonValue(value: Any?): Any? = when (value) {
        null, JSONObject.NULL -> null
        is JSONObject -> jsonToMap(value)
        is JSONArray -> {
            val list = ArrayList<Any?>(value.length())
            for (i in 0 until value.length()) {
                list.add(fromJsonValue(value.get(i)))
            }
            list
        }
        else -> value
    }
}
