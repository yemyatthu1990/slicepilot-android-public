package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket

class LanReachabilityTest {
    /** Plays the answers one after the other without waiting in between, and returns what was reported after each. */
    private fun play(vararg answers: Boolean?): List<Boolean?> =
        runBlocking {
            val recheck = Channel<Unit>(Channel.UNLIMITED)
            repeat(answers.size) { recheck.trySend(Unit) }
            val reported = arrayOfNulls<Boolean>(answers.size)
            val done = Channel<Unit>(1)
            var asked = -1
            val job =
                launch {
                    LanReachability.watch(
                        recheck = recheck,
                        probe = {
                            asked++
                            if (asked == answers.size) done.trySend(Unit)
                            answers.getOrNull(asked)
                        },
                    ) { reported[asked] = it }
                }
            withTimeout(5_000) { done.receive() }
            job.cancel()
            reported.toList()
        }

    @Test
    fun oneMissedAnswerIsNotReported() = assertEquals(listOf(true, null, true), play(true, false, true))

    @Test
    fun twoMissedAnswersInARowAreReported() = assertEquals(listOf(true, null, false, false), play(true, false, false, false))

    @Test
    fun aPrinterThatWasNeverThereIsReportedToo() = assertEquals(listOf(null, false), play(false, false))

    @Test
    fun theFirstAnswerBringsItBack() = assertEquals(listOf(null, false, true), play(false, false, true))

    @Test
    fun noCheckChangesNothing() = assertEquals(listOf(null, null, false, null), play(false, null, false, null))

    /** The seconds at which the printer was looked for elsewhere, on a clock that does not wait for real. */
    @OptIn(ExperimentalCoroutinesApi::class)
    private fun searches(
        seconds: Int,
        answer: Boolean?,
        isPrinter: Boolean = true,
        recheckAt: Int? = null,
        found: Boolean = false,
    ): List<Int> {
        val searched = mutableListOf<Int>()
        runTest {
            val recheck = Channel<Unit>(Channel.CONFLATED)
            val job =
                launch {
                    LanReachability.watch(
                        recheck = recheck,
                        probe = { answer },
                        isPrinter = { isPrinter },
                        search = { searched += (currentTime / 1000).toInt(); found },
                        now = { currentTime },
                    ) {}
                }
            recheckAt?.let {
                delay(it * 1000L)
                recheck.send(Unit)
            }
            delay((seconds - (recheckAt ?: 0)) * 1000L)
            job.cancel()
        }
        return searched
    }

    @Test
    fun aPrinterThatIsGoneIsLookedForAtOnceAndThenOnceAMinute() = assertEquals(listOf(2, 62, 122), searches(125, answer = false))

    @Test
    fun askingForACheckLooksForItAgain() = assertEquals(listOf(2, 20, 80), searches(85, answer = false, recheckAt = 20))

    @Test
    fun somethingElseAtItsAddressIsNoAnswer() = assertEquals(listOf(15, 75), searches(85, answer = true, isPrinter = false))

    @Test
    fun aPrinterThatAnswersIsNotLookedFor() = assertEquals(emptyList<Int>(), searches(125, answer = true, recheckAt = 20))

    @Test
    fun nothingIsLookedForDuringAnUpload() = assertEquals(emptyList<Int>(), searches(125, answer = null, recheckAt = 20))

    @Test
    fun theWatchIsOverOnceItWasFoundElsewhere() = assertEquals(listOf(2), searches(125, answer = false, found = true))

    @Test
    fun aListeningPortAnswersAndAClosedOneDoesNot() =
        runBlocking {
            val server = ServerSocket(0, 5, InetAddress.getByName("127.0.0.1"))
            val port = server.localPort
            assertTrue(LanReachability.canConnect("127.0.0.1", port))
            assertTrue("a port typed with the address wins", LanReachability.canConnect("127.0.0.1:$port", 1))
            server.close()
            assertFalse(LanReachability.canConnect("127.0.0.1", port))
        }

    @Test
    fun asksOnThePortTheAppUses() {
        fun port(protocol: PrinterProtocol, port: Int = protocol.defaultPort) =
            LanReachability.portOf(LanPrintManager.DiscoveredPrinter("192.168.1.5", "s", "m", "n", protocol = protocol, port = port))
        assertEquals(80, port(PrinterProtocol.CC2_MQTT))
        assertEquals(3030, port(PrinterProtocol.CC1_SDCP))
        assertEquals(7125, port(PrinterProtocol.MOONRAKER, 7125))
        assertEquals(8883, port(PrinterProtocol.BAMBU_LAN))
        assertEquals(18910, port(PrinterProtocol.ANYCUBIC_LAN, 0))
    }
}
