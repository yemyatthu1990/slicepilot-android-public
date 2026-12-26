package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.cloud.LoadedTray
import world.yemyat.slicepilot.cloud.PrintSlot
import world.yemyat.slicepilot.model.GcodeStats
import world.yemyat.slicepilot.repo.FileSpool

class FileSpoolsTest {
    private val red = LoadedTray(trayId = 0, name = "PLA", type = "PLA", colorHex = "#E53935")
    private val white = LoadedTray(trayId = 1, name = "PLA", type = "PLA", colorHex = "#F5F5F5")
    private val blue = LoadedTray(trayId = 2, name = "PLA", type = "PLA", colorHex = "#1E88E5")
    private val black = LoadedTray(trayId = 3, name = "PLA", type = "PLA", colorHex = "#212121")
    private val trays = listOf(red, white, blue, black)

    /** Sliced for red in S1 and blue in S3. */
    private val kept = listOf(FileSpool(0, 0, 0, "PLA", "#E53935"), FileSpool(1, 0, 2, "PLA", "#1E88E5"))
    private val twoColours = stats("PLA;PLA", "#E53935;#1E88E5", setOf(0, 1))

    private fun stats(
        types: String?,
        colours: String?,
        used: Set<Int>? = null,
        supportsUseTool1: Boolean? = null,
    ) = GcodeStats(
        estimatedSeconds = null,
        filamentMm = null,
        filamentGrams = null,
        layerCount = null,
        filamentType = types,
        filamentColor = colours,
        nozzleDiameter = null,
        supportsUseTool1 = supportsUseTool1,
        usedTools = used,
    )

    /** The `slot_map` a file would be printed with. */
    private fun slots(
        spools: List<FileSpool>,
        stats: GcodeStats?,
        trays: List<LoadedTray>,
    ) = MultiColourMapping.toPrintSlots(FileSpools.assign(FileSpools.ofFile(spools, stats, trays), stats, trays))

    @Test
    fun `a file prints from the spools it was sliced for`() {
        assertEquals(kept, FileSpools.ofFile(kept, twoColours, trays))
        assertFalse(FileSpools.changed(kept, twoColours, trays))
        assertEquals(listOf(PrintSlot(0, 0, 0), PrintSlot(1, 0, 2)), slots(kept, twoColours, trays))
    }

    @Test
    fun `spools picked against the colours are kept as well`() {
        // Red on purpose from the white spool: that is what the file was sliced for.
        val picked = listOf(FileSpool(0, 0, 1, "PLA", "#F5F5F5"), kept[1])
        assertFalse(FileSpools.changed(picked, twoColours, trays))
        assertEquals(listOf(PrintSlot(0, 0, 1), PrintSlot(1, 0, 2)), slots(picked, twoColours, trays))
    }

    @Test
    fun `another colour, another material or an empty place is a change`() {
        val recoloured = listOf(red, white, blue.copy(colorHex = "#43A047"), black)
        val petg = listOf(red, white, blue.copy(type = "PETG"), black)
        val empty = listOf(red, white, black)
        assertTrue(FileSpools.changed(kept, twoColours, recoloured))
        assertTrue(FileSpools.changed(kept, twoColours, petg))
        assertTrue(FileSpools.changed(kept, twoColours, empty))
    }

    @Test
    fun `the same tray of another Canvas is another place`() {
        assertTrue(FileSpools.changed(kept, twoColours, trays.map { it.copy(canvasId = 1) }))
    }

    @Test
    fun `how a printer writes a colour is no change`() {
        val rewritten = listOf(red.copy(colorHex = "e53935"), white, blue.copy(colorHex = "FF1E88E5", type = "pla"), black)
        assertFalse(FileSpools.changed(kept, twoColours, rewritten))
    }

    @Test
    fun `what one side doesn't know is no change`() {
        val unknown = listOf(red.copy(type = "", colorHex = null), white, blue.copy(colorHex = null), black)
        assertFalse(FileSpools.changed(kept, twoColours, unknown))
        val slicedBlind = listOf(FileSpool(0, 0, 3))
        assertFalse(FileSpools.changed(slicedBlind, stats("PLA", "#FFFFFF", setOf(0)), trays))
    }

    @Test
    fun `a filament the file doesn't print with is never asked about`() {
        val onlyRed = stats("PLA;PLA", "#E53935;#1E88E5", setOf(0))
        val noBlue = listOf(red, white, black)
        assertFalse(FileSpools.changed(kept, onlyRed, noBlue))
        assertEquals(PrintSlot(0, 0, 0), slots(kept, onlyRed, noBlue).first())
        assertEquals(listOf(true, false), FileSpools.assign(kept, onlyRed, noBlue).map { it.used })
    }

    @Test
    fun `a printer that doesn't report its spools gets the ones the file was sliced for`() {
        assertFalse(FileSpools.changed(kept, twoColours, emptyList()))
        assertEquals(listOf(PrintSlot(0, 0, 0), PrintSlot(1, 0, 2)), slots(kept, twoColours, emptyList()))
    }

    @Test
    fun `a single spool holder is not asked about for one filament`() {
        val oneColour = stats("PLA", "#E53935", setOf(0))
        val holder = listOf(LoadedTray(trayId = 0, name = "PETG", type = "PETG", colorHex = "#FFFFFF"))
        assertFalse(FileSpools.changed(listOf(kept[0]), oneColour, holder))
        // Two filaments can't come from one holder, so that is worth a question.
        assertTrue(FileSpools.changed(kept, twoColours, holder))
    }

    @Test
    fun `moved spools are followed and the others stay where they are`() {
        // Blue went to S4 and black to S3; red never moved.
        val moved = listOf(red, white, black.copy(trayId = 2), blue.copy(trayId = 3))
        assertTrue(FileSpools.changed(kept, twoColours, moved))
        val rows = FileSpools.assign(kept, twoColours, moved)
        assertEquals(listOf(FilamentSlot(0, 0), FilamentSlot(0, 3)), rows.map { it.slot })
        assertEquals("#1E88E5", rows[1].spoolColorHex)
    }

    @Test
    fun `a replacement never takes the spool another filament still prints from`() {
        // The blue is gone, and the nearest colour to it is the one in S1 that the first filament uses.
        val sliced = listOf(FileSpool(0, 0, 0, "PLA", "#1E88D0"), kept[1])
        val left = listOf(red.copy(colorHex = "#1E88D0"), white)
        val rows = FileSpools.assign(sliced, stats("PLA;PLA", "#1E88D0;#1E88E5", setOf(0, 1)), left)
        assertEquals(listOf(FilamentSlot(0, 0), FilamentSlot(0, 1)), rows.map { it.slot })
    }

    @Test
    fun `the material counts more than the colour`() {
        val file = stats("PETG", "#FF0000", setOf(0))
        val spool = listOf(FileSpool(0, 0, 0, "PETG", "#FF0000"))
        val now = listOf(red, white.copy(type = "PETG"))
        assertTrue(FileSpools.changed(spool, file, now))
        assertEquals(FilamentSlot(0, 1), FileSpools.assign(spool, file, now).single().slot)
    }

    @Test
    fun `an older file is matched by its own materials and colours`() {
        assertEquals(listOf(PrintSlot(0, 0, 0), PrintSlot(1, 0, 2)), slots(emptyList(), twoColours, trays))
        assertFalse(FileSpools.changed(FileSpools.ofFile(emptyList(), twoColours, trays), twoColours, trays))
        // Green is not loaded: the closest spool is offered, but not taken without asking.
        val green = stats("PLA;PLA", "#E53935;#00FF00", setOf(0, 1))
        assertTrue(FileSpools.changed(FileSpools.ofFile(emptyList(), green, trays), green, trays))
    }

    @Test
    fun `an older file with one filament is left to the settings`() {
        assertEquals(emptyList<FileSpool>(), FileSpools.ofFile(emptyList(), stats("PLA", "#E53935", setOf(0)), trays))
        assertEquals(emptyList<FileSpool>(), FileSpools.ofFile(emptyList(), null, trays))
        assertFalse(FileSpools.changed(emptyList(), stats("PLA", "#00FF00", setOf(0)), trays))
    }

    @Test
    fun `the slots in the g-code of an older file are not guessed`() {
        assertEquals(emptyList<FileSpool>(), FileSpools.ofFile(emptyList(), twoColours, trays, slotsInGcode = true))
        assertEquals(kept, FileSpools.ofFile(kept, twoColours, trays, slotsInGcode = true))
    }

    @Test
    fun `an older file with a support spool is left to the settings when no spools are reported`() {
        val support = stats("PLA;PVA", "#E53935;#FFFFFF", setOf(0, 1), supportsUseTool1 = true)
        assertEquals(emptyList<FileSpool>(), FileSpools.ofFile(emptyList(), support, emptyList()))
        assertEquals(2, FileSpools.ofFile(emptyList(), support, trays).size)
    }

    @Test
    fun `a list that doesn't fit the file is not used`() {
        val three = stats("PLA;PLA;PLA", "#E53935;#1E88E5;#212121", setOf(0, 1, 2))
        assertEquals(listOf(0, 2, 3), FileSpools.ofFile(kept, three, trays).map { it.trayId })
        assertEquals(listOf(0, 2), FileSpools.ofFile(listOf(kept[1]), twoColours, trays).map { it.trayId })
    }

    @Test
    fun `moving a filament takes over what the new spool is`() {
        val row = FileSpools.assign(kept, twoColours, trays)[1]
        val moved = FileSpools.move(row, FilamentSlot(0, 3), trays)
        assertEquals(FileSpool(1, 0, 3, "PLA", "#212121"), FileSpools.of(listOf(moved)).single())
        assertEquals("#1E88E5", moved.modelColorHex)
        // Kept like that, the file is not asked about again.
        assertFalse(FileSpools.changed(listOf(kept[0]) + FileSpools.of(listOf(moved)), twoColours, trays))
    }

    @Test
    fun `the spools of a one-colour slice are kept with what the printer reports`() {
        val spools = FileSpools.of(listOf(PrintSlot(0, 0, 2), PrintSlot(1, 0, 5)), trays)
        assertEquals(listOf(FileSpool(0, 0, 2, "PLA", "#1E88E5"), FileSpool(1, 0, 5)), spools)
    }
}
