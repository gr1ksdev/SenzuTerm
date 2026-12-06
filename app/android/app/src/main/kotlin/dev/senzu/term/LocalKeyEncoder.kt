package dev.senzu.term

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets

/**
 * Encodes key-combo strings (e.g. `enter`, `esc`, `up`, `ctrl+c`, `alt+x`)
 * into VT/ANSI terminal byte sequences for a local PTY session.
 */
object LocalKeyEncoder {
    fun encodeKeys(keys: List<String>, cursorKeysApplicationMode: Boolean): ByteArray {
        val out = ByteArrayOutputStream()
        for (key in keys) {
            val bytes = encodeKey(key, cursorKeysApplicationMode)
            if (bytes.isNotEmpty()) {
                out.write(bytes)
            }
        }
        return out.toByteArray()
    }

    fun encodeKey(rawKey: String, cursorKeysApplicationMode: Boolean): ByteArray {
        if (rawKey.isEmpty()) return ByteArray(0)
        if (rawKey.length == 1) {
            return rawKey.toByteArray(StandardCharsets.UTF_8)
        }

        val parts = rawKey.split('+')
        var hasCtrl = false
        var hasAlt = false
        var hasShift = false
        var base = rawKey

        if (parts.size > 1) {
            val basePart = parts.last()
            val modParts = parts.dropLast(1)
            var allModifiers = true
            for (mod in modParts) {
                when (mod.lowercase()) {
                    "ctrl", "control" -> hasCtrl = true
                    "alt", "meta", "opt" -> hasAlt = true
                    "shift" -> hasShift = true
                    else -> allModifiers = false
                }
            }
            if (allModifiers) {
                base = if (basePart.isEmpty() && rawKey.endsWith("++")) "+" else basePart
            }
        }

        val normalized = base.lowercase()

        if (hasShift && !hasCtrl && !hasAlt && normalized == "tab") {
            return "\u001b[Z".toByteArray(StandardCharsets.US_ASCII)
        }

        if (hasCtrl) {
            val ctrlBytes = encodeCtrl(base, hasAlt, hasShift)
            if (ctrlBytes != null) return ctrlBytes
        }

        val baseBytes = encodeNamedOrChar(base, cursorKeysApplicationMode, hasShift)
        if (baseBytes.isEmpty()) return baseBytes

        if (hasAlt) {
            val prefixed = ByteArray(baseBytes.size + 1)
            prefixed[0] = 0x1B
            System.arraycopy(baseBytes, 0, prefixed, 1, baseBytes.size)
            return prefixed
        }
        return baseBytes
    }

    private fun encodeCtrl(base: String, hasAlt: Boolean, hasShift: Boolean): ByteArray? {
        val normalized = base.lowercase()
        val modParam = 1 + (if (hasShift) 1 else 0) + (if (hasAlt) 2 else 0) + 4

        val arrowLetter = when (normalized) {
            "up" -> 'A'
            "down" -> 'B'
            "right" -> 'C'
            "left" -> 'D'
            "home" -> 'H'
            "end" -> 'F'
            else -> null
        }
        if (arrowLetter != null) {
            return "\u001b[1;${modParam}$arrowLetter".toByteArray(StandardCharsets.US_ASCII)
        }

        val code: Int? = when {
            normalized == "space" || normalized == "@" -> 0x00
            base.length == 1 -> {
                val ch = base[0]
                when (ch) {
                    in 'a'..'z' -> ch.code - 'a'.code + 1
                    in 'A'..'Z' -> ch.code - 'A'.code + 1
                    '[' -> 0x1B
                    '\\' -> 0x1C
                    ']' -> 0x1D
                    '^' -> 0x1E
                    '_' -> 0x1F
                    '?' -> 0x7F
                    else -> null
                }
            }
            else -> null
        }
        if (code == null) return null
        return if (hasAlt) byteArrayOf(0x1B, code.toByte()) else byteArrayOf(code.toByte())
    }

    private fun encodeNamedOrChar(base: String, appCursor: Boolean, hasShift: Boolean): ByteArray {
        val normalized = base.lowercase()
        val seq: String? = when (normalized) {
            "enter", "return" -> "\r"
            "esc", "escape" -> "\u001b"
            "tab" -> "\t"
            "space" -> " "
            "plus" -> "+"
            "backspace", "bsp" -> "\u007f"
            "del", "delete" -> "\u001b[3~"
            "insert", "ins" -> "\u001b[2~"
            "up" -> if (appCursor) "\u001bOA" else "\u001b[A"
            "down" -> if (appCursor) "\u001bOB" else "\u001b[B"
            "right" -> if (appCursor) "\u001bOC" else "\u001b[C"
            "left" -> if (appCursor) "\u001bOD" else "\u001b[D"
            "home" -> if (appCursor) "\u001bOH" else "\u001b[H"
            "end" -> if (appCursor) "\u001bOF" else "\u001b[F"
            "pageup", "pgup" -> "\u001b[5~"
            "pagedown", "pgdn" -> "\u001b[6~"
            "f1" -> "\u001bOP"
            "f2" -> "\u001bOQ"
            "f3" -> "\u001bOR"
            "f4" -> "\u001bOS"
            "f5" -> "\u001b[15~"
            "f6" -> "\u001b[17~"
            "f7" -> "\u001b[18~"
            "f8" -> "\u001b[19~"
            "f9" -> "\u001b[20~"
            "f10" -> "\u001b[21~"
            "f11" -> "\u001b[23~"
            "f12" -> "\u001b[24~"
            else -> null
        }
        if (seq != null) {
            return seq.toByteArray(StandardCharsets.US_ASCII)
        }
        val text = if (hasShift && base.length == 1) base.uppercase() else base
        return text.toByteArray(StandardCharsets.UTF_8)
    }
}
