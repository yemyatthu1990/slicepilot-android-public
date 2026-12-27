//
//  GcodeStats.swift
//
//  Port of `GcodeStats` and `GcodePreviewParser.parseStats` from
//  `android/app/src/main/java/world/yemyat/slicepilot/model/GcodePreview.kt`.
//

import Foundation

public struct GcodeStats: Hashable, Sendable {
    public let estimatedSeconds: Int?
    public let filamentMm: Float?
    public let filamentGrams: Float?
    public let layerCount: Int?
    public let filamentType: String?
    public let filamentColor: String?
    public let filamentColors: [String]
    public let nozzleDiameter: Float?
    /// Whether the supports print with the file's second filament; nil when it doesn't say.
    public let supportsUseTool1: Bool?
    /// The tools that really print. A file lists every filament of its project, also those that only
    /// another plate uses; nil when it doesn't say.
    public let usedTools: Set<Int>?
    public let fileSizeBytes: Int64

    public init(
        estimatedSeconds: Int? = nil,
        filamentMm: Float? = nil,
        filamentGrams: Float? = nil,
        layerCount: Int? = nil,
        filamentType: String? = nil,
        filamentColor: String? = nil,
        filamentColors: [String] = [],
        nozzleDiameter: Float? = nil,
        supportsUseTool1: Bool? = nil,
        usedTools: Set<Int>? = nil,
        fileSizeBytes: Int64 = 0
    ) {
        self.estimatedSeconds = estimatedSeconds
        self.filamentMm = filamentMm
        self.filamentGrams = filamentGrams
        self.layerCount = layerCount
        self.filamentType = filamentType
        self.filamentColor = filamentColor
        self.filamentColors = filamentColors
        self.nozzleDiameter = nozzleDiameter
        self.supportsUseTool1 = supportsUseTool1
        self.usedTools = usedTools
        self.fileSizeBytes = fileSizeBytes
    }

    /// Filaments the file was sliced with (`filament_type = PLA;PETG` is two); nil when it doesn't say.
    public var filamentCount: Int? {
        filamentType?.split(separator: ";", omittingEmptySubsequences: false).count
    }

    public var estimatedTimeLabel: String? {
        guard let s = estimatedSeconds, s > 0 else { return nil }
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(localized: "\(h)h \(m)m \(sec)s") }
        if m > 0 { return String(localized: "\(m)m \(sec)s") }
        return String(localized: "\(sec)s")
    }
}

public enum GcodeStatsParser {
    /// Parses ElegooSlicer / OrcaSlicer / PrusaSlicer comment metadata from a sliced G-code file.
    public static func parse(url: URL) -> GcodeStats {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard let lines = GcodeLines(url: url) else {
            return GcodeStats(fileSizeBytes: size)
        }

        var est: Int?
        var mm: Float?
        var grams: Float?
        var layers: Int?
        var countedLayers = 0
        var ftype: String?
        var fcolor: String?
        var fcolors: [String] = []
        var nozzle: Float?
        var supportsUseTool1: Bool?
        var usedTools: Set<Int>?

        lines.forEach { raw in
            guard raw.hasPrefix(";") else { return }
            let line = raw.drop(while: { $0 == ";" || $0 == " " })
            if line.hasPrefix("LAYER_CHANGE") {
                countedLayers += 1
            } else if line.hasPrefix("LAYER_COUNT:") {
                let val = line.dropFirst("LAYER_COUNT:".count).trimmingCharacters(in: .whitespaces)
                if let n = Int(val) { layers = n }
            } else if line.hasPrefix("total layer number:"), layers == nil {
                let val = line.dropFirst("total layer number:".count).trimmingCharacters(in: .whitespaces)
                if let n = Int(val) { layers = n }
            } else if line.hasPrefix("estimated printing time") {
                if let eq = line.firstIndex(of: "=") {
                    let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if let secs = parseTimeLabel(val) { est = secs }
                }
            } else if line.hasPrefix("model printing time:"), est == nil {
                let str = String(line)
                let tail: String
                if let r = str.range(of: "total estimated time:") {
                    tail = String(str[r.upperBound...])
                } else {
                    tail = String(str.dropFirst("model printing time:".count))
                }
                let beforeSemi = tail.split(separator: ";").first.map(String.init) ?? tail
                if let secs = parseTimeLabel(beforeSemi.trimmingCharacters(in: .whitespaces)) { est = secs }
            } else if line.hasPrefix("filament used [mm]") {
                if let eq = line.firstIndex(of: "=") {
                    let used = String(line[line.index(after: eq)...])
                    mm = parseFloatSum(used)
                    usedTools = parseUsedTools(used)
                }
            } else if line.hasPrefix("total filament used [g]") {
                if let eq = line.firstIndex(of: "=") {
                    grams = parseFloatSum(String(line[line.index(after: eq)...]))
                }
            } else if line.hasPrefix("filament used [g]"), grams == nil {
                if let eq = line.firstIndex(of: "=") {
                    grams = parseFloatSum(String(line[line.index(after: eq)...]))
                }
            } else if line.hasPrefix("filament_type") {
                if let eq = line.firstIndex(of: "=") {
                    ftype = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                }
            } else if line.hasPrefix("filament_colour"),
                      line.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == "filament_colour" {
                // Exact key: `filament_colour_type = 1;1` follows in the config footer.
                if let eq = line.firstIndex(of: "=") {
                    let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty {
                        fcolor = val
                        fcolors = val
                            .split(whereSeparator: { $0 == ";" || $0 == "|" || $0 == "," })
                            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
                            .filter { !$0.isEmpty }
                    }
                }
            } else if line.hasPrefix("nozzle_diameter") {
                if let eq = line.firstIndex(of: "=") {
                    let val = line[line.index(after: eq)...]
                        .trimmingCharacters(in: .whitespaces)
                        .split(whereSeparator: { $0 == "," || $0 == ";" })
                        .first
                        .map(String.init) ?? ""
                    nozzle = Float(val)
                }
            } else if line.hasPrefix("support_filament =") || line.hasPrefix("support_interface_filament =") {
                supportsUseTool1 = supportsUseTool1 == true || line.hasSuffix("= 2")
            }
        }

        let finalLayers = layers ?? (countedLayers > 0 ? countedLayers : nil)
        return GcodeStats(
            estimatedSeconds: est,
            filamentMm: mm,
            filamentGrams: grams,
            layerCount: finalLayers,
            filamentType: ftype,
            filamentColor: fcolor,
            filamentColors: fcolors,
            nozzleDiameter: nozzle,
            supportsUseTool1: supportsUseTool1,
            usedTools: usedTools,
            fileSizeBytes: size
        )
    }

    /// `138.63, 0.00, 196.01` is one length per filament: tools 0 and 2 print.
    private static func parseUsedTools(_ raw: String) -> Set<Int>? {
        let lengths = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == ";" || $0 == "|" })
        let used = lengths.indices.filter { (Float(lengths[$0].trimmingCharacters(in: .whitespaces)) ?? 0) > 0 }
        return used.isEmpty ? nil : Set(used)
    }

    private static func parseFloatSum(_ raw: String) -> Float? {
        let vals = raw
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "|" })
            .compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
        return vals.isEmpty ? nil : vals.reduce(0, +)
    }

    static func parseTimeLabel(_ s: String) -> Int? {
        var total = 0
        var num = ""
        for ch in s {
            if ch.isNumber {
                num.append(ch)
            } else if !num.isEmpty {
                guard let v = Int32(num).map(Int.init) else { return nil }
                switch ch {
                case "d": total += v * 86400
                case "h": total += v * 3600
                case "m": total += v * 60
                case "s": total += v
                default: break
                }
                num = ""
            }
        }
        return total > 0 ? total : nil
    }
}
