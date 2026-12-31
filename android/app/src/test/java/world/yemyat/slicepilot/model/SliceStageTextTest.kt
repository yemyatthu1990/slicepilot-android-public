package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Test

class SliceStageTextTest {
    @Test
    fun mapsEngineStagesToPhases() {
        assertEquals("Generating infill", SliceStageText.localize("Generating infill toolpath"))
        assertEquals("Generating G-code", SliceStageText.localize("Generating G-code: seam occlusion raycast"))
        assertEquals("Generating supports", SliceStageText.localize("Support: generate contact points"))
        assertEquals("Slicing model", SliceStageText.localize("Applying colour regions "))
        assertEquals("Moved model to fit the prime tower", SliceStageText.localize("Shifted model to fit prime tower"))
    }

    @Test
    fun hidesCountersThatStartOverWithEveryPart() {
        assertEquals("Generating infill", SliceStageText.localize("Generating infill toolpath 136 / 150"))
        assertEquals("Slicing model", SliceStageText.localize("Segmenting colours (layers) 3 / 50"))
        assertEquals("Generating G-code", SliceStageText.localize("Generating G-code: seam overhangs 12 / 150"))
        assertEquals("Generating G-code", SliceStageText.localize("Generating G-code: layer 12"))
        assertEquals("Generating supports", SliceStageText.localize("Generating support: detecting overhangs 3 / 50"))
        assertEquals("Optimizing toolpaths", SliceStageText.localize("Finalizing layers 10 / 50"))
    }

    @Test
    fun passesUnknownTextThrough() {
        assertEquals("Something new", SliceStageText.localize("Something new"))
    }
}
