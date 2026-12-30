package world.yemyat.slicepilot

import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update

/**
 * What [PrintForegroundService] is running for: a print on its way to the printer, a started print that is
 * being watched, or both when the printer is still busy with the previous one.
 */
internal class PrintServiceJobs {
    /** A print on its way to [printer], and the step it is at. */
    data class Sending(
        val id: Long,
        val printer: String,
        val text: String,
        val percent: Int? = null,
    )

    private val ids = AtomicLong(0L)
    private val _sending = MutableStateFlow<Sending?>(null)
    val sending: StateFlow<Sending?> = _sending.asStateFlow()

    private val _sessions = MutableStateFlow(0L)
    val sessions: StateFlow<Long> = _sessions.asStateFlow()

    /** Non-zero while a print is watched; zeroed at once when that ends, so late updates are known to be old. */
    val session: Long get() = _sessions.value

    val none: Boolean get() = session == 0L && sending.value == null

    /** The print has started, so it is not being sent any more. */
    fun startWatching(): Long {
        val id = ids.incrementAndGet()
        _sessions.value = id
        _sending.value = null
        return id
    }

    fun ensureWatching() {
        if (session == 0L) _sessions.value = ids.incrementAndGet()
    }

    fun stopWatching() {
        _sessions.value = 0L
    }

    fun startSending(
        printer: String,
        text: String,
    ): Long = ids.incrementAndGet().also { _sending.value = Sending(it, printer, text) }

    fun updateSending(
        id: Long,
        text: String,
        percent: Int?,
    ) = _sending.update { if (it?.id == id) it.copy(text = text, percent = percent) else it }

    /** False when it had ended before: it has started, or another print is being sent by now. */
    fun stopSending(id: Long): Boolean = _sending.getAndUpdate { if (it?.id == id) null else it }?.id == id
}
