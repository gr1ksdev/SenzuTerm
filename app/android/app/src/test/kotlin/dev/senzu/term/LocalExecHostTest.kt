package dev.senzu.term

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets

class LocalExecHostTest {
    @Test
    fun roundTripsFramesAndZeroLengthPayloads() {
        val buf = ByteArrayOutputStream()
        buf.write(LocalExecHost.encodeFrame(LocalExecHost.FRAME_STDOUT, "hello\n".toByteArray(StandardCharsets.UTF_8)))
        buf.write(LocalExecHost.encodeFrame(LocalExecHost.FRAME_STDERR, "warn".toByteArray(StandardCharsets.UTF_8)))
        buf.write(LocalExecHost.encodeFrame(LocalExecHost.FRAME_EOF, ByteArray(0)))
        buf.write(LocalExecHost.encodeFrame(LocalExecHost.FRAME_EXIT, byteArrayOf(0, 0, 0, 65)))

        val input = ByteArrayInputStream(buf.toByteArray())
        val f1 = LocalExecHost.readFrame(input)
        val f2 = LocalExecHost.readFrame(input)
        val f3 = LocalExecHost.readFrame(input)
        val f4 = LocalExecHost.readFrame(input)
        val eof = LocalExecHost.readFrame(input)

        assertEquals(LocalExecHost.FRAME_STDOUT, f1?.type)
        assertArrayEquals("hello\n".toByteArray(StandardCharsets.UTF_8), f1?.payload)
        assertEquals(LocalExecHost.FRAME_STDERR, f2?.type)
        assertArrayEquals("warn".toByteArray(StandardCharsets.UTF_8), f2?.payload)
        assertEquals(LocalExecHost.FRAME_EOF, f3?.type)
        assertEquals(0, f3?.payload?.size)
        assertEquals(LocalExecHost.FRAME_EXIT, f4?.type)
        assertEquals(65, LocalExecHost.parseExitFramePayload(f4!!.payload))
        assertNull(eof)
    }

    @Test
    fun parsesNegativeSignalExitAsNull() {
        val sigTerm = byteArrayOf(0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xF1.toByte()) // -15
        assertNull(LocalExecHost.parseExitFramePayload(sigTerm))
        assertEquals(0, LocalExecHost.parseExitFramePayload(byteArrayOf(0, 0, 0, 0)))
        assertEquals(127, LocalExecHost.parseExitFramePayload(byteArrayOf(0, 0, 0, 127)))
    }

    @Test
    fun buildsValidSingleLineJsonHeader() {
        val header = String(
            LocalExecHost.buildCommandHeader("sh -c 'echo \"hi\"\nexit 0'"),
            StandardCharsets.UTF_8,
        )
        assertEquals(1, header.count { it == '\n' })
        assertEquals('\n', header.last())
    }

    @Test
    fun execdPerlScriptCompilesCleanly() {
        val script = LocalExecHost.EXECD_SCRIPT
        assert(script.contains("my \$EXEC_DIR = \"/run/herdr-exec\";"))
        val perl = java.io.File("/usr/bin/perl")
        if (!perl.isFile) return
        val proc = ProcessBuilder(perl.absolutePath, "-c", "-")
            .redirectErrorStream(true)
            .start()
        proc.outputStream.use { it.write(script.toByteArray(StandardCharsets.UTF_8)) }
        val output = proc.inputStream.bufferedReader(StandardCharsets.UTF_8).readText()
        val code = proc.waitFor()
        assertEquals("perl -c failed:\n$output", 0, code)
    }

    @Test
    fun supportsDistinctExecSubdirsForMultipleDistros() {
        val exec = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val debian = LocalExecHost(ioExecutor = exec, execSubdir = "exec", threadPrefix = "SenzuTerm-local-exec") { _, _ -> }
            val arch = LocalExecHost(ioExecutor = exec, execSubdir = "exec-arch", threadPrefix = "SenzuTerm-local-arch-exec") { _, _ -> }
            assertEquals(false, debian.hasActiveExecs())
            assertEquals(false, arch.hasActiveExecs())
            assertEquals(false, debian.hasExec("exec-1"))
            assertEquals(false, arch.hasExec("exec-1"))
        } finally {
            exec.shutdownNow()
        }
    }
}
