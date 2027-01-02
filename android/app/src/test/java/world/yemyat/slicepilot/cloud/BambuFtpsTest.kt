package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.KeyStore
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class BambuFtpsTest {
    private val content = ByteArray(3_000_000) { (it * 31 % 251).toByte() }

    private suspend fun send(
        printer: Printer,
        accessCode: String = CODE,
        onPercent: (Int) -> Unit = {},
    ): CloudResult<Unit> {
        val file = File.createTempFile("bambu", ".3mf").apply { writeBytes(content) }
        try {
            return BambuFtps.upload(file, "Häuschen.gcode.3mf", printer.host, accessCode, printer.port, onPercent)
        } finally {
            file.delete()
        }
    }

    private fun upload(
        printer: Printer,
        accessCode: String = CODE,
        onPercent: (Int) -> Unit = {},
    ) = runBlocking { withTimeout(30_000) { send(printer, accessCode, onPercent) } }

    @Test
    fun theWholeFileGetsThere() =
        Printer().use { printer ->
            val shown = mutableListOf<Int>()
            assertEquals(CloudResult.Ok(Unit), upload(printer) { shown += it })
            assertArrayEquals(content, printer.files["/Häuschen.gcode.3mf"])
            assertEquals(shown.sorted().distinct(), shown)
            assertEquals(100, shown.last())
        }

    @Test
    fun aCompleteFileCountsWhateverThePrinterSays() =
        Printer(afterUpload = { _, _ -> "426 Failure reading network stream." }).use { printer ->
            assertEquals(CloudResult.Ok(Unit), upload(printer))
            assertEquals(1, printer.uploads)
        }

    @Test
    fun aBrokenOffUploadStartsOver() =
        Printer(takes = { if (it == 1) 500_000 else Int.MAX_VALUE }).use { printer ->
            assertEquals(CloudResult.Ok(Unit), upload(printer))
            assertEquals(2, printer.uploads)
            assertArrayEquals(content, printer.files["/Häuschen.gcode.3mf"])
            // The printer may still be writing the first one out.
            val order = printer.commands.map { it.substringBefore(' ') }.filter { it == "DELE" || it == "STOR" }
            assertEquals(listOf("DELE", "STOR", "DELE", "STOR"), order)
        }

    @Test
    fun anUploadGoesOnWhenThePhoneIsBackOnTheWifi() {
        lateinit var wifi: Printer
        Printer(takes = { if (it == 1) 500_000 else Int.MAX_VALUE }, duringUpload = { if (wifi.uploads == 1) wifi.disappear(4_000) }).use { printer ->
            wifi = printer
            assertEquals(CloudResult.Ok(Unit), upload(printer))
            assertEquals(2, printer.uploads)
            assertArrayEquals(content, printer.files["/Häuschen.gcode.3mf"])
        }
    }

    @Test
    fun aRefusedAccessCodeIsAskedOnlyOnce() =
        Printer().use { printer ->
            assertEquals(CloudResult.Err(AppStrings.get(R.string.lan_bambu_ftps_access_code, 530)), upload(printer, "00000000"))
            assertEquals(1, printer.commands.count { it.startsWith("PASS") })
        }

    @Test
    fun aFullCardIsNotTriedAgain() =
        Printer(afterUpload = { _, _ -> "552 No space left." }).use { printer ->
            assertEquals(CloudResult.Err(AppStrings.get(R.string.lan_bambu_sd_card, 552)), upload(printer))
            assertEquals(1, printer.uploads)
        }

    @Test
    fun aPrinterWithoutTlsOnItsDataConnectionGetsThePlainFile() =
        Printer(securesData = false).use { printer ->
            assertEquals(CloudResult.Ok(Unit), upload(printer))
            assertArrayEquals(content, printer.files["/Häuschen.gcode.3mf"])
            assertEquals("remembered", CloudResult.Ok(Unit), upload(printer))
            assertEquals(1, printer.commands.count { it == "PROT P" })
        }

    @Test
    fun aBadConnectionIsNotTakenForAPrinterWithoutTls() =
        Printer(breaksFirstHandshake = true, wantsTls = true).use { printer ->
            assertEquals(CloudResult.Ok(Unit), upload(printer))
            assertEquals(listOf("PROT P", "PROT C", "PROT P"), printer.commands.filter { it.startsWith("PROT") })
        }

    @Test
    fun cancellingLeavesNoHalfFile() {
        val reached = CountDownLatch(1)
        val goOn = CountDownLatch(1)
        Printer(duringUpload = { reached.countDown(); goOn.await() }).use { printer ->
            runBlocking {
                val print = launch(Dispatchers.IO) { send(printer) }
                assertTrue(reached.await(10, TimeUnit.SECONDS))
                print.cancel()
                goOn.countDown()
                withTimeout(5_000) { print.cancelAndJoin() }
            }
            assertEquals(1, printer.uploads)
            assertTrue(printer.files.toString(), printer.files.isEmpty())
            assertTrue("DELE /Häuschen.gcode.3mf" in printer.commands)
        }
    }

    @Test
    fun timeLapsesAreListedLoadedAndDeleted() =
        Printer().use { printer ->
            printer.files["/timelapse/video_2026-12-30.avi"] = content
            runBlocking {
                assertEquals(CloudResult.Ok(""), BambuFtps.list("/nothing", printer.host, CODE, printer.port))
                val listing = (BambuFtps.list("/timelapse", printer.host, CODE, printer.port) as CloudResult.Ok).value
                val video = LanTimelapse.parseBambuFtpsList(listing).single()
                assertEquals(content.size.toLong(), video.sizeBytes)
                val target = File.createTempFile("video", ".avi")
                var got = 0L
                assertEquals(CloudResult.Ok(Unit), BambuFtps.download(video.remotePath, target, printer.host, CODE, printer.port) { got = it })
                assertArrayEquals(content, target.readBytes())
                assertEquals(content.size.toLong(), got)
                target.delete()
                assertFalse(File("$target.part").exists())
                assertEquals(CloudResult.Ok(Unit), BambuFtps.delete(video.remotePath, printer.host, CODE, printer.port))
                assertTrue(printer.files.isEmpty())
            }
        }

    /** Like the vsFTPd in an X1C: it secures a data connection only after the command that needs it. */
    private class Printer(
        private val securesData: Boolean = true,
        private val wantsTls: Boolean = false,
        private val breaksFirstHandshake: Boolean = false,
        /** How many bytes it takes of an upload (1, 2, …) before it breaks off. */
        private val takes: (upload: Int) -> Int = { Int.MAX_VALUE },
        private val duringUpload: () -> Unit = {},
        private val afterUpload: (upload: Int, size: Int) -> String = { _, _ -> "226 Transfer complete." },
    ) : Closeable {
        /** An own address each, because the app remembers how a printer wants its data. */
        val host = "127.0.0.${addresses++}"
        private var socket = ServerSocket(0, 5, InetAddress.getByName(host))
        val port = socket.localPort
        val files = ConcurrentHashMap<String, ByteArray>()
        val commands: MutableList<String> = Collections.synchronizedList(mutableListOf())

        @Volatile var uploads = 0
        private var handshakes = 0

        init {
            listen()
        }

        /** As when the phone loses its Wi-Fi: nobody answers any more, for that long. */
        fun disappear(ms: Long) {
            if (socket.isClosed) return
            socket.close()
            thread(isDaemon = true) {
                Thread.sleep(ms)
                socket = ServerSocket(port, 5, InetAddress.getByName(host))
                listen()
            }
        }

        private fun listen() {
            val socket = socket
            thread(isDaemon = true) {
                try {
                    while (true) {
                        val client = socket.accept()
                        thread(isDaemon = true) {
                            try {
                                serve(client)
                            } catch (_: IOException) {
                            }
                        }
                    }
                } catch (_: IOException) {
                }
            }
        }

        private fun secure(plain: Socket): Socket =
            (tls.socketFactory.createSocket(plain, null, plain.port, true) as SSLSocket).apply {
                useClientMode = false
                startHandshake()
            }

        private fun serve(plain: Socket) {
            val control = secure(plain)
            val lines = control.getInputStream().bufferedReader()

            fun say(text: String) = control.getOutputStream().write("$text\r\n".toByteArray())
            var passive: ServerSocket? = null
            var protects = false

            fun transfer(work: (Socket) -> String) {
                val data = passive!!.accept()
                if (wantsTls && !protects) return say("522 Data connections must be encrypted.")
                say("150 Ok.")
                if (protects && (!securesData || breaksFirstHandshake && ++handshakes == 1)) {
                    data.close()
                    return say("426 Failure in the handshake.")
                }
                say((if (protects) secure(data) else data).use(work))
            }
            say("220-Welcome")
            say("220 (vsFTPd 3.0.5)")
            while (true) {
                val line = lines.readLine() ?: return
                commands += line
                val path = line.substringAfter(' ')
                when (line.substringBefore(' ')) {
                    "USER" -> say("331 Please specify the password.")
                    "PASS" -> say(if (path == CODE) "230 Login successful." else "530 Login incorrect.")
                    "PBSZ", "TYPE" -> say("200 Ok.")
                    "PROT" -> {
                        protects = path == "P"
                        say("200 Ok.")
                    }
                    "PASV" -> {
                        passive = ServerSocket(0, 1, InetAddress.getByName(host))
                        say("227 Entering Passive Mode (0,0,0,0,${passive!!.localPort / 256},${passive!!.localPort % 256}).")
                    }
                    "STOR" -> transfer { store(it, path) }
                    "RETR" ->
                        transfer {
                            it.getOutputStream().write(files.getValue(path))
                            "226 Transfer complete."
                        }
                    "LIST" ->
                        if (files.keys.none { it.startsWith("$path/") }) {
                            say("550 Failed to open directory.")
                        } else {
                            transfer { data ->
                                files.forEach { (name, bytes) ->
                                    val row = "-rw-r--r--    1 0        0        ${bytes.size} Dec 30 12:34 ${name.removePrefix("$path/")}\r\n"
                                    data.getOutputStream().write(row.toByteArray())
                                }
                                "226 Directory send OK."
                            }
                        }
                    "SIZE" -> say(files[path]?.let { "213 ${it.size}" } ?: "550 Could not get file size.")
                    "DELE" -> say(if (files.remove(path) != null) "250 Delete operation successful." else "550 Delete operation failed.")
                    "QUIT" -> return say("221 Goodbye.")
                    else -> say("500 Unknown command.")
                }
            }
        }

        private fun store(
            data: Socket,
            path: String,
        ): String {
            val upload = ++uploads
            val buffer = ByteArray(64 * 1024)
            val limit = takes(upload)
            files[path] = ByteArray(0)
            while (true) {
                val count =
                    try {
                        data.getInputStream().read(buffer)
                    } catch (_: IOException) {
                        return "426 Failure reading network stream."
                    }
                if (count < 0) return afterUpload(upload, files.getValue(path).size)
                files[path] = files.getValue(path) + buffer.copyOf(count)
                duringUpload()
                if (files.getValue(path).size > limit) return "426 Failure reading network stream."
            }
        }

        override fun close() = socket.close()
    }

    private companion object {
        const val CODE = "12345678"
        var addresses = 10

        /** A fresh key for the printers: the JDK can only make one with its command line tool. */
        val tls: SSLContext by lazy {
            val file = File.createTempFile("printer", ".p12").apply { delete() }
            val command = "-genkeypair -alias printer -keyalg RSA -dname CN=printer -storetype PKCS12 -storepass secret -keystore"
            ProcessBuilder(listOf(System.getProperty("java.home") + "/bin/keytool") + command.split(' ') + file.path).inheritIO().start().waitFor()
            val keys = file.inputStream().use { input -> KeyStore.getInstance("PKCS12").apply { load(input, "secret".toCharArray()) } }
            file.delete()
            SSLContext.getInstance("TLS").apply {
                init(KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(keys, "secret".toCharArray()) }.keyManagers, null, null)
            }
        }
    }
}
