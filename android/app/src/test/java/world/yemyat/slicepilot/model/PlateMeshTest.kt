package world.yemyat.slicepilot.model

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Several files joined into one mesh. What has to hold: every part still draws its own triangles,
 * the parts are in the order the slicer loads them in, and copies stay behind all of them.
 */
class PlateMeshTest {
    /** [parts] triangles, each a part of its own, with coordinates counting up from [at]. */
    private fun mesh(
        parts: Int,
        at: Float = 0f,
        listed: Boolean = true,
    ): MeshData {
        val last = at + parts * 9 - 1
        return MeshData(
            positions = FloatArray(parts * 9) { at + it },
            normals = FloatArray(parts * 9) { 1f },
            indices = IntArray(parts * 3) { it },
            minX = at,
            minY = at,
            minZ = at,
            maxX = last,
            maxY = last,
            maxZ = last,
            parts =
                List(if (listed) parts else 0) { i ->
                    MeshPart("part ${i + 1}", i * 3, 3, i * 3, 3, at + i * 9, at + i * 9, 0f, at + i * 9 + 8, at + i * 9 + 8, 8f)
                },
        )
    }

    private fun source(
        name: String,
        mesh: MeshData,
        triExtruders: IntArray? = null,
    ) = PlateMesh.Source(name, mesh, triExtruders)

    /** The corner points of a part, the way the preview draws it. */
    private fun corners(
        mesh: MeshData,
        index: Int,
    ): List<Float> {
        val part = mesh.partsForRendering[index]
        return (part.indexOffset until part.indexOffset + part.indexCount).flatMap { i ->
            val vertex = mesh.indices[i]
            assertTrue("vertex $vertex is outside part $index", vertex in part.vertexOffset until part.vertexOffset + part.vertexCount)
            List(3) { mesh.positions[vertex * 3 + it] }
        }
    }

    @Test
    fun aFileOnItsOwnStaysTheMeshItWasReadAs() {
        val cube = mesh(1)
        assertSame(cube, PlateMesh.combine(listOf(source("cube", cube))))
    }

    @Test
    fun everyPartKeepsItsTriangles() {
        val lidAndBox = mesh(2)
        val clip = mesh(1, at = 50f, listed = false)
        val plate = PlateMesh.combine(listOf(source("lid and box", lidAndBox), source("clip", clip)))
        assertEquals(corners(lidAndBox, 0), corners(plate, 0))
        assertEquals(corners(lidAndBox, 1), corners(plate, 1))
        assertEquals(corners(clip, 0), corners(plate, 2))
        assertEquals(listOf(0, 0, 1), plate.parts.map { it.file })
        assertEquals("the box around everything", listOf(0f, 58f), listOf(plate.minX, plate.maxX))
        assertNull(plate.triExtruders)
    }

    @Test
    fun aPartOnItsOwnInAFileIsCalledLikeTheFile() {
        val plate = PlateMesh.combine(listOf(source("clip", mesh(1)), source("lid and box", mesh(2)), source("hook", mesh(1, listed = false))))
        assertEquals(listOf("clip", "part 1", "part 2", "hook"), plate.parts.map { it.name })
    }

    @Test
    fun coloursGoWithTheirTriangles() {
        val plate = PlateMesh.combine(listOf(source("plain", mesh(1)), source("painted", mesh(2), intArrayOf(2, 3))))
        assertArrayEquals(intArrayOf(1, 2, 3), plate.triExtruders)
        assertEquals(listOf(listOf(0), listOf(1), listOf(2)), plate.filamentsPerPart())
    }

    @Test
    fun aFileThatJoinsGoesBehindThePartsAndBeforeTheCopies() {
        val lidAndBox = source("lid and box", mesh(2))
        val before = PartCopies.add(PartCopies.add(lidAndBox.mesh, 1), 0).parts
        val plate = PlateMesh.rebuild(before, listOf(lidAndBox, source("clip", mesh(1, at = 50f)))) { it }
        assertEquals(listOf("part 1", "part 2", "clip", "part 2 (2)", "part 1 (2)"), plate.mesh.parts.map { it.name })
        assertEquals(listOf(null, null, null, 1, 0), plate.mesh.parts.map { it.copyOf })
        assertEquals(listOf(0, 0, 1, 0, 0), plate.mesh.parts.map { it.file })
        assertEquals(listOf(0, 1, 3, 4), plate.moved)
        assertEquals(corners(lidAndBox.mesh, 1), corners(plate.mesh, 3))
    }

    @Test
    fun aFileThatLeavesTakesItsCopiesAlong() {
        val files = listOf(source("clip", mesh(1)), source("lid and box", mesh(2, at = 50f)), source("hook", mesh(1, at = 90f)))
        var mesh = PlateMesh.combine(files)
        for (index in listOf(0, 2, 3, 0)) mesh = PartCopies.add(mesh, index)
        assertEquals(listOf("clip", "part 1", "part 2", "hook", "clip (2)", "part 2 (2)", "hook (2)", "clip (3)"), mesh.parts.map { it.name })

        val withoutClip = PlateMesh.rebuild(mesh.parts, files.drop(1)) { if (it == 0) null else it - 1 }
        assertEquals(listOf("part 1", "part 2", "hook", "part 2 (2)", "hook (2)"), withoutClip.mesh.parts.map { it.name })
        assertEquals(listOf(null, null, null, 1, 2), withoutClip.mesh.parts.map { it.copyOf })
        assertEquals(listOf(0, 0, 1, 0, 1), withoutClip.mesh.parts.map { it.file })
        assertEquals(listOf(null, 0, 1, 2, null, 3, 4, null), withoutClip.moved)
        assertEquals(corners(mesh, 6), corners(withoutClip.mesh, 4))

        val withoutBox = PlateMesh.rebuild(mesh.parts, listOf(files[0], files[2])) { listOf(0, null, 1)[it] }
        assertEquals(listOf("clip", "hook", "clip (2)", "hook (2)", "clip (3)"), withoutBox.mesh.parts.map { it.name })
        assertEquals(listOf(0, null, null, 1, 2, null, 3, 4), withoutBox.moved)
    }

    @Test
    fun theLastFileLeftIsTheMeshItWasReadAsWithItsCopies() {
        val hook = source("hook", mesh(1, at = 90f, listed = false))
        val mesh = PartCopies.add(PlateMesh.combine(listOf(source("clip", mesh(1)), hook)), 1)
        val left = PlateMesh.rebuild(mesh.parts, listOf(hook)) { if (it == 1) 0 else null }
        assertTrue(left.mesh.sharesGeometryWith(hook.mesh))
        assertEquals(listOf(null, 0, 1), left.moved)
        assertEquals(listOf(null, 0), left.mesh.parts.map { it.copyOf })
        assertEquals(listOf(0, 0), left.mesh.parts.map { it.file })
    }
}
