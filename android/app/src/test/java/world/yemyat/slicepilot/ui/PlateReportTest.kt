package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The one message about models that went to the plate together. */
class PlateReportTest {
    @Test
    fun nothingToSayWhenAllOfThemMadeIt() {
        assertNull(PlateReport(asked = 1).message())
        assertNull(PlateReport(asked = 5).message())
    }

    @Test
    fun aSingleModelKeepsItsOwnWords() {
        assertEquals("Couldn't add a.stl. The plate is unchanged.", PlateReport(1, notAdded = listOf("a.stl")).message())
        assertEquals("A plate holds 512 parts at most. Nothing was added.", PlateReport(1, tooManyParts = listOf("a.stl")).message())
        assertEquals("a doesn't fit next to the rest, so it's skipped for now", PlateReport(1, noRoom = listOf("a")).message())
    }

    @Test
    fun severalAreToldTogether() {
        // The others did join, so the plate is not unchanged.
        assertEquals("Couldn't add: a.stl", PlateReport(3, notAdded = listOf("a.stl")).message())
        assertEquals(
            "Couldn't add: a.stl, b.3mf\nNo room on the plate, skipped for now: c, d",
            PlateReport(6, listOf("a.stl"), listOf("b.3mf"), listOf("c", "d")).message(),
        )
    }

    @Test
    fun aLongListIsCutShort() {
        assertEquals("a, b, c", PlateReport.shortList(listOf("a", "b", "c")))
        assertEquals("a, b, c +2", PlateReport.shortList(listOf("a", "b", "c", "d", "e")))
    }
}
