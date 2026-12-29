package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import world.yemyat.slicepilot.cloud.FilamentInfo
import world.yemyat.slicepilot.cloud.LoadedTray

class ManualSpoolsTest {
    private fun report(vararg spools: Pair<Int, String?>): FilamentInfo {
        val trays = spools.map { (slot, colour) -> LoadedTray(slot, "PLA", "PLA", colour) }
        return FilamentInfo(present = trays.isNotEmpty(), name = trays.firstOrNull()?.name.orEmpty(), colorHex = trays.firstOrNull()?.colorHex, trays = trays)
    }

    private val nothing = FilamentInfo(present = false)

    private fun FilamentInfo.colours() = trays.map { it.trayId to it.colorHex }

    @Test
    fun fourSpoolsEnteredOneAfterTheOtherAllStay() {
        val colours = listOf("#FFFFFF", "#E53935", "#1E88E5", "#212121")
        val spools =
            colours.foldIndexed(emptyList<ManualSpool>()) { slot, list, colour -> ManualSpools.put(list, nothing, slot, "PLA", colour) }
        assertEquals(colours.mapIndexed { i, c -> i to c }, ManualSpools.merge(nothing, spools).colours())
        assertEquals(spools, ManualSpools.fromJson(ManualSpools.toJson(spools)))
        // Entering a slot again replaces it.
        val again = ManualSpools.merge(nothing, ManualSpools.put(spools, nothing, 1, "PETG", "#43A047"))
        assertEquals(4, again.trays.size)
        assertEquals("PETG" to "#43A047", again.trays[1].type to again.trays[1].colorHex)
    }

    @Test
    fun anEntryOutlivesTheSameReportButNotAnotherSpool() {
        val said = report(0 to "#FFFFFF", 1 to null)
        val spools = ManualSpools.put(emptyList(), said, 1, "PLA", "#E53935")
        assertEquals(listOf(0 to "#FFFFFF", 1 to "#E53935"), ManualSpools.merge(said, spools).colours())
        // Another slot changed: the entry stays. Its own slot changed: the printer is right.
        assertEquals("#E53935", ManualSpools.merge(report(0 to "#212121", 1 to null), spools).trays[1].colorHex)
        val swapped = report(0 to "#FFFFFF", 1 to "#1E88E5")
        assertEquals(swapped, ManualSpools.merge(swapped, spools))
        // The spool was taken out.
        assertEquals(listOf(0 to "#FFFFFF"), ManualSpools.merge(report(0 to "#FFFFFF"), spools).colours())
        // No report yet, right after the start.
        assertEquals(listOf(1 to "#E53935"), ManualSpools.merge(nothing, spools).colours())
    }

    @Test
    fun aSlotThePrinterKnowsNothingAboutCanBeEntered() {
        val said = report(0 to "#FFFFFF")
        val spools = ManualSpools.put(emptyList(), said, 2, "PLA", "#1E88E5")
        assertEquals(listOf(0 to "#FFFFFF", 2 to "#1E88E5"), ManualSpools.merge(said, spools).colours())
    }

    @Test
    fun theActiveSpoolKeepsItsPlace() {
        val said = report(0 to "#FFFFFF", 1 to "#212121").copy(name = "PLA", colorHex = "#212121")
        assertEquals("#212121", ManualSpools.merge(said, ManualSpools.put(emptyList(), said, 0, "PETG", "#E53935")).colorHex)
        assertEquals("#43A047", ManualSpools.merge(said, ManualSpools.put(emptyList(), said, 1, "PLA", "#43A047")).colorHex)
    }

    @Test
    fun slotsToEnterASpoolFor() {
        val one = report(0 to "#FFFFFF").trays
        assertEquals(listOf(0, 1, 2, 3), ManualSpools.slots(emptyList(), emptyList(), reportsKnownOnly = false))
        // One spool saved by hand must not hide the other slots.
        assertEquals(listOf(0, 1, 2, 3), ManualSpools.slots(emptyList(), one, reportsKnownOnly = false))
        assertEquals(listOf(0, 1, 2, 3), ManualSpools.slots(one, one, reportsKnownOnly = true))
        assertEquals(listOf(0), ManualSpools.slots(one, one, reportsKnownOnly = false))
    }

    @Test
    fun aSpoolKeptByOlderVersionsMovesOver() {
        assertEquals(ManualSpool(1, "PLA", "#FFFFFF", null), ManualSpools.fromOldCache(report(1 to "#FFFFFF")))
        assertNull(ManualSpools.fromOldCache(report(0 to "#FFFFFF", 1 to "#212121")))
        assertNull(ManualSpools.fromOldCache(FilamentInfo(true, "Rapid PETG", null, trays = listOf(LoadedTray(0, "Rapid PETG", "PETG", null)))))
        assertNull(ManualSpools.fromOldCache(nothing))
    }
}
