package world.yemyat.slicepilot.cloud

import world.yemyat.slicepilot.model.BundledProfileCatalog.ToolGcode

/**
 * Generates libslic3r INI overrides for OpenCentauri COSMOS (and Klipper/Moonraker) printers.
 *
 * Stock Elegoo Centauri machine profiles emit Elegoo-proprietary commands (`M729`, `M8213` on CC1;
 * `M6211`, `G180` on CC2) that intentionally trigger `action_emergency_stop()` in COSMOS
 * (`centauri-carbon-{1,2}/macros.cfg`). Replacing the machine start, end, layer-change, and
 * toolchange G-code with COSMOS macros (`PRINT_START`, `PRINT_END`, and AFC
 * `T<n> PURGE_LENGTH=[flush_length]`) prevents Klipper shutdowns on both single-filament and
 * CANVAS/AFC setups.
 *
 * Klipper loads the spool a `T<n>` names, so the G-code has to carry the slots, not the colour numbers.
 */
object CosmosGcodeOverrides {
    /** A line that loads a filament by the engine's number: `T[next_extruder]`, `T{initial_tool}`. */
    private val TOOL_LINE =
        Regex("""^([ \t]*)T[\[{](initial_tool|initial_extruder|initial_no_support_extruder|next_extruder)[\]}](.*)$""", RegexOption.MULTILINE)

    /**
     * True when the selected printer/profile combination should use COSMOS Klipper macros instead
     * of stock Elegoo SDCP/MQTT machine G-code.
     */
    fun isCosmosTarget(
        protocol: PrinterProtocol?,
        printerModel: String,
        machineProfile: String,
    ): Boolean {
        if (protocol != PrinterProtocol.MOONRAKER) return false
        return printerModel.contains("cosmos", ignoreCase = true) ||
            printerModel.contains("centauri", ignoreCase = true) ||
            machineProfile.contains("centauri", ignoreCase = true)
    }

    /**
     * Build the Moonraker/COSMOS INI override snippet appended to libslic3r overrides.
     *
     * Always emits `exclude_object=1` for Moonraker printers (COSMOS disables Moonraker's
     * on-printer object processor to save RAM). For COSMOS targets, also overrides machine
     * start/end/layer/toolchange G-code and clears stock Elegoo `filament_start_gcode`
     * (`M106 P3` right after start can trigger `Timer too close` on COSMOS + CANVAS).
     * [ownGcode] is the profile's G-code, for another printer that reports its spools: it only gets
     * the slots.
     */
    fun buildIniOverrides(
        isCosmos: Boolean,
        hasAfc: Boolean,
        multiColour: Boolean,
        dualSupport: Boolean,
        slots: List<PrintSlot> = emptyList(),
        filamentCount: Int = 1,
        ownGcode: ToolGcode? = null,
    ): String =
        buildString {
            appendLine("exclude_object=1")
            val validSlots = slots.filter { it.t >= 0 && it.trayId >= 0 }.sortedBy { it.t }
            val changesSpools = multiColour || dualSupport
            val hasRemap = changesSpools && validSlots.any { it.t != it.trayId }
            if (hasRemap && (isCosmos || ownGcode != null)) {
                // The engine adds its own `T<colour>` to every change that didn't end at that number,
                // which would swap to the wrong spool right after `T<slot>`. This makes it a comment
                // (`; MANUAL_TOOL_CHANGE T<colour>`, read by the previews). It also leaves out the
                // change G-code of the first colour, so the start G-code has to load that one.
                appendLine("manual_filament_change=1")
            }
            if (!isCosmos) {
                // Colours in the slots of their own numbers need nothing: the engine's `T<n>` fit.
                if (ownGcode != null && validSlots.isNotEmpty() && (hasRemap || !changesSpools)) {
                    append(withSlots(ownGcode, validSlots, changesSpools))
                }
                return@buildString
            }

            val useAfc = hasAfc || multiColour || dualSupport || slots.isNotEmpty()
            val initialToolExpr =
                when {
                    !multiColour && !dualSupport && validSlots.size == 1 ->
                        validSlots.first().trayId.toString()

                    hasRemap ->
                        buildConditionalExpr(
                            variable = "initial_extruder",
                            slots = validSlots,
                            valuePrefix = "",
                            fallback = "[initial_extruder]",
                        )

                    else -> "[initial_extruder]"
                }

            val startLines =
                listOf(
                    "M104 S0",
                    "M140 S0",
                    "SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count]",
                    "PRINT_START EXTRUDER={nozzle_temperature_initial_layer[initial_extruder]} BED=[bed_temperature_initial_layer_single] CHAMBER={chamber_temperature[initial_extruder]} TOOL=$initialToolExpr",
                    "{if enable_pressure_advance[initial_extruder] == \"true\"}",
                    "SET_PRESSURE_ADVANCE ADVANCE=[pressure_advance]",
                    "{endif}",
                    "SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count] CURRENT_LAYER=0",
                )
            appendLine("machine_start_gcode=${startLines.joinToString("\\n")}")
            appendLine("machine_end_gcode=PRINT_END")
            appendLine("layer_change_gcode=SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count] CURRENT_LAYER={layer_num+1}")

            if (useAfc) {
                val nextToolCmd =
                    if (hasRemap) {
                        buildConditionalExpr(
                            variable = "next_extruder",
                            slots = validSlots,
                            valuePrefix = "T",
                            fallback = "T[next_extruder]",
                        )
                    } else {
                        "T[next_extruder]"
                    }
                val changeLines =
                    listOf(
                        "M106 S0",
                        "M106 P2 S0",
                        "$nextToolCmd PURGE_LENGTH=[flush_length]",
                    )
                appendLine("change_filament_gcode=${changeLines.joinToString("\\n")}")
                if (multiColour || dualSupport) {
                    appendLine("purge_in_prime_tower=0")
                }
            } else {
                appendLine("change_filament_gcode=M600")
            }

            // Clear Elegoo stock filament_start_gcode (which runs M106 P3 immediately after
            // PRINT_START and can trigger Kalico/Klipper "Timer too close" on COSMOS + CANVAS).
            val count = maxOf(1, filamentCount)
            val emptyFilaments = (0 until count).joinToString(";") { "\"\"" }
            appendLine("filament_start_gcode=$emptyFilaments")
        }

    /** The profile's own start and change G-code, with the slots in place of the colour numbers. */
    private fun withSlots(
        own: ToolGcode,
        slots: List<PrintSlot>,
        changesSpools: Boolean,
    ): String {
        fun load(variable: String) = buildConditionalExpr(variable, slots, valuePrefix = "T", fallback = "T[$variable]")

        // The engine takes this for its own command, and counts what follows for that colour.
        fun colour(variable: String) = "; MANUAL_TOOL_CHANGE T[$variable]"

        fun mapped(gcode: String) =
            TOOL_LINE.replace(gcode) { m ->
                val (indent, variable, rest) = m.destructured
                "$indent${load(variable)}$rest\n${colour(variable)}"
            }

        fun line(
            key: String,
            vararg gcode: String,
        ): String {
            val text = gcode.map { it.trim('\n') }.filter { it.isNotEmpty() }.joinToString("\n")
            return "$key=" + text.replace("\\", "\\\\").replace("\n", "\\n") + "\n"
        }

        val start = line("machine_start_gcode", mapped(own.start), load("initial_extruder"), colour("initial_extruder"))
        if (!changesSpools) return start
        val ownLoad = if (TOOL_LINE.containsMatchIn(own.change)) "" else load("next_extruder")
        return start + line("change_filament_gcode", mapped(own.change), ownLoad)
    }

    private fun buildConditionalExpr(
        variable: String,
        slots: List<PrintSlot>,
        valuePrefix: String,
        fallback: String,
    ): String {
        if (slots.isEmpty()) return fallback
        val sb = StringBuilder()
        slots.forEachIndexed { idx, slot ->
            if (idx == 0) {
                sb.append("{if $variable == ${slot.t}}")
            } else {
                sb.append("{elsif $variable == ${slot.t}}")
            }
            sb.append(valuePrefix).append(slot.trayId)
        }
        sb.append("{else}").append(fallback).append("{endif}")
        return sb.toString()
    }
}
