package dev.senzu.term

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.nio.charset.StandardCharsets

class LocalKeyEncoderTest {
    @Test
    fun encodesBasicControlAndNavigationKeys() {
        assertEquals("\r", String(LocalKeyEncoder.encodeKey("enter", false), StandardCharsets.US_ASCII))
        assertEquals("\u001b", String(LocalKeyEncoder.encodeKey("esc", false), StandardCharsets.US_ASCII))
        assertEquals("\t", String(LocalKeyEncoder.encodeKey("tab", false), StandardCharsets.US_ASCII))
        assertEquals("\u001b[Z", String(LocalKeyEncoder.encodeKey("shift+tab", false), StandardCharsets.US_ASCII))
        assertEquals("\u007f", String(LocalKeyEncoder.encodeKey("backspace", false), StandardCharsets.US_ASCII))
        assertEquals("\u001b[3~", String(LocalKeyEncoder.encodeKey("del", false), StandardCharsets.US_ASCII))
    }

    @Test
    fun respectsCursorKeysApplicationMode() {
        assertEquals("\u001b[A", String(LocalKeyEncoder.encodeKey("up", false), StandardCharsets.US_ASCII))
        assertEquals("\u001b[B", String(LocalKeyEncoder.encodeKey("down", false), StandardCharsets.US_ASCII))
        assertEquals("\u001bOA", String(LocalKeyEncoder.encodeKey("up", true), StandardCharsets.US_ASCII))
        assertEquals("\u001bOB", String(LocalKeyEncoder.encodeKey("down", true), StandardCharsets.US_ASCII))
        assertEquals("\u001b[H", String(LocalKeyEncoder.encodeKey("home", false), StandardCharsets.US_ASCII))
        assertEquals("\u001bOH", String(LocalKeyEncoder.encodeKey("home", true), StandardCharsets.US_ASCII))
    }

    @Test
    fun encodesCtrlAndAltChords() {
        assertArrayEquals(byteArrayOf(0x03), LocalKeyEncoder.encodeKey("ctrl+c", false))
        assertArrayEquals(byteArrayOf(0x04), LocalKeyEncoder.encodeKey("ctrl+d", false))
        assertArrayEquals(byteArrayOf(0x00), LocalKeyEncoder.encodeKey("ctrl+space", false))
        assertArrayEquals(byteArrayOf(0x1B, 'x'.code.toByte()), LocalKeyEncoder.encodeKey("alt+x", false))
        assertArrayEquals(byteArrayOf(0x1B, 0x12), LocalKeyEncoder.encodeKey("ctrl+alt+r", false))
        assertEquals("\u001b[1;5A", String(LocalKeyEncoder.encodeKey("ctrl+up", false), StandardCharsets.US_ASCII))
    }

    @Test
    fun encodesMultipleKeysInOrder() {
        val bytes = LocalKeyEncoder.encodeKeys(listOf("esc", ":", "q", "enter"), false)
        assertEquals("\u001b:q\r", String(bytes, StandardCharsets.US_ASCII))
    }
}
