package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class CameraPageTurnTest {
    @Test
    fun `only an upright phone gets a turned page`() {
        val side = PageTurn.Clockwise
        assertEquals(side, pageTurn(upright = true, smallestWidthDp = 411, splitScreen = false, side = side))
        assertEquals(PageTurn.None, pageTurn(upright = false, smallestWidthDp = 411, splitScreen = false, side = side))
        assertEquals(PageTurn.None, pageTurn(upright = true, smallestWidthDp = 600, splitScreen = false, side = side))
        assertEquals(PageTurn.None, pageTurn(upright = true, smallestWidthDp = 411, splitScreen = true, side = side))
    }

    @Test
    fun `the page follows the side the phone lies on`() {
        // 270 degrees clockwise is a quarter turn to the left: the right edge of the phone is up.
        assertEquals(PageTurn.Clockwise, sideFor(270, PageTurn.CounterClockwise))
        assertEquals(PageTurn.CounterClockwise, sideFor(90, PageTurn.Clockwise))
        for (angle in listOf(0, 20, 180, 340, -1)) {
            assertEquals(PageTurn.CounterClockwise, sideFor(angle, PageTurn.CounterClockwise))
        }
    }

    @Test
    fun `a cutout at the top of the phone is at the side of the turned page`() {
        assertEquals(listOf(0, 90, 0, 10), PageTurn.None.margins(0, 90, 0, 10))
        assertEquals(listOf(90, 0, 10, 0), PageTurn.Clockwise.margins(0, 90, 0, 10))
        assertEquals(listOf(10, 0, 90, 0), PageTurn.CounterClockwise.margins(0, 90, 0, 10))
    }
}
