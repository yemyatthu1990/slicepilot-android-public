package world.yemyat.slicepilot.ui

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import world.yemyat.slicepilot.model.MeshData

/**
 * One filament list for several files. What has to hold: no part changes its colour because
 * another file joined the plate, and no file asks for a spool that nothing on the plate needs.
 */
class PlateFilamentsTest {
    private companion object {
        const val RED = "#E53935"
        const val BLUE = "#1E88E5"
        const val GREEN = "#43A047"
        const val WHITE = "#FFFFFF"
    }

    /** A file that lists [colours]; its triangles use the 1-based numbers in [triangles]. */
    private fun file(
        name: String,
        vararg colours: String,
        triangles: IntArray? = null,
        type: String = "PLA",
    ): PlateFile {
        val used = triangles?.toSet()
        val filaments = colours.mapIndexed { i, colour -> ModelFilament(i, type, colour, used = used == null || (i + 1) in used) }
        val count = triangles?.size ?: 2
        val mesh = MeshData(FloatArray(9), FloatArray(9), IntArray(count * 3), 0f, 0f, 0f, 1f, 1f, 1f, triExtruders = triangles)
        return PlateFile("/models/$name.3mf", mesh, ModelFilamentInfo(filaments).takeIf { colours.isNotEmpty() })
    }

    private fun colours(plate: PlateFilaments) = plate.info?.filaments?.map { it.colorHex }

    private fun used(plate: PlateFilaments) = plate.info?.filaments?.filter { it.used }?.map { it.index }

    private fun places(plate: PlateFilaments) = plate.places.map { it.toList() }

    @Test
    fun aFileOnItsOwnKeepsItsList() {
        val painted = file("painted", RED, BLUE, triangles = intArrayOf(1, 2))
        val plate = PlateFilaments(listOf(painted))
        assertSame(painted.filaments, plate.info)
        assertEquals(listOf(listOf(0, 1)), places(plate))
        // The mesh itself is untouched, so there is nothing to renumber.
        assertNull(plate.sources(listOf(painted)).single().triExtruders)
    }

    @Test
    fun filesWithoutColoursAskForNothing() {
        val files = listOf(file("clip"), file("hook"))
        val plate = PlateFilaments(files)
        assertNull(plate.info)
        assertEquals(listOf(null, null), plate.sources(files).map { it.triExtruders })
        assertEquals(listOf(listOf(0), listOf(0)), places(plate))
    }

    @Test
    fun theSecondColourFileSharesWhatItCanAndAddsTheRest() {
        val files =
            listOf(
                file("sign", RED, BLUE, triangles = intArrayOf(1, 2)),
                file("badge", BLUE, GREEN, triangles = intArrayOf(1, 2, 1)),
            )
        val plate = PlateFilaments(files)
        assertEquals(listOf(RED, BLUE, GREEN), colours(plate))
        assertEquals(listOf(0, 1, 2), plate.info!!.filaments.map { it.index })
        assertEquals(listOf(0, 1, 2), used(plate))
        assertEquals(listOf(listOf(0, 1), listOf(1, 2)), places(plate))
        val sources = plate.sources(files)
        assertArrayEquals(intArrayOf(1, 2), sources[0].triExtruders)
        assertArrayEquals(intArrayOf(2, 3, 2), sources[1].triExtruders)
        assertEquals(listOf("sign", "badge"), sources.map { it.name })
    }

    @Test
    fun anotherMaterialIsAnotherFilament() {
        val plate = PlateFilaments(listOf(file("sign", RED, BLUE), file("badge", RED, BLUE, type = "PETG")))
        assertEquals(listOf(RED, BLUE, RED, BLUE), colours(plate))
        assertEquals(listOf(listOf(0, 1), listOf(2, 3)), places(plate))
    }

    @Test
    fun filamentsAFileOnlyListsAreNotAdded() {
        // Bambu projects list four spools whatever they print with.
        val plate =
            PlateFilaments(
                listOf(
                    file("sign", RED, BLUE, triangles = intArrayOf(1, 2)),
                    file("badge", WHITE, WHITE, GREEN, RED, triangles = intArrayOf(3, 4)),
                ),
            )
        assertEquals(listOf(RED, BLUE, GREEN), colours(plate))
        assertEquals("unused ones mean the first in use", listOf(listOf(0, 1), listOf(2, 2, 2, 0)), places(plate))
    }

    @Test
    fun twoFilamentsOfOneFileStayTwo() {
        val plate = PlateFilaments(listOf(file("sign", RED, BLUE), file("badge", RED, RED)))
        assertEquals(listOf(RED, BLUE, RED), colours(plate))
        assertEquals(listOf(listOf(0, 1), listOf(0, 2)), places(plate))
    }

    @Test
    fun aPlainFilePrintsInTheFirstFilamentInUse() {
        val files = listOf(file("sign", WHITE, RED, BLUE, triangles = intArrayOf(2, 3)), file("clip"))
        val plate = PlateFilaments(files)
        assertEquals(listOf(WHITE, RED, BLUE), colours(plate))
        assertEquals("the clip needs no spool of its own", listOf(1, 2), used(plate))
        assertArrayEquals(intArrayOf(2, 2), plate.sources(files)[1].triExtruders)
    }

    @Test
    fun aFileOfOneColourTakesItsMatchOnThePlate() {
        val files = listOf(file("sign", RED, BLUE), file("clip", BLUE), file("hook", GREEN))
        val plate = PlateFilaments(files)
        assertEquals(listOf(RED, BLUE), colours(plate))
        assertEquals(listOf(listOf(0, 1), listOf(1), listOf(0)), places(plate))
    }

    @Test
    fun thePlainFileMayBeTheFirstOne() {
        val files = listOf(file("clip"), file("sign", RED, BLUE, triangles = intArrayOf(2, 1)))
        val plate = PlateFilaments(files)
        assertEquals(listOf(RED, BLUE), colours(plate))
        assertEquals(listOf(listOf(0), listOf(0, 1)), places(plate))
        assertArrayEquals(intArrayOf(1, 1), plate.sources(files)[0].triExtruders)
        assertArrayEquals(intArrayOf(2, 1), plate.sources(files)[1].triExtruders)
    }

    @Test
    fun aNumberTheFileDoesNotListIsItsFirstFilament() {
        val badge = file("badge", GREEN, BLUE, triangles = intArrayOf(1, 2, 0, 9))
        val files = listOf(file("sign", RED, BLUE), badge)
        assertArrayEquals(intArrayOf(3, 2, 3, 3), PlateFilaments(files).sources(files)[1].triExtruders)
    }

    @Test
    fun aFullListTakesTheClosestColour() {
        val greys = Array(32) { i -> "#%02X%02X%02X".format(i * 8, i * 8, i * 8) }
        val plate = PlateFilaments(listOf(file("greys", *greys), file("sign", "#010101", "#F9F9F9")))
        assertEquals(32, plate.info!!.filaments.size)
        assertEquals(listOf(0, 31), places(plate)[1])
    }

    @Test
    fun chosenSpoolsFollowTheirFilamentWhenAFileLeaves() {
        val sign = file("sign", RED, BLUE)
        val badge = file("badge", BLUE, GREEN)
        val both = PlateFilaments(listOf(sign, badge))
        assertEquals(mapOf(1 to 0, 2 to 1), both.movedTo(PlateFilaments(listOf(badge))) { if (it == 0) null else 0 })
        assertEquals(mapOf(0 to 0, 1 to 1), PlateFilaments(listOf(sign)).movedTo(both) { it })
        // Nothing to carry over to a plate that prints in one colour.
        assertEquals(emptyMap<Int, Int>(), both.movedTo(PlateFilaments(listOf(file("clip")))) { null })
    }
}
