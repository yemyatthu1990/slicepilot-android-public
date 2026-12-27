//
//  ProjectSettings.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/ProjectSettings.kt`.
//  Reads embedded slicer settings from `Metadata/project_settings.config` inside a `.3mf` archive.
//

import Foundation

public struct ProjectPrintSettings: Hashable, Sendable {
    public let supportEnabled: Bool?
    public let supportStyle: String?
    public let layerHeight: Float?
    public let wallLoops: Int?
    public let topShellLayers: Int?
    public let bottomShellLayers: Int?
    public let infillDensity: Int?
    public let infillPattern: String?
    public let adhesion: String?
    public let bedType: String?
    public let brimWidth: Float?
    public let seamPosition: String?
    public let ironing: Bool?
    public let supportOnPlateOnly: Bool?
    public let supportThresholdAngle: Int?
    public let supportZDistance: Float?
    public let wallSpeed: Int?
    public let infillSpeed: Int?
    public let travelSpeed: Int?
    public let nozzleDiameter: Float?

    /// The file's layer height, unless it was chosen for another nozzle: the slicer leaves it out then, too (SlicePilotFileNozzle).
    public func layerHeight(for nozzle: Float) -> Float? {
        guard let layerHeight, layerHeight > 0, LayerHeights.fits(layerHeight, nozzle: nozzle) else { return nil }
        if let nozzleDiameter, abs(nozzleDiameter - nozzle) > 0.05 { return nil }
        return layerHeight
    }
}

public enum ProjectSettingsReader {
    private static let projectConfig = "Metadata/project_settings.config"

    public static func read(url: URL) -> ProjectPrintSettings? {
        guard url.pathExtension.lowercased() == "3mf",
              let zip = ZipArchiveReader(url: url),
              let entry = zip.entry(named: projectConfig),
              let raw = zip.extract(entry),
              let json = String(data: ZipArchiveReader.stripUtf8Bom(raw), encoding: .utf8)
        else { return nil }
        return parse(json)
    }

    public static func parse(_ json: String) -> ProjectPrintSettings? {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }

        func str(_ keys: String...) -> String? {
            for key in keys {
                guard let val = obj[key], !(val is NSNull) else { continue }
                let s: String
                if let strVal = val as? String { s = strVal }
                else if let numVal = val as? NSNumber { s = numVal.stringValue }
                else if let arr = val as? [Any], let first = arr.first { s = "\(first)" }
                else { continue }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != "null" { return trimmed }
            }
            return nil
        }

        func bool(_ keys: String...) -> Bool? {
            for key in keys {
                guard let s = str(key) else { continue }
                switch s.lowercased() {
                case "1", "true", "yes", "on": return true
                case "0", "false", "no", "off": return false
                default:
                    if let n = Int(s) { return n != 0 }
                }
            }
            return nil
        }

        func float(_ keys: String...) -> Float? {
            for key in keys {
                guard let s = str(key) else { continue }
                let cleaned = s
                    .replacingOccurrences(of: "%", with: "")
                    .replacingOccurrences(of: "mm", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let v = Float(cleaned), v.isFinite { return v }
            }
            return nil
        }

        func int(_ keys: String...) -> Int? {
            for key in keys {
                if let f = float(key) { return f.wholeNumber }
            }
            return nil
        }

        let supportType = str("support_type") ?? ""
        let supportStyleRaw = str("support_style") ?? ""
        let style: String? = {
            if supportType.localizedCaseInsensitiveContains("tree")
                || supportStyleRaw.localizedCaseInsensitiveContains("organic")
                || supportStyleRaw.localizedCaseInsensitiveContains("tree") {
                return "trees"
            }
            if supportStyleRaw.localizedCaseInsensitiveContains("snug") { return "snug" }
            if !supportType.isEmpty || !supportStyleRaw.isEmpty { return "grid" }
            return nil
        }()

        let adhesion: String? = {
            let raft = int("raft_layers")
            let brimType = str("brim_type")?.lowercased()
            let brim = float("brim_width")
            let skirtHeight = int("skirt_height")
            let skirtLoops = int("skirt_loops")
            let explicitBrim: Bool = {
                switch brimType {
                case "no_brim", "auto_brim": return false
                case "painted": return true
                case "outer_only", "inner_only", "outer_and_inner", "brim_ears":
                    return brim == nil || (brim ?? 0) > 0
                default:
                    return (brim ?? 0) > 0
                }
            }()
            let skirtActive: Bool = {
                if let loops = skirtLoops {
                    return loops > 0 && (skirtHeight == nil || (skirtHeight ?? 0) > 0)
                }
                return (skirtHeight ?? 0) > 0
            }()
            if let r = raft, r > 0 { return "raft" }
            if explicitBrim { return "brim" }
            if skirtActive { return "skirt" }
            if brimType == "auto_brim" { return "auto" }
            if brimType == "no_brim" { return "none" }
            if raft == 0 && brim == 0 && !skirtActive && (skirtLoops == 0 || skirtHeight == 0) {
                return "none"
            }
            return nil
        }()

        // One for each nozzle of the printer. As in the slicer the smallest one counts.
        let nozzles = (obj["nozzle_diameter"] as? [Any])?.map { "\($0)" }
            ?? str("nozzle_diameter")?.components(separatedBy: ",") ?? []

        let validSeams: Set<String> = ["aligned", "aligned_back", "nearest", "back", "random"]
        let rawSeam = str("seam_position")?.lowercased()
        let seam: String? = rawSeam.flatMap { validSeams.contains($0) ? $0 : nil }

        return ProjectPrintSettings(
            supportEnabled: bool("enable_support"),
            supportStyle: style,
            layerHeight: float("layer_height"),
            wallLoops: int("wall_loops"),
            topShellLayers: int("top_shell_layers"),
            bottomShellLayers: int("bottom_shell_layers"),
            infillDensity: int("sparse_infill_density", "infill_density"),
            infillPattern: str("sparse_infill_pattern", "infill_pattern"),
            adhesion: adhesion,
            bedType: str("curr_bed_type"),
            brimWidth: float("brim_width"),
            seamPosition: seam,
            ironing: str("ironing_type").map { $0 != "no ironing" },
            supportOnPlateOnly: bool("support_on_build_plate_only"),
            supportThresholdAngle: int("support_threshold_angle"),
            supportZDistance: float("support_top_z_distance"),
            wallSpeed: int("outer_wall_speed", "inner_wall_speed"),
            infillSpeed: int("sparse_infill_speed"),
            travelSpeed: int("travel_speed"),
            nozzleDiameter: nozzles.compactMap { Float($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { $0.isFinite && $0 > 0.05 }.min()
        )
    }
}
