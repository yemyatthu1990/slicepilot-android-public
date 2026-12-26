import Foundation
import SliceKit

/// What to tell the user about models that went to the plate: one message for all that were picked together,
/// because the next message takes the place of the last (`PlateFiles.kt PlateReport`).
struct PlateReport {
    /// How many were to join the plate.
    var asked = 0
    var notAdded: [String] = []
    var tooManyParts: [String] = []
    var noRoom: [String] = []

    /// Nil when all of them made it.
    var message: String? {
        guard asked > 1 else {
            if let name = notAdded.first { return String(localized: "Couldn't add \(name). The plate is unchanged.") }
            if !tooManyParts.isEmpty {
                return String(localized: "A plate holds \(PartCopies.maxParts) parts at most. Nothing was added.")
            }
            return noRoom.first.map { String(localized: "\($0) doesn't fit next to the rest, so it's skipped for now") }
        }
        var lines: [String] = []
        let refused = notAdded + tooManyParts
        if !refused.isEmpty { lines.append(String(localized: "Couldn't add: \(Self.shortList(refused))")) }
        if !noRoom.isEmpty { lines.append(String(localized: "No room on the plate, skipped for now: \(Self.shortList(noRoom))")) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// "a.stl, b.stl, c.stl +4"
    private static func shortList(_ names: [String]) -> String {
        let shown = 3
        return names.prefix(shown).joined(separator: ", ") + (names.count > shown ? " +\(names.count - shown)" : "")
    }
}
