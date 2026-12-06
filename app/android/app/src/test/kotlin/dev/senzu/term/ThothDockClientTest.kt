package dev.senzu.term

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.charset.StandardCharsets
import java.util.ArrayDeque
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class ThothDockClientTest {

    private class FakeTransport(
        vararg responses: ByteArray,
    ) : ThothDockClient.SocketTransport {
        private val queue = ArrayDeque<ByteArray>().apply { addAll(responses) }
        val requests = mutableListOf<String>()

        override fun connect(timeoutMs: Int): ThothDockClient.SocketConnection {
            val respBytes = queue.pollFirst()
                ?: error("No fake response queued")
            val out = ByteArrayOutputStream()
            val input = ByteArrayInputStream(respBytes)
            return object : ThothDockClient.SocketConnection {
                override val input: InputStream = input
                override val output: OutputStream = out
                override fun close() {
                    requests.add(String(out.toByteArray(), StandardCharsets.UTF_8))
                }
            }
        }
    }

    private fun frame(type: Int, text: String): ByteArray {
        val payload = text.toByteArray(StandardCharsets.UTF_8)
        val hdr = ByteArray(8)
        hdr[0] = type.toByte()
        hdr[4] = ((payload.size ushr 24) and 0xff).toByte()
        hdr[5] = ((payload.size ushr 16) and 0xff).toByte()
        hdr[6] = ((payload.size ushr 8) and 0xff).toByte()
        hdr[7] = (payload.size and 0xff).toByte()
        return hdr + payload
    }

    @Test
    fun parsesContentLengthAndChunkedResponses() {
        val lenResp = ("HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\n{\"ok\":true}\n ").toByteArray()
        val parsed1 = ThothDockClient.parseResponse(ByteArrayInputStream(lenResp))
        assertEquals(200, parsed1.status)
        assertEquals("{\"ok\":true}\n ", parsed1.text())

        val chunkedResp = ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
            "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n").toByteArray()
        val parsed2 = ThothDockClient.parseResponse(ByteArrayInputStream(chunkedResp))
        assertEquals(200, parsed2.status)
        assertEquals("hello world", parsed2.text())
    }

    @Test
    fun pullsImageStreamingProgressAndHandlesMidStreamError() {
        val okNdjson = (
            "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" +
                "{\"status\":\"Pulling from library/busybox\",\"id\":\"latest\"}\n" +
                "{\"status\":\"Downloading\",\"id\":\"abc123\",\"progressDetail\":{\"current\":50,\"total\":100}}\n" +
                "{\"status\":\"Status: Downloaded newer image for busybox:latest\"}\n"
            ).toByteArray()
        val transport = FakeTransport(okNdjson)
        val client = ThothDockClient(transport)
        val events = mutableListOf<ThothDockClient.PullProgressEvent>()
        client.pullImage("busybox:latest") { events.add(it) }

        assertEquals(3, events.size)
        assertEquals("Downloading", events[1].status)
        assertEquals("abc123", events[1].id)
        assertEquals(50L, events[1].current)
        assertEquals(100L, events[1].total)
        assertTrue(transport.requests[0].startsWith("POST /images/create?fromImage=busybox%3Alatest HTTP/1.0"))

        val errNdjson = (
            "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" +
                "{\"status\":\"Pulling from library/nope\"}\n" +
                "{\"error\":\"manifest unknown\",\"errorDetail\":{\"message\":\"manifest unknown\"}}\n"
            ).toByteArray()
        val errClient = ThothDockClient(FakeTransport(errNdjson))
        val ex = assertThrows(ThothDockClient.ApiException::class.java) {
            errClient.pullImage("nope:latest") {}
        }
        assertEquals("manifest unknown", ex.message)
    }

    @Test
    fun executesCommandInContainerWithDemuxedStreamsAndExitCode() {
        val createResp = "HTTP/1.0 201 Created\r\nContent-Length: 13\r\n\r\n{\"Id\":\"ex-1\"}".toByteArray()
        val startHead = "HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\n\r\n".toByteArray()
        val startBody = frame(1, "hello stdout\n") + frame(2, "warn stderr\n")
        val inspectBody = "{\"Running\":false,\"ExitCode\":7}"
        val inspectResp = "HTTP/1.0 200 OK\r\nContent-Length: ${inspectBody.toByteArray().size}\r\n\r\n$inspectBody".toByteArray()

        val transport = FakeTransport(createResp, startHead + startBody, inspectResp)
        val client = ThothDockClient(transport)

        val out = client.execCommand("c1", listOf("sh", "-c", "echo hi"))
        assertEquals(7, out.exitCode)
        assertEquals("hello stdout\n", out.stdout)
        assertEquals("warn stderr\n", out.stderr)
        assertFalse(out.truncated)
        assertTrue(transport.requests[0].startsWith("POST /containers/c1/exec HTTP/1.0"))
        assertTrue(transport.requests[1].startsWith("POST /exec/ex-1/start HTTP/1.0"))
        assertTrue(transport.requests[2].startsWith("GET /exec/ex-1/json HTTP/1.0"))
    }

    @Test
    fun validatesContainerAndVolumeIdentifiers() {
        assertEquals("my-app_1.0", ThothDockClient.validateContainerIdOrName("my-app_1.0"))
        assertThrows(IllegalArgumentException::class.java) {
            ThothDockClient.validateContainerIdOrName("../etc")
        }
        assertThrows(IllegalArgumentException::class.java) {
            ThothDockClient.validateContainerIdOrName("bad name")
        }
        assertThrows(IllegalArgumentException::class.java) {
            ThothDockClient.validateSimpleName("bad/vol", "volume")
        }
    }

    @Test
    fun demuxReadsMultipleFramesCleanly() {
        val bytes = frame(1, "line1\n") + frame(2, "err1\n")
        val input = ByteArrayInputStream(bytes)
        val f1 = ThothDockClient.nextDemuxFrame(input)!!
        assertEquals(1, f1.first)
        assertArrayEquals("line1\n".toByteArray(), f1.second)
        val f2 = ThothDockClient.nextDemuxFrame(input)!!
        assertEquals(2, f2.first)
        assertArrayEquals("err1\n".toByteArray(), f2.second)
        assertEquals(null, ThothDockClient.nextDemuxFrame(input))
    }

    @Test
    fun handlesDeleteResponsesForImagesContainersAndVolumes() {
        val imgBody = "[{\"Untagged\":\"postgres:17-alpine\"},{\"Deleted\":\"sha256:abc\"}]"
        val imgResp = ("HTTP/1.0 200 OK\r\nContent-Length: ${imgBody.toByteArray().size}\r\n\r\n$imgBody").toByteArray()
        val noContentResp = "HTTP/1.0 204 No Content\r\nContent-Length: 0\r\n\r\n".toByteArray()
        val transport = FakeTransport(imgResp, noContentResp, noContentResp)
        val client = ThothDockClient(transport)

        val imgRes = client.removeImage("postgres:17-alpine", force = true)
        assertEquals(listOf("postgres:17-alpine"), imgRes.untagged)
        assertEquals(listOf("sha256:abc"), imgRes.deleted)
        assertTrue(transport.requests[0].startsWith("DELETE /images/postgres%3A17-alpine?force=1 HTTP/1.0"))

        client.removeContainer("c1", force = false)
        assertTrue(transport.requests[1].startsWith("DELETE /containers/c1 HTTP/1.0"))

        client.removeVolume("pgdata", force = false)
        assertTrue(transport.requests[2].startsWith("DELETE /volumes/pgdata HTTP/1.0"))
    }

    @Test
    fun handlesHttp409ConflictAndMapsErrorCodes() {
        val imgMsg = "{\"message\":\"conflict: unable to delete abc (must be forced) - image is being used by stopped container c1\"}"
        val img409 = "HTTP/1.0 409 Conflict\r\nContent-Length: ${imgMsg.toByteArray().size}\r\n\r\n$imgMsg".toByteArray()
        val volMsg = "{\"message\":\"remove pgdata: volume is in use - [c1]\"}"
        val vol409 = "HTTP/1.0 409 Conflict\r\nContent-Length: ${volMsg.toByteArray().size}\r\n\r\n$volMsg".toByteArray()
        val ctrMsg = "{\"message\":\"You cannot remove a restarting container c1. Stop the container before attempting removal or force remove\"}"
        val ctr409 = "HTTP/1.0 409 Conflict\r\nContent-Length: ${ctrMsg.toByteArray().size}\r\n\r\n$ctrMsg".toByteArray()
        val notFoundMsg = "{\"message\":\"no such volume: gone\"}"
        val vol404 = "HTTP/1.0 404 Not Found\r\nContent-Length: ${notFoundMsg.toByteArray().size}\r\n\r\n$notFoundMsg".toByteArray()

        val client = ThothDockClient(FakeTransport(img409, vol409, ctr409, vol404))

        val exImg = assertThrows(ThothDockClient.ApiException::class.java) { client.removeImage("postgres:17-alpine") }
        assertEquals(409, exImg.status)
        assertTrue(exImg.message!!.contains("must be forced"))
        assertEquals("conflict", ThothDockController.mapClientError(exImg).code)

        val exVol = assertThrows(ThothDockClient.ApiException::class.java) { client.removeVolume("pgdata") }
        assertEquals(409, exVol.status)
        assertTrue(exVol.message!!.contains("volume is in use"))
        assertEquals("conflict", ThothDockController.mapClientError(exVol).code)

        val exCtr = assertThrows(ThothDockClient.ApiException::class.java) { client.removeContainer("c1") }
        assertEquals(409, exCtr.status)
        assertTrue(exCtr.message!!.contains("restarting container"))

        val ex404 = assertThrows(ThothDockClient.ApiException::class.java) { client.inspectVolume("gone") }
        assertEquals(404, ex404.status)
        assertEquals("not_found", ThothDockController.mapClientError(ex404).code)
    }

    @Test
    fun distinguishesTimeoutFromIoErrorAndNeverRetriesDeleteOnTimeout() {
        var connectAttempts = 0
        val timeoutTransport = object : ThothDockClient.SocketTransport {
            override fun connect(timeoutMs: Int): ThothDockClient.SocketConnection {
                connectAttempts++
                return object : ThothDockClient.SocketConnection {
                    override val input: InputStream = object : InputStream() {
                        override fun read(): Int = throw SocketTimeoutException("read timed out")
                    }
                    override val output: OutputStream = ByteArrayOutputStream()
                    override fun close() {}
                }
            }
        }
        val client = ThothDockClient(timeoutTransport)
        val timeoutEx = assertThrows(SocketTimeoutException::class.java) {
            client.removeContainer("c1", timeoutMs = 50)
        }
        assertEquals(1, connectAttempts)
        val mappedTimeout = ThothDockController.mapClientError(timeoutEx)
        assertEquals("timeout", mappedTimeout.code)
        assertEquals(mapOf("timeout" to true), mappedTimeout.details)

        val mappedIo = ThothDockController.mapClientError(IOException("connection refused"))
        assertEquals("dock_io", mappedIo.code)
    }

    @Test
    fun handlesSlowBackendWithinAndBeyondSocketTimeout() {
        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val received = CopyOnWriteArrayList<String>()
        val backendDone = CountDownLatch(1)
        val serverThread = Thread {
            try {
                // Request 1: slow backend exceeding client timeout (250ms delay vs 60ms timeout)
                server.accept().use { sock ->
                    val req = readHttpHead(sock.getInputStream())
                    received.add(req)
                    Thread.sleep(250)
                    try {
                        sock.getOutputStream().write("HTTP/1.0 204 No Content\r\nContent-Length: 0\r\n\r\n".toByteArray())
                        sock.getOutputStream().flush()
                    } catch (_: IOException) {
                    }
                }
                // Request 2: slow backend completing inside generous timeout (40ms delay vs 500ms timeout)
                server.accept().use { sock ->
                    val req = readHttpHead(sock.getInputStream())
                    received.add(req)
                    Thread.sleep(40)
                    sock.getOutputStream().write("HTTP/1.0 204 No Content\r\nContent-Length: 0\r\n\r\n".toByteArray())
                    sock.getOutputStream().flush()
                }
            } finally {
                backendDone.countDown()
            }
        }
        serverThread.isDaemon = true
        serverThread.start()

        val tcpTransport = object : ThothDockClient.SocketTransport {
            override fun connect(timeoutMs: Int): ThothDockClient.SocketConnection {
                val sock = Socket("127.0.0.1", server.localPort)
                sock.soTimeout = timeoutMs
                return object : ThothDockClient.SocketConnection {
                    override val input: InputStream = sock.getInputStream()
                    override val output: OutputStream = sock.getOutputStream()
                    override fun close() = sock.close()
                }
            }
        }
        try {
            val client = ThothDockClient(tcpTransport)
            assertThrows(SocketTimeoutException::class.java) {
                client.removeVolume("slow-vol", timeoutMs = 60)
            }
            // Should succeed when backend finishes within timeout
            client.removeVolume("slow-vol", timeoutMs = 500)
            assertTrue(backendDone.await(2, TimeUnit.SECONDS))
            assertEquals(2, received.size)
            assertTrue(received[0].startsWith("DELETE /volumes/slow-vol HTTP/1.0"))
            assertTrue(received[1].startsWith("DELETE /volumes/slow-vol HTTP/1.0"))
        } finally {
            server.close()
        }
    }

    private fun readHttpHead(input: InputStream): String {
        val sb = StringBuilder()
        var state = 0
        while (state < 4) {
            val b = input.read()
            if (b < 0) break
            sb.append(b.toChar())
            state = when {
                (state == 0 || state == 2) && b == '\r'.code -> state + 1
                (state == 1 || state == 3) && b == '\n'.code -> state + 1
                b == '\r'.code -> 1
                else -> 0
            }
        }
        return sb.toString()
    }
}
