package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SupportMaterialConfigTest {

    private val presets = listOf(
        "Elegoo Centauri Carbon 2 0.4 nozzle",
        "Elegoo Centauri Carbon 2 0.4+0.4 nozzle",
        "Elegoo Centauri Carbon 0.4 nozzle",
        "Elegoo Centauri Carbon 0.4C nozzle",
        "Elegoo Neptune 4 0.4 nozzle",
    )

    @Test
    fun cc2StaysOnSingleNozzleProfileForCanvasSupportMaterial() {
        assertEquals(
            "Elegoo Centauri Carbon 2 0.4 nozzle",
            resolveSupportMachineProfile(
                profile = "Elegoo Centauri Carbon 2 0.4 nozzle",
                model = "Centauri Carbon 2",
                availablePresets = presets,
            ),
        )
        // Persisted legacy "0.4+0.4" profile normalizes back to the single-nozzle profile.
        assertEquals(
            "Elegoo Centauri Carbon 2 0.4 nozzle",
            resolveSupportMachineProfile(
                profile = "Elegoo Centauri Carbon 2 0.4+0.4 nozzle",
                model = "Centauri Carbon 2",
                availablePresets = presets,
            ),
        )
    }

    @Test
    fun cc1WithCanvasUsesSingleNozzleCVariant() {
        assertEquals(
            "Elegoo Centauri Carbon 0.4C nozzle",
            resolveSupportMachineProfile(
                profile = "Elegoo Centauri Carbon 0.4 nozzle",
                model = "Centauri Carbon",
                availablePresets = presets,
            ),
        )
    }

    @Test
    fun singleExtruderWithoutCanvasVariantStaysUnchanged() {
        assertEquals(
            "Elegoo Neptune 4 0.4 nozzle",
            resolveSupportMachineProfile(
                profile = "Elegoo Neptune 4 0.4 nozzle",
                model = "Neptune 4",
                availablePresets = presets,
            ),
        )
    }

    @Test
    fun supportOverridesRespectInterfaceOnlyVsFullSupport() {
        val iface = buildSupportFilamentOverrides(interfaceOnly = true)
        assertTrue(iface.contains("support_filament=0"))
        assertTrue(iface.contains("support_interface_filament=2"))
        assertTrue(iface.contains("enable_prime_tower=1"))
        assertFalse(iface.contains("purge_in_prime_tower=1"))

        val full = buildSupportFilamentOverrides(interfaceOnly = false)
        assertTrue(full.contains("support_filament=2"))
        assertTrue(full.contains("support_interface_filament=2"))
        assertTrue(full.contains("enable_prime_tower=1"))
    }

    @Test
    fun towerWallStaysInModelFilamentOnlyWhenAskedFor() {
        // Off by default, and off must not write the key: the engine's own choice stays in charge.
        assertFalse(buildSupportFilamentOverrides(interfaceOnly = true).contains("wipe_tower_filament"))
        assertFalse(SliceConfig().towerWallInModelMaterial)

        for (interfaceOnly in listOf(true, false)) {
            val lines = buildSupportFilamentOverrides(interfaceOnly, towerWallInModelMaterial = true).lines()
            // The model is filament 1 and the support spool filament 2 (values are 1-based).
            assertTrue("wipe_tower_filament=1" in lines)
            assertTrue("support_interface_filament=2" in lines)
            assertTrue("enable_prime_tower=1" in lines)
        }
    }

    private val plaTray1 = MaterialOption("PLA", "Elegoo PLA @ECC2", "#E53935", trayId = 0, canvasId = 0, spoolType = "PLA")
    private val petgTray2 = MaterialOption("PETG", "Elegoo PETG @ECC2", "#F5F5F5", trayId = 1, canvasId = 0, spoolType = "PETG")
    private val plainPetg = MaterialOption("PETG", "Elegoo PETG @ECC2", null)

    private fun picked(option: MaterialOption) =
        SliceConfig(
            supportEnabled = true,
            supportFilamentPreset = option.profile,
            supportFilamentColor = option.colorHex,
            supportFilamentTrayId = option.trayId,
            supportFilamentCanvasId = option.canvasId,
            supportFilamentType = option.spoolType,
        )

    @Test
    fun savedSupportSpoolOnlyCountsWhileThePrinterOffersIt() {
        val saved = picked(petgTray2)
        assertEquals(petgTray2, resolveSupportMaterial(saved, listOf(plaTray1, petgTray2)))

        // Printer left: the list is plain presets, and the same preset is not that spool.
        assertNull(resolveSupportMaterial(saved, listOf(plainPetg)))
        // Another printer: its tray 2 holds something else, or the PETG sits in another Canvas.
        val plaTray2 = petgTray2.copy(label = "PLA", profile = "Elegoo PLA @ECC2", spoolType = "PLA")
        assertNull(resolveSupportMaterial(saved, listOf(plaTray1, plaTray2)))
        assertNull(resolveSupportMaterial(saved, listOf(petgTray2.copy(canvasId = 1))))
        // Trays not loaded yet.
        assertNull(resolveSupportMaterial(saved, emptyList()))

        assertNull(resolveSupportMaterial(saved.copy(supportEnabled = false), listOf(petgTray2)))
        assertNull(resolveSupportMaterial(SliceConfig(supportEnabled = true), listOf(plaTray1, petgTray2)))
    }

    @Test
    fun savedSupportSpoolKeepsItsTrayWhenThePresetChanges() {
        // A new nozzle, or another Filament profile for that tray: same spool, today's preset and colour.
        val reprofiled = petgTray2.copy(profile = "Elegoo Rapid PETG @ECC2", colorHex = "#1E88E5")
        assertEquals(reprofiled, resolveSupportMaterial(picked(petgTray2), listOf(plaTray1, reprofiled)))

        // Saved by a version that did not store the type: the preset still has to match.
        val untyped = picked(petgTray2).copy(supportFilamentType = null)
        assertEquals(petgTray2, resolveSupportMaterial(untyped, listOf(plaTray1, petgTray2)))
        assertNull(resolveSupportMaterial(untyped, listOf(plaTray1, reprofiled)))
    }

    @Test
    fun plainSupportPresetDoesNotTurnIntoATray() {
        val saved = picked(plainPetg)
        assertEquals(plainPetg, resolveSupportMaterial(saved, listOf(MaterialOption("PLA", "Elegoo PLA @ECC2", null), plainPetg)))
        assertNull(resolveSupportMaterial(saved, listOf(plaTray1, petgTray2)))
    }
}
