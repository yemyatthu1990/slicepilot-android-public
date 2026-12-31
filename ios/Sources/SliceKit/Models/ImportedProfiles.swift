import Foundation

/// The OrcaSlicer profiles the user added, next to the ones the app comes with (`ImportedProfiles.kt`).
public enum ImportedProfiles {
    public enum Kind: String, Sendable, CaseIterable {
        case printer, filament, process
    }

    public struct Item: Sendable, Hashable, Identifiable {
        public let kind: Kind
        public let name: String
        public var id: String { "\(kind.rawValue):\(name)" }
    }

    public enum Reason: String, Sendable {
        case builtIn = "builtin"
        case missingParent = "missing_parent"
        case unsupported
        case unreadable
    }

    public struct Skipped: Sendable, Equatable {
        public let name: String
        public let reason: Reason
        /// For `.missingParent`, the profile this one builds on.
        public let parent: String

        public init(name: String, reason: Reason, parent: String = "") {
            self.name = name
            self.reason = reason
            self.parent = parent
        }
    }

    public struct ImportResult: Sendable, Equatable {
        public var imported: [Item] = []
        public var skipped: [Skipped] = []
    }

    private static func object(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    /// The names in `SliceEngine.importedPresets()`, printers first.
    public static func items(fromJSON json: String) -> [Item] {
        let root = object(json)
        return Kind.allCases.flatMap { kind in
            (root[kind.rawValue] as? [String] ?? [])
                .sorted { $0.lowercased() < $1.lowercased() }
                .map { Item(kind: kind, name: $0) }
        }
    }

    /// Each imported printer in the form of a bundled machine profile, by name.
    public static func machines(fromJSON json: String) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for machine in object(json)["machines"] as? [[String: Any]] ?? [] {
            if let name = machine["name"] as? String { out[name] = machine }
        }
        return out
    }

    /// Reads what `SliceEngine.importPresets(_:)` answered.
    public static func result(fromJSON json: String) -> ImportResult {
        let root = object(json)
        return ImportResult(
            imported: (root["imported"] as? [[String: String]] ?? []).compactMap { item in
                guard let kind = item["type"].flatMap(Kind.init), let name = item["name"] else { return nil }
                return Item(kind: kind, name: name)
            },
            skipped: (root["skipped"] as? [[String: String]] ?? []).map { item in
                Skipped(
                    name: item["name"] ?? "",
                    reason: item["reason"].flatMap(Reason.init) ?? .unreadable,
                    parent: item["detail"] ?? ""
                )
            }
        )
    }
}
