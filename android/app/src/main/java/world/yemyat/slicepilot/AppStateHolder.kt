package world.yemyat.slicepilot

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * Holds the app's state for its activity, and keeps it when the app is closed while a print is followed. The
 * print notification is fed from that state: without it, the notification would stay at its last percentage,
 * also long after the print is done. The next activity takes the state back, else it goes when the print is over.
 *
 * [printSession] is not 0 while a print is followed.
 */
internal class AppStateHolder(
    private val printSession: StateFlow<Long>,
    private val scope: CoroutineScope,
) : ViewModel() {
    /** True when this is the state of an app that was closed during a print. */
    val wasKept = kept != null

    val store = kept ?: ViewModelStore()

    init {
        kept = null
        holders++
    }

    override fun onCleared() {
        holders--
        // With another activity open already, that one follows the print.
        if (holders > 0 || printSession.value == 0L) {
            store.clear()
            return
        }
        kept = store
        scope.launch {
            printSession.first { it == 0L }
            if (kept === store) {
                kept = null
                store.clear()
            }
        }
    }

    private companion object {
        var kept: ViewModelStore? = null
        var holders = 0
    }
}
