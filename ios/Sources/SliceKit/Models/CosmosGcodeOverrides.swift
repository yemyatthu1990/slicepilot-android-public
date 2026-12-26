//
//  CosmosGcodeOverrides.swift
//  SliceKit
//
//  Generates libslic3r INI overrides for OpenCentauri COSMOS (and Klipper/Moonraker) printers.
//  Mirrors Android `CosmosGcodeOverrides.kt`.
//
//  Klipper loads the spool a `T<n>` names, so the G-code has to carry the slots, not the colour numbers.
//

import Foundation

public enum CosmosGcodeOverrides {
    /// The G-code of a one-nozzle machine that loads the filaments: at the start, and at each change.
    public struct ToolGcode: Sendable {
        public let start: String
        public let change: String

        public init(start: String, change: String) {
            self.start = start
            self.change = change
        }
    }

    /// A line that loads a filament by the engine's number: `T[next_extruder]`, `T{initial_tool}`.
    private static let toolLine = try! NSRegularExpression(
        pattern: #"^([ \t]*)T[\[{](initial_tool|initial_extruder|initial_no_support_extruder|next_extruder)[\]}](.*)$"#,
        options: .anchorsMatchLines
    )

    /// True when the selected printer/profile combination should use COSMOS Klipper macros
    /// instead of stock Elegoo SDCP/MQTT machine G-code.
    public static func isCosmosTarget(
        lanProtocol: PrinterProtocol?,
        printerModel: String,
        machineProfile: String
    ) -> Bool {
        guard lanProtocol == .moonraker else { return false }
        return printerModel.range(of: "cosmos", options: .caseInsensitive) != nil
            || printerModel.range(of: "centauri", options: .caseInsensitive) != nil
            || machineProfile.range(of: "centauri", options: .caseInsensitive) != nil
    }

    /// Build the Moonraker/COSMOS INI override snippet appended to libslic3r overrides.
    ///
    /// Stock Elegoo Centauri machine profiles emit proprietary commands (`M729`, `M8213` on CC1;
    /// `M6211`, `G180` on CC2) that intentionally trigger `action_emergency_stop()` in COSMOS.
    /// Replacing start, end, layer-change, and toolchange G-code with COSMOS macros (`PRINT_START`,
    /// `PRINT_END`, and AFC `T<n> PURGE_LENGTH=[flush_length]`) prevents Klipper shutdowns on both
    /// single-filament and CANVAS/AFC setups.
    /// `ownGcode` is the profile's G-code, for another printer that reports its spools: it only gets
    /// the slots.
    public static func buildIniOverrides(
        isCosmos: Bool,
        hasAfc: Bool,
        multiColour: Bool,
        dualSupport: Bool,
        slots: [PrintSlot] = [],
        filamentCount: Int = 1,
        ownGcode: ToolGcode? = nil
    ) -> String {
        var lines: [String] = ["exclude_object=1"]
        let validSlots = slots.filter { $0.t >= 0 && $0.trayId >= 0 }.sorted { $0.t < $1.t }
        let changesSpools = multiColour || dualSupport
        let hasRemap = changesSpools && validSlots.contains { $0.t != $0.trayId }
        if hasRemap && (isCosmos || ownGcode != nil) {
            // The engine adds its own `T<colour>` to every change that didn't end at that number,
            // which would swap to the wrong spool right after `T<slot>`. This makes it a comment
            // (`; MANUAL_TOOL_CHANGE T<colour>`, read by the previews). It also leaves out the
            // change G-code of the first colour, so the start G-code has to load that one.
            lines.append("manual_filament_change=1")
        }
        guard isCosmos else {
            // Colours in the slots of their own numbers need nothing: the engine's `T<n>` fit.
            if let ownGcode, !validSlots.isEmpty, hasRemap || !changesSpools {
                lines += withSlots(ownGcode, slots: validSlots, changesSpools: changesSpools)
            }
            return lines.joined(separator: "\n") + "\n"
        }

        let useAfc = hasAfc || multiColour || dualSupport || !slots.isEmpty
        let initialToolExpr: String
        if !multiColour && !dualSupport && validSlots.count == 1 {
            initialToolExpr = "\(validSlots[0].trayId)"
        } else if hasRemap {
            initialToolExpr = buildConditionalExpr(
                variable: "initial_extruder",
                slots: validSlots,
                valuePrefix: "",
                fallback: "[initial_extruder]"
            )
        } else {
            initialToolExpr = "[initial_extruder]"
        }

        let startLines = [
            "M104 S0",
            "M140 S0",
            "SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count]",
            "PRINT_START EXTRUDER={nozzle_temperature_initial_layer[initial_extruder]} BED=[bed_temperature_initial_layer_single] CHAMBER={chamber_temperature[initial_extruder]} TOOL=\(initialToolExpr)",
            "{if enable_pressure_advance[initial_extruder] == \"true\"}",
            "SET_PRESSURE_ADVANCE ADVANCE=[pressure_advance]",
            "{endif}",
            "SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count] CURRENT_LAYER=0",
        ]
        lines.append("machine_start_gcode=\(startLines.joined(separator: "\\n"))")
        lines.append("machine_end_gcode=PRINT_END")
        lines.append("layer_change_gcode=SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count] CURRENT_LAYER={layer_num+1}")

        if useAfc {
            let nextToolCmd: String
            if hasRemap {
                nextToolCmd = buildConditionalExpr(
                    variable: "next_extruder",
                    slots: validSlots,
                    valuePrefix: "T",
                    fallback: "T[next_extruder]"
                )
            } else {
                nextToolCmd = "T[next_extruder]"
            }
            let changeLines = [
                "M106 S0",
                "M106 P2 S0",
                "\(nextToolCmd) PURGE_LENGTH=[flush_length]",
            ]
            lines.append("change_filament_gcode=\(changeLines.joined(separator: "\\n"))")
            if multiColour || dualSupport {
                lines.append("purge_in_prime_tower=0")
            }
        } else {
            lines.append("change_filament_gcode=M600")
        }

        let count = max(1, filamentCount)
        let emptyFilaments = Array(repeating: "\"\"", count: count).joined(separator: ";")
        lines.append("filament_start_gcode=\(emptyFilaments)")

        return lines.joined(separator: "\n") + "\n"
    }

    /// The profile's own start and change G-code, with the slots in place of the colour numbers.
    private static func withSlots(_ own: ToolGcode, slots: [PrintSlot], changesSpools: Bool) -> [String] {
        func load(_ variable: String) -> String {
            buildConditionalExpr(variable: variable, slots: slots, valuePrefix: "T", fallback: "T[\(variable)]")
        }
        // The engine takes this for its own command, and counts what follows for that colour.
        func colour(_ variable: String) -> String { "; MANUAL_TOOL_CHANGE T[\(variable)]" }
        func toolLines(_ gcode: String) -> [NSTextCheckingResult] {
            toolLine.matches(in: gcode, range: NSRange(gcode.startIndex..., in: gcode))
        }
        func mapped(_ gcode: String) -> String {
            var out = gcode
            for match in toolLines(gcode).reversed() {
                guard let all = Range(match.range, in: gcode),
                      let indent = Range(match.range(at: 1), in: gcode),
                      let name = Range(match.range(at: 2), in: gcode),
                      let rest = Range(match.range(at: 3), in: gcode) else { continue }
                let variable = String(gcode[name])
                out.replaceSubrange(all, with: gcode[indent] + load(variable) + gcode[rest] + "\n" + colour(variable))
            }
            return out
        }
        func line(_ key: String, _ gcode: String...) -> String {
            let text = gcode.map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
            return "\(key)=" + text
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\n", with: "\\n")
        }

        let start = line("machine_start_gcode", mapped(own.start), load("initial_extruder"), colour("initial_extruder"))
        guard changesSpools else { return [start] }
        let ownLoad = toolLines(own.change).isEmpty ? load("next_extruder") : ""
        return [start, line("change_filament_gcode", mapped(own.change), ownLoad)]
    }

    private static func buildConditionalExpr(
        variable: String,
        slots: [PrintSlot],
        valuePrefix: String,
        fallback: String
    ) -> String {
        guard !slots.isEmpty else { return fallback }
        var out = ""
        for (idx, slot) in slots.enumerated() {
            if idx == 0 {
                out += "{if \(variable) == \(slot.t)}"
            } else {
                out += "{elsif \(variable) == \(slot.t)}"
            }
            out += "\(valuePrefix)\(slot.trayId)"
        }
        out += "{else}\(fallback){endif}"
        return out
    }
}
