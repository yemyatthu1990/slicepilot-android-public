package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.preview.ModelTransform

class TextFitAdviceTest {
    private val engrave = TextStamp(id = 1, text = "HELLO", depthMm = 1.0f, mode = TextStampMode.ENGRAVE)
    private val emboss = engrave.copy(mode = TextStampMode.EMBOSS)

    @Test
    fun decodesNativeReport() {
        // conformed, samples, off, maxSag, minNz, minWall
        val fit = TextFit.fromNative(floatArrayOf(1f, 200f, 10f, 1.5f, 0.5f, 2.0f))
        assertNotNull(fit)
        fit!!
        assertTrue(fit.wrapped)
        assertEquals(0.05f, fit.offEdgeFraction, 1e-6f)
        assertEquals(1.5f, fit.maxSagMm, 1e-6f)
        assertEquals(60f, fit.steepestDeg, 0.01f)
        assertEquals(2.0f, fit.minWallMm!!, 1e-6f)
    }

    @Test
    fun unknownWallDecodesAsNull() {
        val fit = TextFit.fromNative(floatArrayOf(0f, 100f, 0f, 0f, 1f, -1f))!!
        assertNull(fit.minWallMm)
        assertEquals(0f, fit.steepestDeg, 1e-3f)
        assertNull(TextFit.fromNative(floatArrayOf(1f, 2f)))
    }

    @Test
    fun flatFitOnTopFaceHasNoWarnings() {
        val fit = TextFit(minWallMm = 10f)
        assertTrue(TextFitAdvice.warnings(engrave, fit, worldNormalZ = 1f).isEmpty())
        assertTrue(TextFitAdvice.warnings(emboss, fit, worldNormalZ = 1f).isEmpty())
    }

    @Test
    fun engravingThroughTheWallIsBlocking() {
        val w = TextFitAdvice.warnings(engrave.copy(depthMm = 2f), TextFit(minWallMm = 1.6f), 1f)
        assertEquals(1, w.size)
        assertTrue(w[0].blocking)
        assertTrue(w[0].message.contains("cuts right through"))
    }

    @Test
    fun thinWallBehindEngravingWarnsWithoutBlocking() {
        val w = TextFitAdvice.warnings(engrave.copy(depthMm = 1.4f), TextFit(minWallMm = 1.6f), 1f)
        assertEquals(1, w.size)
        assertFalse(w[0].blocking)
    }

    @Test
    fun wallThicknessDoesNotMatterForEmboss() {
        assertTrue(TextFitAdvice.warnings(emboss, TextFit(minWallMm = 0.2f), 1f).isEmpty())
    }

    @Test
    fun offEdgeWarnsAndBlocksWhenMostlyOff() {
        val small = TextFitAdvice.warnings(engrave, TextFit(offEdgeFraction = 0.05f), 1f)
        assertEquals(1, small.size)
        assertFalse(small[0].blocking)
        val large = TextFitAdvice.warnings(engrave, TextFit(offEdgeFraction = 0.4f), 1f)
        assertTrue(large[0].blocking)
        assertTrue(TextFitAdvice.warnings(engrave, TextFit(offEdgeFraction = 0.01f), 1f).isEmpty())
    }

    @Test
    fun steepWrapWarns() {
        val w = TextFitAdvice.warnings(emboss, TextFit(wrapped = true, steepestDeg = 70f), 1f)
        assertEquals(1, w.size)
        assertFalse(w[0].blocking)
    }

    @Test
    fun embossFacingDownWarnsAndOnPlateBlocks() {
        val overhang = TextFitAdvice.warnings(emboss, TextFit(), worldNormalZ = -0.8f)
        assertEquals(1, overhang.size)
        assertFalse(overhang[0].blocking)
        val onPlate = TextFitAdvice.warnings(emboss, TextFit(), worldNormalZ = -1f)
        assertTrue(onPlate[0].blocking)
        // Side walls and engravings facing down are fine.
        assertTrue(TextFitAdvice.warnings(emboss, TextFit(), worldNormalZ = 0f).isEmpty())
        assertTrue(TextFitAdvice.warnings(engrave, TextFit(), worldNormalZ = -1f).isEmpty())
    }

    @Test
    fun blankTextHasNoWarnings() {
        assertTrue(TextFitAdvice.warnings(emboss.copy(text = " "), TextFit(offEdgeFraction = 1f), -1f).isEmpty())
    }

    @Test
    fun worldNormalFollowsThePose() {
        // Text on the top face (+Z) of an unposed model points up...
        val top = emboss.copy(normalX = 0f, normalY = 0f, normalZ = 1f)
        assertEquals(1f, TextFitAdvice.worldNormalZ(top, ModelTransform().matrix3())!!, 1e-5f)
        // ...and at the plate once the model is flipped upside down.
        val flipped = ModelTransform(rotX = 180f).matrix3()
        assertEquals(-1f, TextFitAdvice.worldNormalZ(top, flipped)!!, 1e-5f)
        // A side face turned 90 degrees about X ends up facing up or down, never sideways.
        val side = emboss.copy(normalX = 0f, normalY = -1f, normalZ = 0f)
        val tipped = ModelTransform(rotX = 90f).matrix3()
        assertEquals(1f, kotlin.math.abs(TextFitAdvice.worldNormalZ(side, tipped)!!), 1e-5f)
        assertNull(TextFitAdvice.worldNormalZ(top, FloatArray(3)))
    }
}
