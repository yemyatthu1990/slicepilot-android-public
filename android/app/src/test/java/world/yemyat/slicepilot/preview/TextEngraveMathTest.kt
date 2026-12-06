package world.yemyat.slicepilot.preview

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.model.MeshData
import world.yemyat.slicepilot.model.PackedTextModifiers
import world.yemyat.slicepilot.model.TextStamp
import world.yemyat.slicepilot.model.TextStampMode
import kotlin.math.abs
import kotlin.math.sqrt

class TextEngraveMathTest {
    private fun unitCubeMesh(
        minX: Float = -10f,
        maxX: Float = 10f,
        minY: Float = -10f,
        maxY: Float = 10f,
        minZ: Float = 0f,
        maxZ: Float = 20f,
    ): MeshData {
        // 8 corners of an axis-aligned box, 12 outward CCW triangles.
        val pos =
            floatArrayOf(
                minX, minY, minZ, // 0
                maxX, minY, minZ, // 1
                maxX, maxY, minZ, // 2
                minX, maxY, minZ, // 3
                minX, minY, maxZ, // 4
                maxX, minY, maxZ, // 5
                maxX, maxY, maxZ, // 6
                minX, maxY, maxZ, // 7
            )
        val nrm = FloatArray(pos.size)
        val idx =
            intArrayOf(
                // Top (+Z)
                4, 5, 6, 4, 6, 7,
                // Bottom (-Z)
                0, 2, 1, 0, 3, 2,
                // Front (-Y)
                0, 1, 5, 0, 5, 4,
                // Back (+Y)
                2, 3, 7, 2, 7, 6,
                // Right (+X)
                1, 2, 6, 1, 6, 5,
                // Left (-X)
                3, 0, 4, 3, 4, 7,
            )
        return MeshData(pos, nrm, idx, minX, minY, minZ, maxX, maxY, maxZ)
    }

    @Test
    fun mat4InvertRoundTrip() {
        val t =
            ModelTransform(
                rotX = 30f,
                rotY = 45f,
                rotZ = 60f,
                mirrorX = true,
                offsetX = 12f,
                offsetY = -8f,
                scaleX = 2.0f,
                scaleY = 0.75f,
                scaleZ = 1.5f,
            )
        val m = t.worldMatrix(5f, -3f, 10f, 128f, 128f, 0f, 10f, 10f, 10f)
        val inv = Mat4.invert(m)
        assertNotNull(inv)
        val prod = Mat4.multiply(m, inv!!)
        for (c in 0..3) {
            for (r in 0..3) {
                val expected = if (r == c) 1f else 0f
                assertEquals("Entry ($r,$c)", expected, prod[c * 4 + r], 1e-4f)
            }
        }
    }

    @Test
    fun worldBasisIsRightHandedOrthonormal() {
        val normals =
            listOf(
                floatArrayOf(0f, 0f, 1f),
                floatArrayOf(0f, 0f, -1f),
                floatArrayOf(1f, 0f, 0f),
                floatArrayOf(0f, -1f, 0f),
                floatArrayOf(0.5f, 0.5f, 0.70710677f),
            )
        for (n in normals) {
            val (r, u, k) = TextStamp.worldBasisFromNormal(n[0], n[1], n[2])
            // Check right x up == normal.
            val cx = r[1] * u[2] - r[2] * u[1]
            val cy = r[2] * u[0] - r[0] * u[2]
            val cz = r[0] * u[1] - r[1] * u[0]
            assertEquals(k[0], cx, 1e-4f)
            assertEquals(k[1], cy, 1e-4f)
            assertEquals(k[2], cz, 1e-4f)
            // Check unit lengths.
            assertEquals(1f, sqrt(r[0] * r[0] + r[1] * r[1] + r[2] * r[2]), 1e-4f)
            assertEquals(1f, sqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]), 1e-4f)
        }
    }

    @Test
    fun raycastOnScaledMirroredCubePreservesTrueMmBasis() {
        val cube = unitCubeMesh(minX = 40f, maxX = 60f, minY = -20f, maxY = 0f, minZ = 10f, maxZ = 30f)
        val pose =
            ModelTransform(
                rotZ = 35f,
                mirrorX = true,
                offsetX = 15f,
                offsetY = -10f,
                scaleX = 2.0f,
                scaleY = 0.5f,
                scaleZ = 1.5f,
            )
        val worldMat =
            pose.worldMatrix(
                cube.centerX,
                cube.centerY,
                cube.centerZ,
                128f,
                128f,
                0f,
                10f,
                10f,
                10f,
            )
        val target =
            MeshRaycaster.PickTarget(
                partIndex = -1,
                indexOffset = 0,
                indexCount = cube.indices.size,
                pivotX = cube.centerX,
                pivotY = cube.centerY,
                pivotZ = cube.centerZ,
                worldMatrix = worldMat,
            )

        val hit = MeshRaycaster.defaultTopPlacement(cube, target, 10f, 10f, 10f)
        val stamp =
            TextStamp(
                id = 1L,
                partIndex = hit.partIndex,
                text = "HI",
                mode = TextStampMode.EMBOSS,
                originX = hit.originX,
                originY = hit.originY,
                originZ = hit.originZ,
                rightX = hit.rightX,
                rightY = hit.rightY,
                rightZ = hit.rightZ,
                upX = hit.upX,
                upY = hit.upY,
                upZ = hit.upZ,
                normalX = hit.normalX,
                normalY = hit.normalY,
                normalZ = hit.normalZ,
            )

        // Compose world matrix the exact way ModelPreviewView and slice_jni do.
        val toRaw = Mat4.multiply(Mat4.translation(cube.centerX, cube.centerY, cube.centerZ), stamp.localCenteredMatrix())
        val finalWorld = Mat4.multiply(worldMat, toRaw)

        // Origin must land on top face Z = 30 mm (20mm * 1.5 scaleZ) at bedCenter + offset (143, 118).
        val p0 = Mat4.transformPoint(finalWorld, 0f, 0f, 0f)
        assertEquals(143f, p0[0], 1e-3f)
        assertEquals(118f, p0[1], 1e-3f)
        assertEquals(30f, p0[2], 1e-3f)

        // Text basis vectors in world space must remain unit length and outward (+Z), undistorted by 2x/0.5x scale or mirror.
        val uW = Mat4.transformVector(finalWorld, 1f, 0f, 0f)
        val vW = Mat4.transformVector(finalWorld, 0f, 1f, 0f)
        val nW = Mat4.transformVector(finalWorld, 0f, 0f, 1f)
        assertEquals(1f, sqrt(uW[0] * uW[0] + uW[1] * uW[1] + uW[2] * uW[2]), 1e-4f)
        assertEquals(1f, sqrt(vW[0] * vW[0] + vW[1] * vW[1] + vW[2] * vW[2]), 1e-4f)
        assertEquals(0f, nW[0], 1e-4f)
        assertEquals(0f, nW[1], 1e-4f)
        assertEquals(1f, nW[2], 1e-4f)

        // Determinant of upper 3x3 must be +1 (right-handed, not mirrored!).
        val det =
            uW[0] * (vW[1] * nW[2] - vW[2] * nW[1]) -
                vW[0] * (uW[1] * nW[2] - uW[2] * nW[1]) +
                nW[0] * (uW[1] * vW[2] - uW[2] * vW[1])
        assertTrue("Expected positive right-handed determinant, got $det", abs(det - 1f) < 1e-3f)
    }

    @Test
    fun packedModifiersSkipsBlankText() {
        val empty = PackedTextModifiers.from(listOf(TextStamp(id = 1L, text = "   "))) { "/fonts/$it" }
        assertNull(empty)

        val packed =
            PackedTextModifiers.from(
                listOf(
                    TextStamp(id = 1L, text = "   "),
                    TextStamp(id = 2L, text = "HELLO", sizeMm = 12f, depthMm = 1.5f, mode = TextStampMode.EMBOSS),
                ),
            ) { "/fonts/$it.ttf" }
        assertNotNull(packed)
        assertEquals(1, packed!!.count)
        assertEquals("HELLO", packed.texts[0])
        assertEquals(false, packed.engraves[0])
        assertEquals(16, packed.matrices.size)
    }
}
