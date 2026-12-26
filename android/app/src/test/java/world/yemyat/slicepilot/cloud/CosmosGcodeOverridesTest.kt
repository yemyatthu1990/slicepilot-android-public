package world.yemyat.slicepilot.cloud

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.model.BundledProfileCatalog.ToolGcode

class CosmosGcodeOverridesTest {
    @Test
    fun isCosmosTargetMatchesCosmosAndCentauriOnMoonrakerOnly() {
        assertTrue(
            CosmosGcodeOverrides.isCosmosTarget(
                protocol = PrinterProtocol.MOONRAKER,
                printerModel = "Centauri Carbon (COSMOS)",
                machineProfile = "Elegoo Centauri Carbon 0.4 nozzle",
            ),
        )
        assertTrue(
            CosmosGcodeOverrides.isCosmosTarget(
                protocol = PrinterProtocol.MOONRAKER,
                printerModel = "Klipper (Moonraker)",
                machineProfile = "Elegoo Centauri Carbon 0.4 nozzle",
            ),
        )
        assertFalse(
            CosmosGcodeOverrides.isCosmosTarget(
                protocol = PrinterProtocol.CC1_SDCP,
                printerModel = "Centauri Carbon",
                machineProfile = "Elegoo Centauri Carbon 0.4 nozzle",
            ),
        )
        assertFalse(
            CosmosGcodeOverrides.isCosmosTarget(
                protocol = PrinterProtocol.MOONRAKER,
                printerModel = "Klipper (Moonraker)",
                machineProfile = "Voron 2.4 0.4 nozzle",
            ),
        )
    }

    @Test
    fun singleFilamentCosmosReplacesElegooEmergencyStopMacros() {
        val ini =
            CosmosGcodeOverrides.buildIniOverrides(
                isCosmos = true,
                hasAfc = false,
                multiColour = false,
                dualSupport = false,
                slots = emptyList(),
                filamentCount = 1,
            )
        assertTrue(ini.contains("exclude_object=1"))
        assertTrue(ini.contains("machine_start_gcode=M104 S0\\nM140 S0\\n"))
        assertTrue(ini.contains("PRINT_START EXTRUDER={nozzle_temperature_initial_layer[initial_extruder]} BED=[bed_temperature_initial_layer_single] CHAMBER={chamber_temperature[initial_extruder]} TOOL=[initial_extruder]"))
        assertTrue(ini.contains("machine_end_gcode=PRINT_END"))
        assertTrue(ini.contains("change_filament_gcode=M600"))
        assertTrue(ini.contains("filament_start_gcode=\"\""))
        assertFalse(ini.contains("M729"))
        assertFalse(ini.contains("M8213"))
        assertFalse(ini.contains("M6211"))
        assertFalse(ini.contains("G180"))
    }

    @Test
    fun cosmosCanvasSingleColourPassesSelectedSlotAsTool() {
        val ini =
            CosmosGcodeOverrides.buildIniOverrides(
                isCosmos = true,
                hasAfc = true,
                multiColour = false,
                dualSupport = false,
                slots = listOf(PrintSlot(t = 0, canvasId = 0, trayId = 2)),
                filamentCount = 1,
            )
        assertTrue(ini.contains("TOOL=2"))
        assertTrue(ini.contains("change_filament_gcode=M106 S0\\nM106 P2 S0\\nT[next_extruder] PURGE_LENGTH=[flush_length]"))
        assertFalse(ini.contains("manual_filament_change"))
    }

    @Test
    fun cosmosCanvasMultiColourWithSlotRemapEmitsConditionalTools() {
        val ini =
            CosmosGcodeOverrides.buildIniOverrides(
                isCosmos = true,
                hasAfc = true,
                multiColour = true,
                dualSupport = false,
                slots = listOf(
                    PrintSlot(t = 0, canvasId = 0, trayId = 2),
                    PrintSlot(t = 1, canvasId = 0, trayId = 0),
                ),
                filamentCount = 2,
            )
        assertTrue(ini.contains("TOOL={if initial_extruder == 0}2{elsif initial_extruder == 1}0{else}[initial_extruder]{endif}"))
        assertTrue(ini.contains("{if next_extruder == 0}T2{elsif next_extruder == 1}T0{else}T[next_extruder]{endif} PURGE_LENGTH=[flush_length]"))
        assertTrue(ini.contains("purge_in_prime_tower=0"))
        assertTrue(ini.contains("filament_start_gcode=\"\";\"\""))
        // Without it the engine adds `T0`/`T1` behind `T2`/`T0` and the printer swaps again.
        assertTrue(ini.lines().contains("manual_filament_change=1"))
    }

    @Test
    fun coloursInTheSlotsOfTheirOwnNumbersKeepTheEnginesCommands() {
        val inOrder = listOf(PrintSlot(t = 0, canvasId = 0, trayId = 0), PrintSlot(t = 1, canvasId = 0, trayId = 1))
        val centauri = CosmosGcodeOverrides.buildIniOverrides(true, hasAfc = true, multiColour = true, dualSupport = false, slots = inOrder, filamentCount = 2)
        assertFalse(centauri.contains("manual_filament_change"))
        val voron =
            CosmosGcodeOverrides.buildIniOverrides(
                false, hasAfc = true, multiColour = true, dualSupport = false, slots = inOrder, filamentCount = 2, ownGcode = ToolGcode("PRINT_START", ""),
            )
        assertEquals("exclude_object=1\n", voron)
    }

    @Test
    fun otherKlipperPrintersGetTheSlotsInTheirOwnGcode() {
        val slots = listOf(PrintSlot(t = 0, canvasId = 0, trayId = 2), PrintSlot(t = 1, canvasId = 0, trayId = 0))
        val voron = ToolGcode(start = "PRINT_START BED=[bed_temperature_initial_layer_single]\n; T[initial_tool] note\n", change = "")
        assertEquals(
            """
            exclude_object=1
            manual_filament_change=1
            machine_start_gcode=PRINT_START BED=[bed_temperature_initial_layer_single]\n; T[initial_tool] note\n{if initial_extruder == 0}T2{elsif initial_extruder == 1}T0{else}T[initial_extruder]{endif}\n; MANUAL_TOOL_CHANGE T[initial_extruder]
            change_filament_gcode={if next_extruder == 0}T2{elsif next_extruder == 1}T0{else}T[next_extruder]{endif}

            """.trimIndent(),
            CosmosGcodeOverrides.buildIniOverrides(false, hasAfc = true, multiColour = true, dualSupport = false, slots = slots, filamentCount = 2, ownGcode = voron),
        )
        // G-code that loads the filament itself gets the slot in that place, and the colour behind it.
        val own = ToolGcode(start = "START_PRINT\nT[initial_no_support_extruder]\nG92 E0", change = "G1 X0\nT{next_extruder} ; change\nM104 S{nozzle_temperature[next_extruder]}")
        val support = CosmosGcodeOverrides.buildIniOverrides(false, hasAfc = true, multiColour = false, dualSupport = true, slots = slots, filamentCount = 2, ownGcode = own)
        assertTrue(support.contains("START_PRINT\\n{if initial_no_support_extruder == 0}T2{elsif initial_no_support_extruder == 1}T0{else}T[initial_no_support_extruder]{endif}\\n; MANUAL_TOOL_CHANGE T[initial_no_support_extruder]\\nG92 E0\\n{if initial_extruder"))
        assertTrue(support.contains("change_filament_gcode=G1 X0\\n{if next_extruder == 0}T2{elsif next_extruder == 1}T0{else}T[next_extruder]{endif} ; change\\n; MANUAL_TOOL_CHANGE T[next_extruder]\\nM104 S{nozzle_temperature[next_extruder]}\n"))
    }

    @Test
    fun otherKlipperPrintersLoadTheSlotOfAOneColourPrint() {
        val ini =
            CosmosGcodeOverrides.buildIniOverrides(
                false, hasAfc = true, multiColour = false, dualSupport = false, slots = listOf(PrintSlot(t = 0, canvasId = 0, trayId = 2)), ownGcode = ToolGcode("PRINT_START", "M600"),
            )
        assertEquals(
            "exclude_object=1\nmachine_start_gcode=PRINT_START\\n{if initial_extruder == 0}T2{else}T[initial_extruder]{endif}\\n; MANUAL_TOOL_CHANGE T[initial_extruder]\n",
            ini,
        )
    }

    @Test
    fun nonCosmosMoonrakerOnlyEmitsExcludeObject() {
        val ini =
            CosmosGcodeOverrides.buildIniOverrides(
                isCosmos = false,
                hasAfc = false,
                multiColour = false,
                dualSupport = false,
            )
        assertEquals("exclude_object=1\n", ini)
    }
}
