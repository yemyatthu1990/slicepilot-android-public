//
//  FileSpools.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/FileSpools.kt`.
//

import Foundation

/// The spools a g-code would print from, to be checked before it prints or changed by hand.
public struct SpoolCheck: Identifiable, Sendable {
    public let id = UUID()
    /// Every filament of the file with the spool it would come from; unused ones are not shown.
    public var rows: [ResolvedFilamentAssignment]
    public let trays: [LoadedTray]
    /// Print asked, because the printer doesn't have the spools the file was sliced for.
    public let printing: Bool
    /// False when the g-code itself names the spools, so only slicing again can change them.
    public let canPick: Bool

    public init(rows: [ResolvedFilamentAssignment], trays: [LoadedTray], printing: Bool, canPick: Bool = true) {
        self.rows = rows
        self.trays = trays
        self.printing = printing
        self.canPick = canPick
    }
}

/// Which spools a finished g-code prints from, however long ago it was sliced: the list kept with the
/// file, held against what the printer has loaded now.
public enum FileSpools {
    public static func of(_ assignments: [ResolvedFilamentAssignment]) -> [FileSpool] {
        assignments.map {
            FileSpool(
                tool: $0.modelIndex, canvasId: $0.slot.canvasId, trayId: $0.slot.trayId,
                type: $0.spoolType, colorHex: $0.spoolColorHex
            )
        }
    }

    public static func of(_ slots: [PrintSlot], trays: [LoadedTray]) -> [FileSpool] {
        slots.map { slot in
            let tray = trays.first { $0.canvasId == slot.canvasId && $0.trayId == slot.trayId }
            return FileSpool(
                tool: slot.t, canvasId: slot.canvasId, trayId: slot.trayId,
                type: tray?.type ?? "", colorHex: tray?.colorHex
            )
        }
    }

    /// The spools of a file: the `kept` ones, or for a file from before they were kept the ones its own
    /// materials and colours point to. Empty for a one-filament file without a list, which prints from
    /// the spool picked in the settings, and for one with the `slotsInGcode`, which a guess could get wrong.
    public static func ofFile(
        _ kept: [FileSpool],
        stats: GcodeStats,
        trays: [LoadedTray],
        slotsInGcode: Bool = false
    ) -> [FileSpool] {
        let inOrder = kept.enumerated().allSatisfy { $0.element.tool == $0.offset }
        if !kept.isEmpty, inOrder, (stats.usedTools?.max() ?? 0) < kept.count { return kept }
        let sliced = filaments(stats)
        if sliced.count < 2 || slotsInGcode { return [] }
        // The support spool still in the settings beats a guess that can't look at any spool.
        if trays.isEmpty, stats.supportsUseTool1 == true { return [] }
        return MultiColourMapping
            .resolveAssignments(modelFilaments: sliced, reportedTrays: trays, compatiblePresets: [])
            .map {
                FileSpool(
                    tool: $0.modelIndex, canvasId: $0.slot.canvasId, trayId: $0.slot.trayId,
                    type: $0.modelType, colorHex: $0.modelColorHex
                )
            }
    }

    /// Every filament of the file with the spool it prints from now: its own as long as the printer
    /// still has it there (or doesn't say what it has), otherwise the closest one.
    public static func assign(
        _ spools: [FileSpool],
        stats: GcodeStats,
        trays: [LoadedTray]
    ) -> [ResolvedFilamentAssignment] {
        let sliced = filaments(stats)
        let own = spools.map { spool in
            sliced.indices.contains(spool.tool)
                ? sliced[spool.tool]
                : ModelFilament(index: spool.tool, type: spool.type, colorHex: spool.colorHex ?? "")
        }
        if !trays.isEmpty {
            let stillThere = spools.filter { isLoaded($0, in: trays) }
                .map { ($0.tool, FilamentSlot(canvasId: $0.canvasId, trayId: $0.trayId)) }
            return MultiColourMapping.resolveAssignments(
                modelFilaments: own,
                reportedTrays: trays,
                compatiblePresets: [],
                overrides: Dictionary(stillThere, uniquingKeysWith: { $1 })
            )
        }
        return zip(spools, own).map { spool, filament in
            ResolvedFilamentAssignment(
                modelIndex: filament.index,
                modelType: filament.type,
                modelColorHex: filament.colorHex,
                used: filament.used,
                slot: FilamentSlot(canvasId: spool.canvasId, trayId: spool.trayId),
                preset: "",
                spoolColorHex: spool.colorHex ?? filament.colorHex,
                spoolType: spool.type.isEmpty ? filament.type : spool.type,
                matchedTray: nil
            )
        }
    }

    /// True when a filament that prints can't come from its spool any more. A single spool holder
    /// leaves nothing to choose, so there a file with one filament is never questioned.
    public static func changed(_ spools: [FileSpool], stats: GcodeStats, trays: [LoadedTray]) -> Bool {
        let printing = spools.filter { stats.usedTools?.contains($0.tool) ?? true }
        if trays.isEmpty || (trays.count == 1 && printing.count == 1) { return false }
        return printing.contains { !isLoaded($0, in: trays) }
    }

    /// `row` moved to `slot`.
    public static func move(
        _ row: ResolvedFilamentAssignment,
        to slot: FilamentSlot,
        trays: [LoadedTray]
    ) -> ResolvedFilamentAssignment {
        let tray = trays.first { $0.canvasId == slot.canvasId && $0.trayId == slot.trayId }
        let type = tray?.type ?? ""
        return ResolvedFilamentAssignment(
            modelIndex: row.modelIndex,
            modelType: row.modelType,
            modelColorHex: row.modelColorHex,
            used: row.used,
            slot: slot,
            preset: row.preset,
            spoolColorHex: MultiColourMapping.normalizeHex(tray?.colorHex) ?? row.modelColorHex,
            spoolType: type.isEmpty ? row.modelType : type,
            matchedTray: tray
        )
    }

    /// What the g-code itself says it was sliced with, one entry per tool.
    private static func filaments(_ stats: GcodeStats) -> [ModelFilament] {
        guard let types = stats.filamentType, !types.isEmpty else { return [] }
        return types.split(separator: ";", omittingEmptySubsequences: false).enumerated().map { i, type in
            let colour = stats.filamentColors.indices.contains(i) ? stats.filamentColors[i] : nil
            return ModelFilament(
                index: i,
                type: type.trimmingCharacters(in: CharacterSet(charactersIn: " \"")),
                colorHex: MultiColourMapping.normalizeHex(colour) ?? "",
                used: stats.usedTools?.contains(i) ?? true
            )
        }
    }

    private static func isLoaded(_ spool: FileSpool, in trays: [LoadedTray]) -> Bool {
        trays.contains {
            $0.canvasId == spool.canvasId && $0.trayId == spool.trayId
                && MultiColourMapping.typesCompatible(spool.type, $0.type) && sameColour(spool.colorHex, $0.colorHex)
        }
    }

    /// A colour that either side doesn't know is no reason to ask.
    private static func sameColour(_ a: String?, _ b: String?) -> Bool {
        guard let one = MultiColourMapping.normalizeHex(a), let other = MultiColourMapping.normalizeHex(b) else { return true }
        return one == other
    }
}
