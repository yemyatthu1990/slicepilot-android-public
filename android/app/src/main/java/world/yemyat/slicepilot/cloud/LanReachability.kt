package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Whether the phone can reach the selected Wi-Fi printer right now.
 *
 * It tries the printer itself instead of asking whether the phone is on Wi-Fi: over a VPN the
 * printer answers from anywhere, and on somebody else's Wi-Fi it does not. The print monitors
 * cannot tell either, some of them keep their last values when the connection is gone.
 */
internal object LanReachability {
    const val CHECK_MS = 15_000L
    const val RECHECK_MS = 2_000L
    const val CHECK_WHILE_AWAY_MS = 5_000L
    const val CONNECT_TIMEOUT_MS = 4_000

    /** How often to look for the printer at another address. */
    const val SEARCH_MS = 60_000L

    /** So long the connection to the printer may take before it counts that nothing came from it. */
    const val SETTLE_MS = 10_000L

    /** One missed answer is a hiccup, two in a row are not. */
    const val MISSES = 2

    /** The port the app needs on this printer. The CC2 is asked on its upload port, not on its MQTT broker with few places. */
    fun portOf(printer: LanPrintManager.DiscoveredPrinter): Int =
        when {
            printer.protocol == PrinterProtocol.CC2_MQTT -> 80
            printer.protocol == PrinterProtocol.CC1_SDCP && printer.port == 80 -> LanPrintMonitorCC1.CC1_WS_PORT
            printer.port in 1..65535 -> printer.port
            else -> printer.protocol.defaultPort
        }

    /** Opens a connection and closes it again, nothing is sent. */
    suspend fun canConnect(
        ip: String,
        port: Int,
        timeoutMs: Int = CONNECT_TIMEOUT_MS,
    ): Boolean =
        withContext(Dispatchers.IO) {
            try {
                val (host, ownPort) = LanPrintMonitorMoonraker.parseHostAndPort(ip)
                Socket().use { it.connect(InetSocketAddress(host, ownPort ?: port), timeoutMs) }
                true
            } catch (_: Exception) {
                false
            }
        }

    /**
     * Checks until it is cancelled and reports every certain answer, also when it is the same as before.
     * [recheck] asks for a check right away. [probe] answers null when this is no time to check.
     *
     * When nothing answers, or something that is not the printer ([isPrinter]) has its old address by now, [search]
     * looks for it elsewhere: at once when asked for a check, otherwise once a minute. It returns true when the
     * printer has moved, and this watch is over.
     */
    suspend fun watch(
        recheck: ReceiveChannel<Unit>,
        probe: suspend () -> Boolean?,
        isPrinter: () -> Boolean = { true },
        search: suspend () -> Boolean = { false },
        now: () -> Long = { System.nanoTime() / 1_000_000 },
        onResult: (Boolean) -> Unit,
    ) {
        val started = now()
        var nextSearch = started
        var misses = 0
        var asked = false
        while (true) {
            val answered = probe()
            if (answered != null) {
                misses = if (answered) 0 else misses + 1
                val time = now()
                val gone = if (answered) time - started > SETTLE_MS && !isPrinter() else misses >= MISSES
                if (gone && (asked || time >= nextSearch)) {
                    nextSearch = time + SEARCH_MS
                    if (search()) return
                }
                if (answered || misses >= MISSES) onResult(answered)
            }
            val wait =
                when {
                    misses == 0 -> CHECK_MS
                    misses < MISSES -> RECHECK_MS
                    else -> CHECK_WHILE_AWAY_MS
                }
            asked = withTimeoutOrNull(wait) { recheck.receive() } != null
        }
    }
}
