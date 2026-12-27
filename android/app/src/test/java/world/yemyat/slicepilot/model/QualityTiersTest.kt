package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class QualityTiersTest {
    private fun tiers(
        makerDefault: String?,
        nozzle: Float,
        vararg presets: String,
    ) = listOf("Draft", "Standard", "Quality").map { QualityTiers.pick(it, presets.toList(), makerDefault, nozzle) }

    @Test
    fun startsWithTheHeightTheMakerChose() {
        // Every preset of this printer is called "Standard" and the list starts with the finest.
        assertEquals(
            listOf("0.24mm Standard @K", "0.20mm Standard @K", "0.16mm Standard @K"),
            tiers(
                "0.20mm Standard @K",
                0.4f,
                "0.08mm Standard @K",
                "0.12mm Standard @K",
                "0.16mm Standard @K",
                "0.20mm Standard @K",
                "0.24mm Standard @K",
                "0.28mm Standard @K",
            ),
        )
    }

    @Test
    fun keepsPresetsNamedAfterTheLevel() {
        val presets = arrayOf("0.12mm Fine @P", "0.16mm Optimal @P", "0.20mm Standard @P", "0.20mm Strength @P", "0.24mm Draft @P", "0.28mm Extra Draft @P")
        val named = listOf("0.24mm Draft @P", "0.20mm Standard @P", "0.16mm Optimal @P")
        assertEquals(named, tiers("0.20mm Standard @P", 0.4f, *presets))
        assertEquals(named, tiers("0.20mm Strength @P", 0.4f, *presets))
        assertEquals(named, tiers("0.16mm Optimal @P", 0.4f, *presets))
        assertEquals(named, tiers(null, 0.4f, *presets))
    }

    @Test
    fun understandsMakerDefaultsTheListSpellsDifferently() {
        assertEquals("0.20 Standard @U (0.4 nozzle)", tiers("0.20 Standard @U", 0.4f, "0.12 Fine @U (0.4 nozzle)", "0.20 Standard @U (0.4 nozzle)")[1])
        assertEquals("0.20mm Quality @A", tiers("0.20mm Quality @A;0.30mm Fast @A", 0.4f, "0.10mm Detail @A", "0.20mm Quality @A")[1])
        // Not in the list at all, and too thick for the nozzle.
        assertEquals("0.12mm Fine @M", tiers("0.20mm Standard @M", 0.2f, "0.08mm Extra Fine @M", "0.12mm Fine @M", "0.16mm Optimal @M")[1])
    }

    @Test
    fun usesTheStandardPresetWhereThereIsNoOtherStep() {
        assertEquals(List(3) { "0.40mm Standard @N" }, tiers("0.40mm Standard @N", 0.8f, "0.40mm Standard @N"))
        assertEquals(List(3) { "My own" }, tiers(null, 0.4f, "My own"))
        assertNull(QualityTiers.pick("Standard", emptyList(), null, 0.4f))
    }
}
