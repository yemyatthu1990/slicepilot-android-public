import Foundation

/// A spool entered by hand for one slot of a printer.
public struct ManualSpool: Codable, Hashable, Sendable {
    public let trayId: Int
    public let material: String
    public let colorHex: String?
    /// What the printer said about the slot at that moment; nil when it said nothing.
    public let reported: String?

    public init(trayId: Int, material: String, colorHex: String?, reported: String?) {
        self.trayId = trayId
        self.material = material
        self.colorHex = colorHex
        self.reported = reported
    }
}

/// Spools entered by hand, laid over what the printer reports (`ManualSpools.kt`).
///
/// The printer repeats its report all the time, so an entry holds until the printer says something
/// else about that slot than it did when the entry was made: then the spool was changed.
public enum ManualSpools {
    private static let slotCount = 4

    /// What the printer says about a slot, in a form two reports can be compared by.
    private static func signature(_ tray: LoadedTray) -> String {
        "\(tray.name)|\(tray.type)|\(tray.colorHex ?? "")".uppercased()
    }

    private static func applies(_ spool: ManualSpool, _ reported: [LoadedTray]) -> Bool {
        if reported.isEmpty { return true }
        return reported.first { $0.trayId == spool.trayId }.map(signature) == spool.reported
    }

    /// `spools` with the one in `trayId` entered or replaced.
    public static func put(
        _ spools: [ManualSpool],
        reported: FilamentInfo?,
        trayId: Int,
        material: String,
        colorHex: String?
    ) -> [ManualSpool] {
        let said = reported?.trays.first { $0.trayId == trayId }.map(signature)
        let entry = ManualSpool(trayId: trayId, material: material, colorHex: colorHex, reported: said)
        return (spools.filter { $0.trayId != trayId } + [entry]).sorted { $0.trayId < $1.trayId }
    }

    /// The printer's report with the entries that still hold.
    public static func merge(_ reported: FilamentInfo?, _ spools: [ManualSpool]) -> FilamentInfo? {
        let before = reported?.trays ?? []
        let valid = spools.filter { applies($0, before) }
        guard !valid.isEmpty else { return reported }
        let active = before.first { $0.name == reported?.name && $0.colorHex == reported?.colorHex }
        var trays = before
        for spool in valid {
            let index = trays.firstIndex { $0.trayId == spool.trayId }
            let tray = LoadedTray(
                trayId: spool.trayId,
                name: spool.material,
                type: spool.material,
                colorHex: spool.colorHex,
                canvasId: index.map { trays[$0].canvasId } ?? 0
            )
            if let index { trays[index] = tray } else { trays.append(tray) }
        }
        trays.sort { ($0.canvasId, $0.trayId) < ($1.canvasId, $1.trayId) }
        let shown = trays.first { $0.trayId == active?.trayId && $0.canvasId == active?.canvasId } ?? trays[0]
        var info = reported ?? FilamentInfo()
        info.present = true
        info.name = shown.name
        info.colorHex = shown.colorHex
        info.trays = trays
        return info
    }

    /// The slots a spool can be entered for: those the printer reports, and all four when it reports
    /// none or leaves out the ones it knows nothing about, as the Snapmaker U1 does.
    public static func slots(reported: [LoadedTray], shown: [LoadedTray], reportsKnownOnly: Bool) -> [Int] {
        let all = reported.isEmpty || reportsKnownOnly ? Array(0 ..< slotCount) : []
        return Set(all + (reported + shown).map(\.trayId)).sorted()
    }
}
