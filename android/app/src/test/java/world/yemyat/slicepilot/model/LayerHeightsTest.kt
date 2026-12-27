package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Test

class LayerHeightsTest {

    @Test
    fun offersWhatTheNozzleCanPrint() {
        assertEquals(listOf(0.08f, 0.10f, 0.12f), LayerHeights.forNozzle(0.15f))
        assertEquals(listOf(0.08f, 0.10f, 0.12f, 0.16f), LayerHeights.forNozzle(0.2f))
        assertEquals(0.20f, LayerHeights.forNozzle(0.25f).last())
        assertEquals(0.32f, LayerHeights.forNozzle(0.4f).last())
        assertEquals(LayerHeights.forNozzle(0.4f), LayerHeights.forNozzle(0.8f))
    }

    @Test
    fun alwaysOffersOne() {
        assertEquals(listOf(0.08f), LayerHeights.forNozzle(0.05f))
    }
}
