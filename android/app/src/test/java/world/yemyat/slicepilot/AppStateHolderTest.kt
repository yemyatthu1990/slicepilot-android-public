package world.yemyat.slicepilot

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.get
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class AppStateHolderTest {
    /** Stands for AppViewModel. */
    class AppState : ViewModel() {
        var isCleared = false
            private set

        override fun onCleared() {
            isCleared = true
        }
    }

    /** What an activity does with its holder: open it, use the app's state, and clear it when it goes for good. */
    private inner class Screen {
        private val own = ViewModelStore()
        val holder: AppStateHolder =
            ViewModelProvider(
                own,
                viewModelFactory { initializer { AppStateHolder(session, CoroutineScope(Dispatchers.Unconfined)) } },
            ).get()
        val state: AppState = ViewModelProvider(holder.store, viewModelFactory { initializer { AppState() } }).get()

        fun close() = own.clear()
    }

    private val session = MutableStateFlow(0L)

    @After
    fun nothingIsKeptForTheNextTest() {
        session.value = 0L
    }

    @Test
    fun aClosedAppStartsAnewWhenNothingPrints() {
        val first = Screen()
        first.close()
        assertTrue(first.state.isCleared)

        val second = Screen()
        assertFalse(second.holder.wasKept)
        assertNotSame(first.state, second.state)
        second.close()
    }

    @Test
    fun aPrintIsFollowedOnAfterTheAppWasClosedAndTheNextScreenTakesOver() {
        val first = Screen()
        session.value = 1L
        first.close()
        assertFalse("the notification is fed from it", first.state.isCleared)

        val second = Screen()
        assertTrue(second.holder.wasKept)
        assertSame(first.state, second.state)

        // The end of the print is nothing special for an app that is open again.
        session.value = 0L
        assertFalse(second.state.isCleared)
        second.close()
        assertTrue(second.state.isCleared)
    }

    @Test
    fun theStateGoesWithThePrintWhenTheAppStaysClosed() {
        val first = Screen()
        session.value = 1L
        first.close()
        session.value = 0L
        assertTrue(first.state.isCleared)

        val second = Screen()
        assertFalse(second.holder.wasKept)
        second.close()
    }

    @Test
    fun theAppCanBeClosedAndOpenedAgainAndAgain() {
        var screen = Screen()
        val state = screen.state
        session.value = 1L
        repeat(3) {
            screen.close()
            screen = Screen()
            assertSame(state, screen.state)
        }
        screen.close()
        session.value = 0L
        assertTrue(state.isCleared)
    }

    @Test
    fun aScreenThatGoesLateDoesNotLeaveASecondStateBehind() {
        val old = Screen()
        session.value = 1L
        val new = Screen()
        assertNotSame(old.state, new.state)
        old.close()
        assertTrue(old.state.isCleared)

        new.close()
        assertFalse(new.state.isCleared)
        assertSame(new.state, Screen().also { it.close() }.state)
    }
}
