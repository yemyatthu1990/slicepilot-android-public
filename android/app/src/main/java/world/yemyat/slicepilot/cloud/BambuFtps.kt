package world.yemyat.slicepilot.cloud

import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.tracking.EventNotifier
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/**
 * Files to and from Bambu Lab printers over implicit FTPS (:990), in the order curl and ftplib use.
 *
 * X1C, P2S and H2D run vsFTPd. It answers the TLS handshake of a data connection only after the command that
 * needs the connection, and it wants the TLS session of the control connection there ("522 session reuse
 * required"). Android looks a session up by the host and port of the socket, see [Connection].
 */
internal object BambuFtps {
    const val PORT = 990
    private const val TAG = "LanPrintBambu"
    private const val USER = "bblp"
    private const val BACK_WITHIN_NS = 45_000_000_000

    /** Printers that announced TLS for the data connection and then did not get it going, as an A1 may. */
    private val plainDataHosts = Collections.synchronizedSet(mutableSetOf<String>())

    private enum class Stage { CONNECT, DATA_TLS, TRANSFER }

    /** The connection failed or broke off, so another try may work. [reply]: what the printer said about it. */
    private class Lost(
        val stage: Stage,
        val reason: IOException,
        val reply: Reply? = null,
    ) : Exception(reason)

    /** The printer said no, and would say it again. */
    private class Refused(
        val shown: String,
    ) : Exception(shown)

    private class Reply(
        val code: Int,
        val text: String,
    ) {
        val ok get() = code in 200..299

        val shown get() = AppStrings.get(R.string.lan_bambu_ftps_transfer_failed, code, text.take(80))
    }

    /** Sends [file] and returns when the printer has all of it. A broken-off upload starts over. */
    suspend fun upload(
        file: File,
        name: String,
        host: String,
        accessCode: String,
        port: Int = PORT,
        onPercent: (Int) -> Unit,
    ): CloudResult<Unit> =
        retrying(host, tries = 3) { plainData ->
            session(host, port, accessCode, plainData) { session ->
                try {
                    if (!session.store(file, name, onPercent)) session.waitForWholeFile(name, file.length())
                } catch (e: CancellationException) {
                    session.removeCancelled(name)
                    throw e
                }
            }
        }

    /** The raw `LIST` lines of [folder], nothing when it does not exist. */
    suspend fun list(
        folder: String,
        host: String,
        accessCode: String,
        port: Int = PORT,
    ): CloudResult<String> =
        retrying(host, tries = 1) { plainData -> session(host, port, accessCode, plainData) { it.list(folder) } }

    suspend fun download(
        path: String,
        target: File,
        host: String,
        accessCode: String,
        port: Int = PORT,
        onBytes: (Long) -> Unit,
    ): CloudResult<Unit> =
        retrying(host, tries = 1) { plainData ->
            session(host, port, accessCode, plainData) { it.retrieve(path, target, onBytes) }
        }

    suspend fun delete(
        path: String,
        host: String,
        accessCode: String,
        port: Int = PORT,
    ): CloudResult<Unit> =
        retrying(host, tries = 1) {
            session(host, port, accessCode, plainData = false) { session ->
                val reply = session.command("DELE $path")
                if (!reply.ok) throw Refused(reply.shown)
            }
        }

    /** Tries again after a lost connection, and without TLS on the data connection for a printer that can't do it. */
    private suspend fun <T> retrying(
        host: String,
        tries: Int,
        work: suspend (plainData: Boolean) -> T,
    ): CloudResult<T> {
        var plainData = host in plainDataHosts
        var failures = 0
        var backBy: Long? = null
        while (true) {
            var away = false
            try {
                val result = work(plainData)
                if (plainData) plainDataHosts += host
                return CloudResult.Ok(result)
            } catch (e: Refused) {
                return CloudResult.Err(e.shown)
            } catch (e: Lost) {
                Log.w(TAG, "FTPS lost at ${e.stage}, code ${e.reply?.code}: ${e.reason}")
                if (e.stage == Stage.DATA_TLS) plainData = !plainData
                // Once the printer has answered, the phone may just need a while to be back on the Wi-Fi.
                away = e.stage == Stage.CONNECT && backBy.let { it != null && System.nanoTime() < it }
                if (e.stage != Stage.CONNECT) backBy = System.nanoTime() + BACK_WITHIN_NS
                if (!away && (e.stage != Stage.DATA_TLS || !plainData)) {
                    // A printer that does not answer at all is asked only twice, each time takes 10 s.
                    failures += if (e.stage == Stage.CONNECT && e.reason is SocketTimeoutException) 2 else 1
                    if (failures >= tries) {
                        EventNotifier.trackEvent(
                            "lan_bambu_ftps_lost",
                            mapOf("stage" to e.stage.name, "code" to (e.reply?.code ?: 0), "reason" to e.reason.toString().take(100)),
                        )
                        return CloudResult.Err(
                            when {
                                e.reply != null -> e.reply.shown
                                e.stage == Stage.CONNECT && e.reason.answerWasNotTls() -> AppStrings.get(R.string.lan_err_printer_busy)
                                e.stage == Stage.CONNECT -> AppStrings.get(R.string.lan_err_unreachable_wifi, host)
                                else -> AppStrings.get(R.string.lan_err_wifi_too_slow)
                            },
                        )
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                return CloudResult.Err(e.message ?: e.javaClass.simpleName)
            }
            delay(if (away) 2_000 else if (failures < 2) 1_000 else 10_000)
        }
    }

    /** A printer with too many open connections says "421" without TLS. Android only reports that it couldn't read it. */
    private fun IOException.answerWasNotTls() =
        this is SSLException && listOf("TLS packet header", "WRONG_VERSION_NUMBER").any { it in message.orEmpty() }

    /** Logs in and runs blocking [work]. Cancelling ends whatever it is waiting for. */
    private suspend fun <T> session(
        host: String,
        port: Int,
        accessCode: String,
        plainData: Boolean,
        work: (Session) -> T,
    ): T =
        coroutineScope {
            val watch = Watch()
            val running =
                async(Dispatchers.IO) {
                    runCatching { Session(host, port, accessCode, plainData, watch).use(work) }
                }
            val ticks =
                launch {
                    while (true) {
                        delay(1_000)
                        watch.endStuckWaits()
                    }
                }
            try {
                running.await().getOrThrow()
            } catch (e: CancellationException) {
                watch.cancel()
                throw e
            } finally {
                ticks.cancel()
            }
        }

    /** Knows all connections of one transfer. Java has no time limit for writing and can't interrupt a wait. */
    private class Watch {
        private val connections = CopyOnWriteArrayList<Connection>()

        @Volatile var cancelled = false
            private set

        fun add(connection: Connection) {
            connections += connection
        }

        fun cancel() {
            cancelled = true
            connections.forEach { if (it.waitedMs() != null) it.abort() }
        }

        /** A printer that takes nothing for half a minute will not take the rest either. */
        fun endStuckWaits() = connections.forEach { if ((it.waitedMs() ?: 0) > 30_000) it.abort() }
    }

    private const val MISSING = -1L
    private const val UNKNOWN = -2L

    /** One login at the printer's file service. Everything here blocks. */
    private class Session(
        private val host: String,
        private val port: Int,
        private val accessCode: String,
        plainData: Boolean,
        private val watch: Watch,
    ) : Closeable {
        /** One factory for all connections, it keeps the TLS session. */
        private val tls: SSLSocketFactory = LanPrintMonitorBambu.trustAllSslContext().socketFactory
        private val control = Connection(port, watch)
        private var data: Connection? = null
        private var received = ByteArray(0)
        private val protectsData: Boolean

        init {
            try {
                try {
                    control.connect(host, port)
                    control.startTls(tls, host, 15_000)
                } catch (e: IOException) {
                    throw Lost(Stage.CONNECT, e)
                }
                val greeting = reply()
                if (!greeting.ok) throw Refused(AppStrings.get(R.string.lan_bambu_ftps_step_failed, "greeting", greeting.code))
                command("USER $USER")
                val login = command("PASS $accessCode")
                if (!login.ok) throw Refused(AppStrings.get(R.string.lan_bambu_ftps_access_code, login.code))
                command("PBSZ 0")
                protectsData = !plainData && command("PROT P").ok
                if (!protectsData) command("PROT C")
                command("TYPE I")
            } catch (e: Exception) {
                control.close()
                throw e
            }
        }

        override fun close() {
            data?.close()
            runCatching { send("QUIT") }
            runCatching { control.finish() }
            control.close()
        }

        fun command(
            line: String,
            timeoutMs: Int = 30_000,
        ): Reply {
            send(line)
            return reply(timeoutMs)
        }

        private fun send(line: String) =
            try {
                control.write("$line\r\n".toByteArray())
            } catch (e: IOException) {
                throw Lost(Stage.TRANSFER, e)
            }

        private fun reply(timeoutMs: Int = 30_000): Reply =
            try {
                val first = line(timeoutMs)
                val code = first.take(3).toIntOrNull() ?: 0
                if (first.startsWith("-", 3)) while (!line(timeoutMs).startsWith("$code ")) Unit
                Reply(code, first)
            } catch (e: IOException) {
                throw Lost(Stage.TRANSFER, e)
            }

        private fun line(timeoutMs: Int): String {
            val buffer = ByteArray(1024)
            while (true) {
                val end = received.indexOf('\n'.code.toByte())
                if (end >= 0) {
                    val line = String(received, 0, end).trim()
                    received = received.copyOfRange(end + 1, received.size)
                    return line
                }
                val count = control.read(buffer, timeoutMs)
                if (count < 0) throw EOFException("closed by the printer")
                received += buffer.copyOf(count)
            }
        }

        /** With the answer to something that failed on the data connection, which often names the cause. */
        private fun lost(
            stage: Stage,
            reason: IOException,
        ): Lost {
            val reply =
                try {
                    reply(3_000)
                } catch (_: Lost) {
                    null
                }
            return Lost(stage, reason, reply?.takeIf { it.code >= 400 })
        }

        /** Opens a data connection for [line]: TCP first, then the command, then TLS. None when the printer says no. */
        private fun open(line: String): Pair<Connection?, Reply> {
            val passive = command("PASV")
            val numbers = Regex("""\d+""").findAll(passive.text.drop(4)).map { it.value.toInt() }.toList()
            if (passive.code != 227 || numbers.size < 6) {
                throw Refused(AppStrings.get(R.string.lan_bambu_ftps_step_failed, "PASV", passive.code))
            }
            val opened = Connection(port, watch)
            data = opened
            try {
                opened.connect(host, numbers[4] * 256 + numbers[5])
            } catch (e: IOException) {
                throw Lost(Stage.TRANSFER, e)
            }
            send(line)
            var secured = !protectsData

            fun secure() {
                if (secured) return
                secured = true
                try {
                    opened.startTls(tls, host, 20_000)
                } catch (e: IOException) {
                    throw lost(Stage.DATA_TLS, e)
                }
            }
            val answer =
                try {
                    reply(if (protectsData) 8_000 else 30_000)
                } catch (e: Lost) {
                    if (!protectsData || e.reason !is SocketTimeoutException) throw e
                    // Perhaps this printer answers only after the handshake.
                    secure()
                    reply()
                }
            if (answer.code == 522 && !protectsData) {
                // This printer does want TLS here, so the try before only had a bad connection.
                throw Lost(Stage.DATA_TLS, IOException("TLS required"), answer)
            }
            if (answer.code !in 100..199) return null to answer
            secure()
            return opened to answer
        }

        /** Sends the file; false when the printer has not said within 25 s that it has all of it. */
        fun store(
            file: File,
            name: String,
            onPercent: (Int) -> Unit,
        ): Boolean =
            file.inputStream().use { input ->
                val size = file.length()
                // After a lost connection the printer may still hold the try before open, for minutes. Both would write
                // into one file, or this one would have to wait (vsFTPd).
                command("DELE /$name")
                val (data, answer) = open("STOR /$name")
                if (data == null) throw storageProblem(answer) ?: Refused(answer.shown)
                val buffer = ByteArray(64 * 1024)
                var sent = 0L
                var shown = -1
                while (true) {
                    val count = input.read(buffer)
                    try {
                        if (count < 0) data.finish() else data.write(buffer, count)
                    } catch (e: IOException) {
                        val lost = lost(Stage.TRANSFER, e)
                        throw storageProblem(lost.reply) ?: lost
                    }
                    if (count < 0) break
                    sent += count
                    val percent = (sent * 100 / size).toInt()
                    if (percent != shown) onPercent(percent)
                    shown = percent
                }
                // The data connection stays open until the answer: closing it could throw away what is still on its way.
                confirms(name, size, 25_000)
            }

        /** The printer has not confirmed the upload. An A1 may still be writing the file out, and some never say so. */
        fun waitForWholeFile(
            name: String,
            size: Long,
        ) {
            val end = System.nanoTime() + 120_000_000_000
            while (true) {
                // This connection is still waiting for its answer.
                val seen =
                    try {
                        Session(host, port, accessCode, plainData = false, watch).use { it.size(name) }
                    } catch (e: Lost) {
                        throw Lost(Stage.TRANSFER, e.reason, e.reply)
                    }
                when (seen) {
                    size, UNKNOWN -> return
                    MISSING -> throw Lost(Stage.TRANSFER, EOFException("no file"))
                }
                if (System.nanoTime() > end) throw Lost(Stage.TRANSFER, SocketTimeoutException("$seen of $size bytes"))
                if (confirms(name, size, 5_000)) return
            }
        }

        /** Whether the printer says that it has the whole file; false when it says nothing for [timeoutMs]. */
        private fun confirms(
            name: String,
            size: Long,
            timeoutMs: Int,
        ): Boolean {
            val reply =
                try {
                    reply(timeoutMs)
                } catch (_: Lost) {
                    return false
                }
            if (reply.ok) return true
            storageProblem(reply)?.let { throw it }
            // Some printers answer 426 although the file is complete.
            val whole =
                try {
                    size(name) == size
                } catch (_: Lost) {
                    false
                }
            if (!whole) throw Lost(Stage.TRANSFER, EOFException("incomplete"), reply)
            return true
        }

        private fun storageProblem(reply: Reply?): Refused? =
            reply?.takeIf { it.code in setOf(452, 552, 553) }?.let { Refused(AppStrings.get(R.string.lan_bambu_sd_card, it.code)) }

        /** Leaves no half file behind that could be started at the printer. */
        fun removeCancelled(name: String) {
            data?.abort()
            control.cancellable = false
            runCatching { reply(3_000) }
            runCatching { command("DELE /$name", 3_000) }
        }

        private fun size(name: String): Long {
            val reply = command("SIZE /$name")
            return when (reply.code) {
                213 -> reply.text.drop(4).trim().toLongOrNull() ?: UNKNOWN
                550 -> MISSING
                else -> UNKNOWN
            }
        }

        fun list(folder: String): String {
            val (data, answer) = open("LIST $folder")
            if (data == null) {
                if (answer.code == 550) return ""
                throw Refused(AppStrings.get(R.string.lan_bambu_ftps_step_failed, "LIST", answer.code))
            }
            val listing = ByteArrayOutputStream()
            receive(data) { bytes, count -> listing.write(bytes, 0, count) }
            return listing.toString("UTF-8")
        }

        fun retrieve(
            path: String,
            target: File,
            onBytes: (Long) -> Unit,
        ) {
            val (data, answer) = open("RETR $path")
            if (data == null) throw Refused(answer.shown)
            target.parentFile?.mkdirs()
            val part = File(target.parentFile, "${target.name}.part")
            try {
                var written = 0L
                part.outputStream().use { output ->
                    receive(data) { bytes, count ->
                        output.write(bytes, 0, count)
                        written += count
                        onBytes(written)
                    }
                }
                val done = reply()
                if (!done.ok || written == 0L) throw Refused(done.shown)
                target.delete()
                if (!part.renameTo(target)) part.copyTo(target)
            } finally {
                part.delete()
            }
        }

        private fun receive(
            data: Connection,
            take: (ByteArray, Int) -> Unit,
        ) {
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count =
                    try {
                        data.read(buffer, 30_000)
                    } catch (e: IOException) {
                        throw lost(Stage.TRANSFER, e)
                    }
                if (count < 0) return
                take(buffer, count)
            }
        }
    }

    /**
     * A TCP connection, with TLS 1.2 on top after [startTls]. Every connection of a login names [controlPort] as its
     * port, because Android keeps and finds the TLS session under what the socket below says.
     */
    private class Connection(
        private val controlPort: Int,
        private val watch: Watch,
    ) : Closeable {
        private val plain =
            object : Socket() {
                override fun getPort() = controlPort
            }
        private var secure: SSLSocket? = null

        /** Since when this waits in a call that only closing the socket can end, 0 = not at all. */
        @Volatile private var waitingSince = 0L

        @Volatile var cancellable = true

        init {
            watch.add(this)
        }

        fun waitedMs(): Long? = waitingSince.takeIf { it != 0L }?.let { (System.nanoTime() - it) / 1_000_000 }

        private inline fun <T> waiting(work: () -> T): T {
            waitingSince = System.nanoTime()
            try {
                checkCancelled()
                return work()
            } catch (e: IOException) {
                checkCancelled()
                throw e
            } finally {
                waitingSince = 0
            }
        }

        private fun checkCancelled() {
            if (cancellable && watch.cancelled) throw CancellationException()
        }

        fun connect(
            host: String,
            port: Int,
        ) = waiting {
            plain.tcpNoDelay = true
            // Android would buffer megabytes, and the percentage would be at 100 long before the printer has them.
            plain.sendBufferSize = 256 * 1024
            plain.connect(InetSocketAddress(host, port), 10_000)
        }

        fun startTls(
            factory: SSLSocketFactory,
            host: String,
            timeoutMs: Int,
        ) = waiting {
            // Closing the TLS layer leaves the connection below open, see finish().
            val socket = factory.createSocket(plain, host, controlPort, false) as SSLSocket
            socket.enabledProtocols = arrayOf("TLSv1.2")
            socket.soTimeout = timeoutMs
            socket.startHandshake()
            secure = socket
        }

        /** Waits in short steps, so that it ends soon after a cancel. */
        fun read(
            buffer: ByteArray,
            timeoutMs: Int,
        ): Int {
            val socket = secure ?: plain
            socket.soTimeout = 250
            val end = System.nanoTime() + timeoutMs * 1_000_000L
            while (true) {
                checkCancelled()
                try {
                    return socket.getInputStream().read(buffer)
                } catch (e: SocketTimeoutException) {
                    if (System.nanoTime() > end) throw e
                }
            }
        }

        fun write(
            bytes: ByteArray,
            count: Int = bytes.size,
        ) = waiting { (secure ?: plain).getOutputStream().write(bytes, 0, count) }

        /** Tells the other side that nothing more comes, so that it sees the end of the file and not a broken connection. */
        fun finish() =
            waiting {
                secure?.close()
                // The other side may have closed by now, which is fine.
                runCatching { plain.shutdownOutput() }
            }

        /** Throws away what has not been sent yet. */
        fun abort() {
            // Closing alone does not wake a thread that is blocked in the TLS layer.
            runCatching { plain.shutdownOutput() }
            runCatching { plain.setSoLinger(true, 0) }
            close()
        }

        override fun close() {
            runCatching { plain.close() }
        }
    }
}
