package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.cloud.LoadedTray
import world.yemyat.slicepilot.model.MeshData
import world.yemyat.slicepilot.model.MeshPart
import world.yemyat.slicepilot.model.PartCopies
import world.yemyat.slicepilot.model.PlateMesh

/** Colours picked for single parts: which filament of the print each one becomes, and that it stays with its part. */
class PartColoursTest {
    private companion object {
        const val RED = "#E53935"
        const val BLUE = "#1E88E5"
        const val GREEN = "#43A047"
        const val WHITE = "#FFFFFF"
    }

    private val trays = listOf(WHITE, RED, BLUE, GREEN).mapIndexed { i, colour -> LoadedTray(i, "PLA", "PLA", colour) }
    private val white = spool(0)
    private val red = spool(1)
    private val blue = spool(2)
    private val green = spool(3)

    /** The material on print setup: the white spool. */
    private val material = PartColours.Material(ModelFilament(0, "PLA", WHITE, "Elegoo PLA"), FilamentSlot(0, 0))

    private fun spool(tray: Int) = SpoolChoice(FilamentSlot(0, tray), "PLA", trays[tray].colorHex!!)

    /** A file with one part per entry of [triangles], which has the 1-based filament of each of the part's triangles. */
    private fun file(
        name: String,
        vararg triangles: IntArray,
        colours: List<String> = emptyList(),
    ): PlateFile {
        val all = triangles.flatMap { it.toList() }.toIntArray()
        var at = 0
        val parts =
            triangles.mapIndexed { i, own ->
                MeshPart("part ${i + 1}", 0, 3, at * 3, own.size * 3, 0f, 0f, 0f, 1f, 1f, 1f).also { at += own.size }
            }
        val mesh =
            MeshData(
                FloatArray(9),
                FloatArray(9),
                IntArray(all.size * 3),
                0f,
                0f,
                0f,
                1f,
                1f,
                1f,
                parts,
                all.takeIf { colours.isNotEmpty() },
            )
        val filaments = colours.mapIndexed { i, colour -> ModelFilament(i, "PLA", colour, used = (i + 1) in all) }
        return PlateFile("/models/$name.3mf", mesh, ModelFilamentInfo(filaments).takeIf { colours.isNotEmpty() })
    }

    private fun plain(name: String) = file(name, intArrayOf(1, 1))

    private fun opened(vararg files: PlateFile): PlateColours {
        val plate = PlateFilaments(files.toList())
        return PlateColours(PlateMesh.combine(plate.sources(files.toList())), plate.info)
    }

    private fun slots(plate: PlateColours) =
        MultiColourMapping
            .resolveAssignments(plate.info!!.filaments, trays, listOf("Elegoo PLA"), plate.slots)
            .map { it.slot }

    private fun PlateColours.pick(
        part: Int,
        spool: SpoolChoice,
        vararg files: PlateFile,
        text: Set<Int> = emptySet(),
    ) = PartColours.pick(this, part, spool, PlateFilaments(files.toList()).info, material, text, ::slots)

    private fun picked(plate: PlateColours) = plate.mesh.parts.map { it.filament }

    /** The spool every part prints from, as the printer sees it. */
    private fun spoolsPerPart(plate: PlateColours) = plate.mesh.filamentsPerPart()!!.map { own -> own.map { slots(plate)[it].trayId } }

    @Test
    fun copiesOfAPlainModelGetTheirOwnColours() {
        val clip = plain("clip")
        val mesh = PartCopies.add(PartCopies.add(clip.mesh, 0), 0)
        val one = PlateColours(mesh, null).pick(1, red, clip)!!
        assertTrue(one.info!!.isMultiColour)
        assertEquals(listOf(WHITE, RED), one.info!!.filaments.map { it.colorHex })
        assertEquals(listOf(listOf(0), listOf(1), listOf(0)), spoolsPerPart(one))
        val two = one.pick(2, blue, clip)!!
        assertEquals(listOf(listOf(0), listOf(1), listOf(2)), spoolsPerPart(two))
        // The same spool again is the same filament: nothing to swap between the two.
        val same = two.pick(2, red, clip)!!
        assertEquals(listOf(null, 1, 1), picked(same))
        assertEquals(2, same.info!!.filaments.size)
    }

    @Test
    fun aCopyLooksLikeThePieceItWasMadeFrom() {
        val clip = plain("clip")
        val plate = PlateColours(PartCopies.add(clip.mesh, 0), null).pick(1, red, clip)!!
        assertEquals(listOf(null, 1, 1, null), PartCopies.add(PartCopies.add(plate.mesh, 1), 0).parts.map { it.filament })
    }

    @Test
    fun undoingEveryPickBringsTheMaterialBack() {
        val clip = plain("clip")
        val start = PlateColours(PartCopies.add(clip.mesh, 0), null)
        val plate = start.pick(1, red, clip)!!
        val undone = plate.pick(1, white, clip)!!
        assertNull(undone.info)
        assertEquals(emptyMap<Int, FilamentSlot>(), undone.slots)
        assertEquals(listOf(null, null), picked(undone))
        assertNull(PartColours.reset(plate, 1, null, emptySet()).info)
        // The last piece on the plate is printed in the material again.
        assertNull(PartColours.settled(plate.copy(mesh = PartCopies.remove(plate.mesh, 1)), null, emptySet()).info)
    }

    @Test
    fun aPickTakesAnUnusedNumberFirst() {
        val template = file("template", intArrayOf(1), intArrayOf(1), colours = listOf(RED, GREEN, BLUE, WHITE))
        val plate = opened(template).pick(1, blue, template)!!
        assertEquals(4, plate.info!!.filaments.size)
        assertEquals(listOf(null, 1), picked(plate))
        assertEquals(listOf(0, 1), plate.info!!.usedFilaments.map { it.index })
        assertEquals(listOf(listOf(0), listOf(2)), spoolsPerPart(plate))
        assertSame(template.filaments, PartColours.reset(plate, 1, template.filaments, emptySet()).info)
    }

    @Test
    fun aNumberAPlainFileMakesUpIsItsFirstFilament() {
        // The file lists one filament and gives its second part the third.
        val odd = file("odd", intArrayOf(1), intArrayOf(3), intArrayOf(3), colours = listOf(RED))
        val plate = opened(odd).pick(2, blue, odd)!!
        assertEquals(listOf(listOf(0), listOf(0), listOf(2)), spoolsPerPart(plate))
        assertEquals(listOf(listOf(0)), PlateFilaments(listOf(odd)).places.map { it.toList() })
    }

    @Test
    fun aPaintedPartCanBeOneColourAndPaintedAgain() {
        val painted = file("painted", intArrayOf(1, 2), intArrayOf(2), colours = listOf(RED, BLUE))
        val start = opened(painted)
        val plate = start.pick(0, green, painted)!!
        // Red is kept for the way back, although nothing prints in it now.
        assertEquals(listOf(RED, BLUE, GREEN), plate.info!!.filaments.map { it.colorHex })
        assertEquals(listOf(1, 2), plate.info!!.usedFilaments.map { it.index })
        assertEquals(listOf(listOf(3), listOf(2)), spoolsPerPart(plate))
        // The blue spool is the file's own blue already.
        assertEquals(listOf(1, null), picked(start.pick(0, blue, painted)!!))
        val back = PartColours.reset(plate, 0, painted.filaments, emptySet())
        assertSame(painted.filaments, back.info)
        assertEquals(listOf(listOf(1, 2), listOf(2)), spoolsPerPart(back))
    }

    @Test
    fun textKeepsItsFilament() {
        val clip = plain("clip")
        val start = PlateColours(PartCopies.add(clip.mesh, 0), null).pick(1, red, clip)!!
        val plate = start.pick(1, blue, clip, text = setOf(1))!!
        assertEquals(listOf(WHITE, RED, BLUE), plate.info!!.filaments.map { it.colorHex })
        assertEquals(listOf(0, 1, 2), plate.info!!.usedFilaments.map { it.index })
    }

    private fun change(
        was: PlateColours,
        before: List<PlateFile>,
        after: List<PlateFile>,
        text: Set<Int> = emptySet(),
    ): Pair<PlateColours, Map<Int, Int>> {
        val now = PlateFilaments(after)
        val fileNow = { f: Int -> after.indexOf(before[f]).takeIf { it >= 0 } }
        val mesh = PlateMesh.rebuild(was.mesh.partsForRendering, now.sources(after), fileNow).mesh
        return PartColours.afterChange(was, mesh, PlateFilaments(before), now, material, text, fileNow)
    }

    @Test
    fun picksStayWhenAPlainModelJoinsAndLeaves() {
        val clip = plain("clip")
        val hook = plain("hook")
        val plate = PlateColours(PartCopies.add(clip.mesh, 0), null).pick(1, red, clip)!!
        val joined = change(plate, listOf(clip), listOf(clip, hook)).first
        assertEquals(listOf(null, null, 1), picked(joined))
        assertEquals(listOf(listOf(0), listOf(0), listOf(1)), spoolsPerPart(joined))
        val third = joined.pick(1, green, clip, hook)!!
        assertEquals(listOf(listOf(0), listOf(3), listOf(1)), spoolsPerPart(third))
        val left = change(third, listOf(clip, hook), listOf(clip)).first
        assertEquals(listOf(listOf(0), listOf(1)), spoolsPerPart(left))
        assertEquals(listOf(0, 1), left.info!!.usedFilaments.map { it.index })
        val hookOnly = change(third, listOf(clip, hook), listOf(hook)).first
        assertEquals(listOf(null), picked(hookOnly))
        assertNull(hookOnly.info)
    }

    @Test
    fun picksStayWhenAColouredModelJoinsAndLeaves() {
        val clip = plain("clip")
        val hook = plain("hook")
        val painted = file("painted", intArrayOf(1, 2), colours = listOf(BLUE, GREEN))
        val both = listOf(clip, hook)
        val plate = opened(clip, hook).pick(1, red, clip, hook)!!
        val (joined, moved) = change(plate, both, both + painted, text = setOf(1))
        assertEquals(listOf(BLUE, GREEN, RED), joined.info!!.filaments.map { it.colorHex })
        assertEquals(listOf(null, 2, null), picked(joined))
        assertEquals(2, moved[1])
        assertEquals(listOf(1), spoolsPerPart(joined)[1])
        assertEquals(listOf(2, 3), spoolsPerPart(joined)[2])

        val (left, back) = change(joined, both + painted, both, text = setOf(2))
        assertEquals(listOf(WHITE, RED), left.info!!.filaments.map { it.colorHex })
        assertEquals(listOf(listOf(0), listOf(1)), spoolsPerPart(left))
        assertEquals(1, back[2])
    }

    @Test
    fun aPickInTheColourOfAFileThatLeavesStays() {
        val painted = file("painted", intArrayOf(1, 2), colours = listOf(BLUE, GREEN))
        val clip = plain("clip")
        val hook = plain("hook")
        val files = listOf(painted, clip, hook)
        val plate = opened(painted, clip, hook).pick(2, green, painted, clip, hook)!!
        assertEquals(listOf(null, null, 1), picked(plate))
        val left = change(plate, files, listOf(clip, hook)).first
        assertEquals(listOf(listOf(0), listOf(3)), spoolsPerPart(left))
    }

    @Test
    fun aPlateWithoutPicksIsWhatItWasBefore() {
        val clip = plain("clip")
        val painted = file("painted", intArrayOf(1, 2), colours = listOf(BLUE, GREEN))
        val start = opened(clip)
        val joined = change(start, listOf(clip), listOf(clip, painted)).first
        assertEquals(PlateFilaments(listOf(clip, painted)).info, joined.info)
        assertFalse(joined.mesh.parts.any { it.filament != null })
    }

    @Test
    fun aFullListSharesOrRefuses() {
        val colours = List(PlateFilaments.MAX_FILAMENTS) { "#0000%02X".format(it) }
        val full = file("full", IntArray(colours.size) { it + 1 }, intArrayOf(1), colours = colours)
        val pinned = opened(full).copy(slots = colours.indices.associateWith { FilamentSlot(0, 0) })
        assertNull(pinned.pick(1, green, full))
        assertNotNull(pinned.pick(1, white, full))
    }
}
