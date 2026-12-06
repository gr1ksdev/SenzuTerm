package dev.senzu.term

import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.system.Os
import com.thothterm.linux.GardenRuntime
import com.thothterm.linux.GardenTermSession
import com.thothterm.linux.RootfsManager
import com.thothterm.logging.LogCategory
import com.thothterm.logging.ThothLog
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Supervises one persistent PRoot `execd` daemon inside the local Debian 13
 * environment and bridges non-PTY command executions (`keeper`, probes,
 * attaches) over a host-visible Unix socket (`LocalSocket`).
 *
 * Keeping a single persistent `--kill-on-exit` PRoot supervisor instead of
 * spawning one PRoot per command ensures `keeper start`'s double-forked
 * daemon survives `start` exit and `execClose()`, while allowing
 * `shutdownRuntime()` and resets to terminate all local processes cleanly.
 */
class LocalExecHost(
    private val ioExecutor: ExecutorService,
    private val execSubdir: String = "exec",
    private val rootfsProvider: () -> RootfsManager = { RootfsManager.get() },
    private val threadPrefix: String = "SenzuTerm-exec",
    private val onEvent: (type: String, payload: Map<String, Any?>) -> Unit,
) {

    data class Frame(val type: Byte, val payload: ByteArray) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Frame) return false
            return type == other.type && payload.contentEquals(other.payload)
        }

        override fun hashCode(): Int = 31 * type.toInt() + payload.contentHashCode()
    }

    private class ExecConn(
        val execId: String,
        val socket: LocalSocket,
        val output: OutputStream,
    ) {
        val writeLock = Any()
        val closed = AtomicBoolean(false)
        val exitEmitted = AtomicBoolean(false)
        @Volatile
        var inputClosed = false
    }

    private val daemonLock = Any()
    private val writeExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "$threadPrefix-write").apply { isDaemon = true }
    }
    private val activeExecs = ConcurrentHashMap<String, ExecConn>()

    @Volatile
    private var daemonProcess: Process? = null

    @Volatile
    private var daemonStderrTail = ""

    @Volatile
    private var socketPath: String? = null

    fun hasActiveExecs(): Boolean = activeExecs.isNotEmpty()

    fun hasExec(execId: String): Boolean = activeExecs.containsKey(execId)

    fun openExec(execId: String, command: String) {
        val sockPath = ensureStarted()
        val socket = LocalSocket(LocalSocket.SOCKET_STREAM)
        try {
            socket.connect(LocalSocketAddress(sockPath, LocalSocketAddress.Namespace.FILESYSTEM))
            val out = socket.outputStream
            val header = buildCommandHeader(command)
            out.write(header)
            out.flush()
            val conn = ExecConn(execId, socket, out)
            activeExecs[execId] = conn
            ioExecutor.execute { readLoop(conn) }
        } catch (t: Throwable) {
            try {
                socket.close()
            } catch (_: Throwable) {
            }
            throw t
        }
    }

    fun write(execId: String, bytes: ByteArray, onDone: (Throwable?) -> Unit) {
        val conn = activeExecs[execId]
        if (conn == null || conn.closed.get()) {
            onDone(IllegalStateException("Exec channel $execId is not open"))
            return
        }
        if (bytes.isEmpty()) {
            onDone(null)
            return
        }
        writeExecutor.execute {
            try {
                if (conn.closed.get() || conn.inputClosed) {
                    onDone(IllegalStateException("Exec input is closed"))
                    return@execute
                }
                synchronized(conn.writeLock) {
                    conn.output.write(encodeFrame(FRAME_STDIN, bytes))
                    conn.output.flush()
                }
                onDone(null)
            } catch (t: Throwable) {
                onDone(t)
            }
        }
    }

    fun closeInput(execId: String, onDone: (Throwable?) -> Unit) {
        val conn = activeExecs[execId]
        if (conn == null || conn.closed.get()) {
            onDone(null)
            return
        }
        writeExecutor.execute {
            try {
                if (!conn.closed.get() && !conn.inputClosed) {
                    conn.inputClosed = true
                    synchronized(conn.writeLock) {
                        conn.output.write(encodeFrame(FRAME_EOF, EMPTY_BYTES))
                        conn.output.flush()
                    }
                }
                onDone(null)
            } catch (_: Throwable) {
                onDone(null)
            }
        }
    }

    fun close(execId: String, onDone: () -> Unit) {
        val conn = activeExecs[execId]
        if (conn == null) {
            onDone()
            return
        }
        writeExecutor.execute {
            closeConn(conn, sendKill = true)
            onDone()
        }
    }

    fun stop() {
        val existing = ArrayList(activeExecs.values)
        for (conn in existing) {
            closeConn(conn, sendKill = true)
        }
        synchronized(daemonLock) {
            val proc = daemonProcess
            daemonProcess = null
            socketPath = null
            if (proc != null && isProcessAlive(proc)) {
                proc.destroy()
                val deadline = System.currentTimeMillis() + 1500L
                while (isProcessAlive(proc) && System.currentTimeMillis() < deadline) {
                    try {
                        Thread.sleep(25L)
                    } catch (_: InterruptedException) {
                        break
                    }
                }
                if (isProcessAlive(proc)) {
                    proc.destroyForcibly()
                }
            }
        }
    }

    private fun closeConn(conn: ExecConn, sendKill: Boolean) {
        if (!conn.closed.compareAndSet(false, true)) return
        if (sendKill) {
            try {
                synchronized(conn.writeLock) {
                    conn.output.write(encodeFrame(FRAME_KILL, EMPTY_BYTES))
                    conn.output.flush()
                }
            } catch (_: Throwable) {
            }
        }
        try {
            conn.socket.shutdownInput()
        } catch (_: Throwable) {
        }
        try {
            conn.socket.shutdownOutput()
        } catch (_: Throwable) {
        }
        try {
            conn.socket.close()
        } catch (_: Throwable) {
        }
        activeExecs.remove(conn.execId, conn)
        emitExitOnce(conn, null)
    }

    private fun emitExitOnce(conn: ExecConn, exitCode: Int?) {
        if (!conn.exitEmitted.compareAndSet(false, true)) return
        onEvent(
            "exec.exit",
            mapOf(
                "exec_id" to conn.execId,
                "exit_code" to exitCode,
            ),
        )
    }

    private fun readLoop(conn: ExecConn) {
        var emittedExitCode: Int? = null
        try {
            val input = conn.socket.inputStream
            while (!conn.closed.get()) {
                val frame = readFrame(input) ?: break
                when (frame.type) {
                    FRAME_STDOUT -> {
                        if (frame.payload.isNotEmpty()) {
                            onEvent(
                                "exec.stdout",
                                mapOf(
                                    "exec_id" to conn.execId,
                                    "bytes" to frame.payload,
                                ),
                            )
                        }
                    }
                    FRAME_STDERR -> {
                        if (frame.payload.isNotEmpty()) {
                            onEvent(
                                "exec.stderr",
                                mapOf(
                                    "exec_id" to conn.execId,
                                    "bytes" to frame.payload,
                                ),
                            )
                        }
                    }
                    FRAME_EXIT -> {
                        emittedExitCode = parseExitFramePayload(frame.payload)
                        break
                    }
                }
            }
        } catch (e: Throwable) {
            if (!conn.closed.get()) {
                ThothLog.w(LogCategory.SHELL, "Local exec ${conn.execId} stream ended: ${e.message}")
            }
        } finally {
            conn.closed.set(true)
            activeExecs.remove(conn.execId, conn)
            try {
                conn.socket.close()
            } catch (_: Throwable) {
            }
            emitExitOnce(conn, emittedExitCode)
        }
    }

    private fun ensureStarted(): String {
        synchronized(daemonLock) {
            val rootfs = rootfsProvider()
            val distroName = rootfs.image()?.distroName() ?: "Linux"
            if (!rootfs.isSupportedDevice) {
                throw IllegalStateException("$distroName local runtime requires ARM64.")
            }
            if (!rootfs.isReady) {
                throw IllegalStateException("$distroName runtime is not ready yet.")
            }

            val currentProc = daemonProcess
            val currentSock = socketPath
            if (currentProc != null && isProcessAlive(currentProc) && currentSock != null && pingSocket(currentSock)) {
                return currentSock
            }

            if (currentProc != null && isProcessAlive(currentProc)) {
                currentProc.destroyForcibly()
            }
            daemonProcess = null
            socketPath = null
            daemonStderrTail = ""

            GardenTermSession.prepareRuntime(rootfs)

            val runtimeDir = rootfs.prootTmpDir().parentFile
                ?: throw IllegalStateException("Runtime directory unavailable")
            val execDir = File(runtimeDir, execSubdir).canonicalFile
            if (!execDir.exists() && !execDir.mkdirs()) {
                throw IOException("Could not create ${execDir.absolutePath}")
            }
            // Host runtime/ is 0700 app-private; exec/ needs 0777 so guest UID 1000
            // (senzu under PRoot --root-id) can create its private s/ (0700) subdir.
            Os.chmod(execDir.absolutePath, 511) // 0777

            val scriptFile = File(execDir, "execd.pl")
            val tempScript = File(execDir, ".execd.pl.tmp")
            FileOutputStream(tempScript).use { fos ->
                fos.write(EXECD_SCRIPT.toByteArray(StandardCharsets.UTF_8))
                fos.fd.sync()
            }
            if (!tempScript.renameTo(scriptFile)) {
                throw IOException("Could not stage ${scriptFile.absolutePath}")
            }
            Os.chmod(scriptFile.absolutePath, 420) // 0644

            val readyFile = File(execDir, "ready")
            if (readyFile.exists()) readyFile.delete()
            val hostSockDir = File(execDir, "s")
            val hostSockFile = File(hostSockDir, "e.sock")
            if (hostSockFile.exists()) hostSockFile.delete()

            val runtime = GardenRuntime.from(rootfs, "xterm-256color")
            val argv = runtime.buildUserCommandArgv(
                "--kill-on-exit",
                "/bin/sh",
                "exec /usr/bin/perl $GUEST_EXECD_PATH",
                listOf("--bind=${execDir.absolutePath}:$GUEST_EXEC_DIR"),
            )
            val pb = ProcessBuilder(argv)
            pb.environment().clear()
            pb.environment().putAll(runtime.buildEnvironment())
            pb.redirectErrorStream(true)

            ThothLog.i(LogCategory.PROOT, "Starting persistent local exec supervisor")
            val proc = pb.start()
            try {
                proc.outputStream.close()
            } catch (_: Throwable) {
            }
            daemonProcess = proc
            startDaemonLogDrain(proc)

            val sockAbs = hostSockFile.absolutePath
            val deadline = System.currentTimeMillis() + START_TIMEOUT_MS
            while (System.currentTimeMillis() < deadline) {
                if (!isProcessAlive(proc)) {
                    val code = proc.exitValue()
                    val tail = daemonStderrTail.trim()
                    daemonProcess = null
                    throw IllegalStateException(
                        if (tail.isNotEmpty()) {
                            "Local exec supervisor exited ($code): $tail"
                        } else {
                            "Local exec supervisor exited unexpectedly ($code)"
                        },
                    )
                }
                if (readyFile.isFile && hostSockFile.exists() && pingSocket(sockAbs)) {
                    socketPath = sockAbs
                    return sockAbs
                }
                try {
                    Thread.sleep(25L)
                } catch (ie: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw IOException("Interrupted waiting for local exec supervisor", ie)
                }
            }

            proc.destroyForcibly()
            daemonProcess = null
            val tail = daemonStderrTail.trim()
            throw IOException(
                if (tail.isNotEmpty()) {
                    "Timed out starting local exec supervisor: $tail"
                } else {
                    "Timed out starting local exec supervisor"
                },
            )
        }
    }

    private fun startDaemonLogDrain(proc: Process) {
        ioExecutor.execute {
            val tail = StringBuilder()
            try {
                proc.inputStream.bufferedReader(StandardCharsets.UTF_8).use { reader ->
                    while (true) {
                        val line = reader.readLine() ?: break
                        ThothLog.d(LogCategory.PROOT, "execd: $line")
                        if (tail.length > 2048) {
                            tail.delete(0, tail.length - 1024)
                        }
                        if (tail.isNotEmpty()) tail.append('\n')
                        tail.append(line)
                        daemonStderrTail = tail.toString()
                    }
                }
            } catch (_: Throwable) {
            }
        }
    }

    private fun pingSocket(sockPath: String): Boolean {
        var sock: LocalSocket? = null
        return try {
            sock = LocalSocket(LocalSocket.SOCKET_STREAM)
            sock.connect(LocalSocketAddress(sockPath, LocalSocketAddress.Namespace.FILESYSTEM))
            sock.soTimeout = 1000
            val out = sock.outputStream
            out.write(PING_HEADER)
            out.flush()
            val buf = ByteArray(3)
            val n = sock.inputStream.read(buf)
            n >= 2 && buf[0] == 'O'.code.toByte() && buf[1] == 'K'.code.toByte()
        } catch (_: Throwable) {
            false
        } finally {
            try {
                sock?.close()
            } catch (_: Throwable) {
            }
        }
    }

    companion object {
        const val FRAME_STDOUT: Byte = 'O'.code.toByte()
        const val FRAME_STDERR: Byte = 'R'.code.toByte()
        const val FRAME_EXIT: Byte = 'X'.code.toByte()
        const val FRAME_STDIN: Byte = 'I'.code.toByte()
        const val FRAME_EOF: Byte = 'E'.code.toByte()
        const val FRAME_KILL: Byte = 'K'.code.toByte()

        private const val GUEST_EXEC_DIR = "/run/herdr-exec"
        private const val GUEST_EXECD_PATH = "$GUEST_EXEC_DIR/execd.pl"
        private const val START_TIMEOUT_MS = 15_000L
        private const val MAX_FRAME_BYTES = 16 * 1024 * 1024

        private val EMPTY_BYTES = ByteArray(0)
        private val PING_HEADER = "{\"ping\":true}\n".toByteArray(StandardCharsets.UTF_8)

        internal fun buildCommandHeader(command: String): ByteArray {
            val obj = JSONObject()
            obj.put("cmd", command)
            return (obj.toString() + "\n").toByteArray(StandardCharsets.UTF_8)
        }

        internal fun encodeFrame(type: Byte, payload: ByteArray): ByteArray {
            val len = payload.size
            val out = ByteArray(5 + len)
            out[0] = type
            out[1] = ((len ushr 24) and 0xFF).toByte()
            out[2] = ((len ushr 16) and 0xFF).toByte()
            out[3] = ((len ushr 8) and 0xFF).toByte()
            out[4] = (len and 0xFF).toByte()
            if (len > 0) {
                System.arraycopy(payload, 0, out, 5, len)
            }
            return out
        }

        internal fun readFrame(input: InputStream): Frame? {
            val header = ByteArray(5)
            val first = input.read()
            if (first < 0) return null
            header[0] = first.toByte()
            readFully(input, header, 1, 4)
            val len = ((header[1].toInt() and 0xFF) shl 24) or
                ((header[2].toInt() and 0xFF) shl 16) or
                ((header[3].toInt() and 0xFF) shl 8) or
                (header[4].toInt() and 0xFF)
            if (len < 0 || len > MAX_FRAME_BYTES) {
                throw IOException("Invalid exec frame length: $len")
            }
            val payload = ByteArray(len)
            if (len > 0) {
                readFully(input, payload, 0, len)
            }
            return Frame(header[0], payload)
        }

        internal fun parseExitFramePayload(payload: ByteArray): Int? {
            if (payload.size != 4) return null
            val code = ((payload[0].toInt() and 0xFF) shl 24) or
                ((payload[1].toInt() and 0xFF) shl 16) or
                ((payload[2].toInt() and 0xFF) shl 8) or
                (payload[3].toInt() and 0xFF)
            return if (code >= 0) code else null
        }

        private fun readFully(input: InputStream, buf: ByteArray, offset: Int, length: Int) {
            var read = 0
            while (read < length) {
                val n = input.read(buf, offset + read, length - read)
                if (n < 0) throw EOFException("Unexpected EOF in exec frame")
                read += n
            }
        }

        private fun isProcessAlive(proc: Process): Boolean {
            return try {
                proc.exitValue()
                false
            } catch (_: IllegalThreadStateException) {
                true
            }
        }

        internal val EXECD_SCRIPT = $$"""
            use strict;
            use warnings;
            use POSIX qw(:sys_wait_h setsid _exit);
            use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
            use Errno qw(EAGAIN EWOULDBLOCK EINTR);
            use IO::Socket::UNIX;
            use IO::Select;

            $SIG{PIPE} = 'IGNORE';

            my $EXEC_DIR = "/run/herdr-exec";
            my $SOCK_DIR = "$EXEC_DIR/s";
            my $SOCK_PATH = "$SOCK_DIR/e.sock";
            my $READY_PATH = "$EXEC_DIR/ready";

            sub build_path {
                my ($home) = @_;
                my %seen;
                my @out;
                my $add = sub {
                    my ($d) = @_;
                    if (defined $d && $d ne '' && !$seen{$d} && -d $d) {
                        $seen{$d} = 1;
                        push @out, $d;
                    }
                };
                for my $d (
                    "$home/.local/bin",
                    "$home/.local/share/herdr-mobile/acp-adapters/node_modules/.bin",
                    "$home/.bun/bin",
                    "$home/.cargo/bin",
                    "$home/.npm-global/bin",
                    "$home/.opencode/bin",
                    "$home/.kimi-code/bin",
                ) {
                    $add->($d);
                }
                my $nvm_base = "$home/.nvm/versions/node";
                if (opendir(my $dh, $nvm_base)) {
                    my @vers = sort { $b cmp $a } grep { $_ ne '.' && $_ ne '..' } readdir($dh);
                    closedir($dh);
                    for my $v (@vers) {
                        $add->("$nvm_base/$v/bin");
                    }
                }
                for my $d (split /:/, ($ENV{PATH} // '')) {
                    $add->($d);
                }
                for my $d ("/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin") {
                    $add->($d);
                }
                return join(":", @out);
            }

            sub build_frame {
                my ($ftype, $payload) = @_;
                $payload //= '';
                return $ftype . pack("N", length($payload)) . $payload;
            }

            sub set_nonblock {
                my ($fh) = @_;
                my $flags = fcntl($fh, F_GETFL, 0);
                return if !defined $flags;
                fcntl($fh, F_SETFL, $flags | O_NONBLOCK);
            }

            sub cp_utf8 {
                my ($cp) = @_;
                my $s = chr($cp);
                utf8::encode($s);
                return $s;
            }

            sub parse_header {
                my ($line) = @_;
                return ('ping', undef) if $line =~ /"ping"\s*:\s*true\b/;
                if ($line =~ /"cmd"\s*:\s*"((?:[^"\\]|\\.)*)"/s) {
                    my $raw = $1;
                    my $out = '';
                    my $len = length($raw);
                    my $i = 0;
                    while ($i < $len) {
                        my $ch = substr($raw, $i, 1);
                        if ($ch ne '\\') {
                            $out .= $ch;
                            $i++;
                            next;
                        }
                        $i++;
                        last if $i >= $len;
                        my $esc = substr($raw, $i, 1);
                        $i++;
                        if    ($esc eq '"')  { $out .= '"'; }
                        elsif ($esc eq '\\') { $out .= '\\'; }
                        elsif ($esc eq '/')  { $out .= '/'; }
                        elsif ($esc eq 'b')  { $out .= "\b"; }
                        elsif ($esc eq 'f')  { $out .= "\f"; }
                        elsif ($esc eq 'n')  { $out .= "\n"; }
                        elsif ($esc eq 'r')  { $out .= "\r"; }
                        elsif ($esc eq 't')  { $out .= "\t"; }
                        elsif ($esc eq 'u' && $i + 4 <= $len) {
                            my $hex = substr($raw, $i, 4);
                            $i += 4;
                            my $code = hex($hex);
                            if ($code >= 0xD800 && $code <= 0xDBFF && $i + 6 <= $len && substr($raw, $i, 2) eq '\\u') {
                                my $lo = hex(substr($raw, $i + 2, 4));
                                if ($lo >= 0xDC00 && $lo <= 0xDFFF) {
                                    $i += 6;
                                    $code = 0x10000 + (($code - 0xD800) << 10) + ($lo - 0xDC00);
                                }
                            }
                            $out .= cp_utf8($code);
                        } else {
                            $out .= $esc;
                        }
                    }
                    return ('cmd', $out);
                }
                return ('invalid', undef);
            }

            sub read_header {
                my ($conn) = @_;
                my $buf = '';
                while (1) {
                    my $nl = index($buf, "\n");
                    if ($nl >= 0) {
                        my $line = substr($buf, 0, $nl);
                        my $rest = substr($buf, $nl + 1);
                        return ($line, $rest);
                    }
                    die "header too large" if length($buf) > 1024 * 1024;
                    my $chunk = '';
                    my $n = sysread($conn, $chunk, 4096);
                    if (!defined $n) {
                        next if $! == EINTR;
                        die "read error: $!";
                    }
                    die "eof before header" if $n == 0;
                    $buf .= $chunk;
                }
            }

            sub write_all_blocking {
                my ($fh, $data) = @_;
                my $off = 0;
                my $len = length($data);
                while ($off < $len) {
                    my $n = syswrite($fh, $data, $len - $off, $off);
                    if (!defined $n) {
                        next if $! == EINTR;
                        return 0;
                    }
                    $off += $n;
                }
                return 1;
            }

            sub handle_conn {
                my ($conn) = @_;
                my ($kind, $cmd, $in_buf);
                eval {
                    my $line;
                    ($line, $in_buf) = read_header($conn);
                    ($kind, $cmd) = parse_header($line);
                };
                if ($@) {
                    close($conn);
                    return;
                }
                if ($kind eq 'ping') {
                    write_all_blocking($conn, "OK\n");
                    close($conn);
                    return;
                }
                if ($kind ne 'cmd' || !defined $cmd || $cmd eq '') {
                    write_all_blocking($conn, build_frame("R", "invalid exec command\n"));
                    write_all_blocking($conn, build_frame("X", pack("N", 64)));
                    close($conn);
                    return;
                }

                my $home = $ENV{HOME} || "/home/senzu";
                my $cwd = (-d $home) ? $home : "/";
                my %child_env = %ENV;
                $child_env{HOME} = $home;
                $child_env{PATH} = build_path($home);
                $child_env{HERDR_MOBILE_NO_PANE} = "1";

                my ($in_r, $in_w, $out_r, $out_w, $err_r, $err_w);
                if (!pipe($in_r, $in_w) || !pipe($out_r, $out_w) || !pipe($err_r, $err_w)) {
                    write_all_blocking($conn, build_frame("R", "pipe failed: $!\n"));
                    write_all_blocking($conn, build_frame("X", pack("N", 127)));
                    close($conn);
                    return;
                }

                my $pid = fork();
                if (!defined $pid) {
                    write_all_blocking($conn, build_frame("R", "fork failed: $!\n"));
                    write_all_blocking($conn, build_frame("X", pack("N", 127)));
                    close($_) for ($in_r, $in_w, $out_r, $out_w, $err_r, $err_w, $conn);
                    return;
                }

                if ($pid == 0) {
                    $SIG{PIPE} = 'DEFAULT';
                    $SIG{CHLD} = 'DEFAULT';
                    close($conn);
                    close($in_w);
                    close($out_r);
                    close($err_r);
                    setsid();
                    open(STDIN,  "<&", $in_r)  or _exit(127);
                    open(STDOUT, ">&", $out_w) or _exit(127);
                    open(STDERR, ">&", $err_w) or _exit(127);
                    close($in_r);
                    close($out_w);
                    close($err_w);
                    chdir($cwd);
                    %ENV = %child_env;
                    exec("/bin/sh", "-c", $cmd);
                    _exit(127);
                }

                close($in_r);
                close($out_w);
                close($err_w);

                set_nonblock($conn);
                set_nonblock($out_r);
                set_nonblock($err_r);
                set_nonblock($in_w);

                my $conn_fd = fileno($conn);
                my $out_fd  = fileno($out_r);
                my $err_fd  = fileno($err_r);
                my $in_fd   = fileno($in_w);

                my $r_sel = IO::Select->new($conn, $out_r, $err_r);
                my $w_sel = IO::Select->new();

                my $conn_wbuf = '';
                my $stdin_buf = '';
                my $stdin_closed = 0;
                my $stdin_eof = 0;
                my $stdin_reg = 0;
                my $stdout_open = 1;
                my $stderr_open = 1;
                my $conn_open = 1;
                my $conn_w_reg = 0;
                my $kill_deadline = undef;
                my $sigkilled = 0;
                my $child_exited = 0;
                my $rc = 0;

                my $kill_pg = sub {
                    my ($sig) = @_;
                    kill(-$sig, $pid) or kill($sig, $pid);
                };

                my $drop_conn = sub {
                    return if !$conn_open;
                    $conn_open = 0;
                    $conn_wbuf = '';
                    $r_sel->remove($conn);
                    if ($conn_w_reg) {
                        $w_sel->remove($conn);
                        $conn_w_reg = 0;
                    }
                };

                my $sync_conn = sub {
                    return if !$conn_open;
                    my $want_w = length($conn_wbuf) > 0 ? 1 : 0;
                    if ($want_w && !$conn_w_reg) {
                        $w_sel->add($conn);
                        $conn_w_reg = 1;
                    } elsif (!$want_w && $conn_w_reg) {
                        $w_sel->remove($conn);
                        $conn_w_reg = 0;
                    }
                };

                my $queue_frame = sub {
                    my ($ftype, $payload) = @_;
                    return if !$conn_open;
                    my $frame = build_frame($ftype, $payload);
                    if ($conn_wbuf eq '') {
                        my $n = syswrite($conn, $frame);
                        if (defined $n) {
                            $frame = substr($frame, $n);
                        } elsif ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                            $drop_conn->();
                            return;
                        }
                    }
                    if ($frame ne '') {
                        $conn_wbuf .= $frame;
                        $sync_conn->();
                    }
                };

                my $close_stdin = sub {
                    return if $stdin_closed;
                    $stdin_closed = 1;
                    if ($stdin_reg) {
                        $w_sel->remove($in_w);
                        $stdin_reg = 0;
                    }
                    close($in_w);
                };

                my $sync_stdin = sub {
                    return if $stdin_closed;
                    my $want_w = length($stdin_buf) > 0 ? 1 : 0;
                    if ($want_w && !$stdin_reg) {
                        $w_sel->add($in_w);
                        $stdin_reg = 1;
                    } elsif (!$want_w && $stdin_reg) {
                        $w_sel->remove($in_w);
                        $stdin_reg = 0;
                    }
                    if ($stdin_eof && $stdin_buf eq '') {
                        $close_stdin->();
                    }
                };

                my $consume_frames = sub {
                    while (length($in_buf) >= 5) {
                        my $ftype = substr($in_buf, 0, 1);
                        my $flen = unpack("N", substr($in_buf, 1, 4));
                        last if length($in_buf) < 5 + $flen;
                        my $payload = substr($in_buf, 5, $flen);
                        substr($in_buf, 0, 5 + $flen, '');
                        if ($ftype eq "I") {
                            if (!$stdin_closed && !$stdin_eof && $payload ne '') {
                                $stdin_buf .= $payload;
                                $sync_stdin->();
                            }
                        } elsif ($ftype eq "E") {
                            $stdin_eof = 1;
                            $sync_stdin->();
                        } elsif ($ftype eq "K") {
                            if (!$child_exited && !defined $kill_deadline) {
                                $kill_pg->(15); # SIGTERM
                                $kill_deadline = time() + 2;
                            }
                            $close_stdin->();
                        }
                    }
                };

                my $check_child = sub {
                    return if $child_exited;
                    my $w = waitpid($pid, WNOHANG);
                    if ($w == $pid || $w == -1) {
                        $child_exited = 1;
                        my $st = $?;
                        if ($st & 127) {
                            $rc = -($st & 127);
                        } else {
                            $rc = ($st >> 8);
                        }
                    }
                };

                $consume_frames->();
                while ($stdout_open || $stderr_open || !$child_exited) {
                    $check_child->();
                    last if !$conn_open && !$stdout_open && !$stderr_open;
                    if (defined $kill_deadline && !$sigkilled && time() >= $kill_deadline) {
                        if (!$child_exited) {
                            $kill_pg->(9); # SIGKILL
                        }
                        $sigkilled = 1;
                        last if !$conn_open;
                    }
                    if ($r_sel->count() == 0 && $w_sel->count() == 0) {
                        select(undef, undef, undef, 0.05);
                        next;
                    }
                    my ($r_ready, $w_ready) = IO::Select->select($r_sel, $w_sel, undef, 0.1);
                    for my $fh (@{$r_ready || []}) {
                        my $fd = fileno($fh);
                        next unless defined $fd;
                        if ($stdout_open && $fd == $out_fd) {
                            my $data = '';
                            my $n = sysread($out_r, $data, 65536);
                            if (defined $n && $n > 0) {
                                $queue_frame->("O", $data);
                            } elsif (defined $n || ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR)) {
                                $r_sel->remove($out_r);
                                close($out_r);
                                $stdout_open = 0;
                            }
                        } elsif ($stderr_open && $fd == $err_fd) {
                            my $data = '';
                            my $n = sysread($err_r, $data, 65536);
                            if (defined $n && $n > 0) {
                                $queue_frame->("R", $data);
                            } elsif (defined $n || ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR)) {
                                $r_sel->remove($err_r);
                                close($err_r);
                                $stderr_open = 0;
                            }
                        } elsif ($conn_open && $fd == $conn_fd) {
                            my $chunk = '';
                            my $n = sysread($conn, $chunk, 65536);
                            if (defined $n && $n > 0) {
                                $in_buf .= $chunk;
                                $consume_frames->();
                            } elsif (defined $n || ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR)) {
                                $drop_conn->();
                                $close_stdin->();
                                if (!$child_exited && !defined $kill_deadline) {
                                    $kill_pg->(15);
                                    $kill_deadline = time() + 2;
                                }
                            }
                        }
                    }
                    for my $fh (@{$w_ready || []}) {
                        my $fd = fileno($fh);
                        next unless defined $fd;
                        if ($conn_open && $fd == $conn_fd && $conn_wbuf ne '') {
                            my $n = syswrite($conn, $conn_wbuf, length($conn_wbuf) > 65536 ? 65536 : length($conn_wbuf));
                            if (defined $n) {
                                substr($conn_wbuf, 0, $n, '');
                                $sync_conn->();
                            } elsif ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                                $drop_conn->();
                                $close_stdin->();
                                if (!$child_exited && !defined $kill_deadline) {
                                    $kill_pg->(15);
                                    $kill_deadline = time() + 2;
                                }
                            }
                        } elsif (!$stdin_closed && $fd == $in_fd && $stdin_buf ne '') {
                            my $n = syswrite($in_w, $stdin_buf, length($stdin_buf) > 65536 ? 65536 : length($stdin_buf));
                            if (defined $n) {
                                substr($stdin_buf, 0, $n, '');
                                $sync_stdin->();
                            } elsif ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                                $stdin_buf = '';
                                $close_stdin->();
                            }
                        }
                    }
                }

                $close_stdin->();
                if (!$conn_open && !$child_exited) {
                    $kill_pg->(9);
                }
                if (!$child_exited) {
                    my $w = waitpid($pid, 0);
                    if ($w == $pid) {
                        my $st = $?;
                        if ($st & 127) {
                            $rc = -($st & 127);
                        } else {
                            $rc = ($st >> 8);
                        }
                    }
                }

                if ($conn_open) {
                    $queue_frame->("X", pack("N", $rc & 0xFFFFFFFF));
                    my $flush_deadline = time() + 5;
                    while ($conn_open && $conn_wbuf ne '' && time() < $flush_deadline) {
                        my (undef, $w_ready) = IO::Select->select(undef, $w_sel, undef, 0.1);
                        for my $fh (@{$w_ready || []}) {
                            my $fd = fileno($fh);
                            next unless defined $fd && $fd == $conn_fd;
                            my $n = syswrite($conn, $conn_wbuf, length($conn_wbuf) > 65536 ? 65536 : length($conn_wbuf));
                            if (defined $n) {
                                substr($conn_wbuf, 0, $n, '');
                                $sync_conn->();
                            } elsif ($! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                                $drop_conn->();
                            }
                        }
                    }
                }

                close($out_r) if $stdout_open;
                close($err_r) if $stderr_open;
                close($conn);
            }

            sub main {
                $SIG{CHLD} = sub {
                    while (waitpid(-1, WNOHANG) > 0) {}
                };
                if (!-d $SOCK_DIR) {
                    mkdir($SOCK_DIR, 0700) or die "mkdir $SOCK_DIR: $!";
                }
                chmod(0700, $SOCK_DIR);
                unlink($SOCK_PATH) if -e $SOCK_PATH;
                my $srv = IO::Socket::UNIX->new(
                    Type   => SOCK_STREAM,
                    Local  => $SOCK_PATH,
                    Listen => 64,
                ) or die "bind $SOCK_PATH: $!";
                chmod(0600, $SOCK_PATH);
                my $tmp_ready = "$READY_PATH.tmp";
                open(my $rf, ">", $tmp_ready) or die "write $tmp_ready: $!";
                print $rf $$;
                close($rf);
                rename($tmp_ready, $READY_PATH) or die "rename $READY_PATH: $!";
                while (1) {
                    while (waitpid(-1, WNOHANG) > 0) {}
                    my $conn = $srv->accept();
                    if (!$conn) {
                        next if $! == EINTR;
                        last;
                    }
                    my $hpid = fork();
                    if (!defined $hpid) {
                        close($conn);
                        next;
                    }
                    if ($hpid == 0) {
                        $SIG{CHLD} = 'DEFAULT';
                        close($srv);
                        handle_conn($conn);
                        _exit(0);
                    }
                    close($conn);
                }
            }

            main();
        """.trimIndent()
    }
}
