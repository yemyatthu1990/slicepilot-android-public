//
//  GcodeSafetyValidator.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/GcodeSafetyValidator.kt`.
//  Validates parsed G-code geometry and thermal commands against the target printer's build volume
//  and safe temperature limits before printing.
//

import Foundation

public enum SafetySeverity: String, Hashable, Sendable {
    case warning
    case critical
}

public struct GcodeSafetyWarning: Hashable, Sendable, Identifiable {
    public let id: String
    public let severity: SafetySeverity
    public let title: String
    public let detail: String

    public init(id: String, severity: SafetySeverity, title: String, detail: String) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

public struct GcodeSafetyMetrics: Hashable, Sendable {
    public let maxNozzleTemp: Float?
    public let minPositiveNozzleTemp: Float?
    public let maxBedTemp: Float?
    public let hasHeatingCommand: Bool
    public let hasStartMacro: Bool
    public let malformedCoordCount: Int

    public init(
        maxNozzleTemp: Float? = nil,
        minPositiveNozzleTemp: Float? = nil,
        maxBedTemp: Float? = nil,
        hasHeatingCommand: Bool = false,
        hasStartMacro: Bool = false,
        malformedCoordCount: Int = 0
    ) {
        self.maxNozzleTemp = maxNozzleTemp
        self.minPositiveNozzleTemp = minPositiveNozzleTemp
        self.maxBedTemp = maxBedTemp
        self.hasHeatingCommand = hasHeatingCommand
        self.hasStartMacro = hasStartMacro
        self.malformedCoordCount = malformedCoordCount
    }
}

public enum GcodeSafetyValidator {
    public static let maxSafeNozzleC: Float = 320
    public static let minSafeNozzleC: Float = 150
    public static let maxSafeBedC: Float = 120
    public static let boundsMarginMm: Float = 2.0

    public static func validate(
        toolpath: GcodeToolpath,
        plateWidth: Float,
        plateDepth: Float,
        plateHeight: Float
    ) -> [GcodeSafetyWarning] {
        var out: [GcodeSafetyWarning] = []
        let m = toolpath.safety

        if toolpath.layers.isEmpty {
            out.append(GcodeSafetyWarning(
                id: "empty_layers",
                severity: .critical,
                title: "No extruded layers found",
                detail: "This G-code contains no printable extrusion moves."
            ))
            return out
        }

        if plateWidth > 0 && plateDepth > 0 {
            if toolpath.minX < -boundsMarginMm || toolpath.maxX > plateWidth + boundsMarginMm {
                out.append(GcodeSafetyWarning(
                    id: "bounds_x",
                    severity: .critical,
                    title: "Exceeds build plate (X)",
                    detail: "X \(Int(toolpath.minX.rounded()))..\(Int(toolpath.maxX.rounded())) mm (bed 0..\(Int(plateWidth)))"
                ))
            }
            if toolpath.minY < -boundsMarginMm || toolpath.maxY > plateDepth + boundsMarginMm {
                out.append(GcodeSafetyWarning(
                    id: "bounds_y",
                    severity: .critical,
                    title: "Exceeds build plate (Y)",
                    detail: "Y \(Int(toolpath.minY.rounded()))..\(Int(toolpath.maxY.rounded())) mm (bed 0..\(Int(plateDepth)))"
                ))
            }
        }
        if plateHeight > 0 && toolpath.maxZ > plateHeight + boundsMarginMm {
            out.append(GcodeSafetyWarning(
                id: "bounds_z",
                severity: .critical,
                title: "Exceeds build height (Z)",
                detail: "Max Z \(String(format: "%.1f", toolpath.maxZ)) mm (limit \(Int(plateHeight)) mm)"
            ))
        }

        if let maxNoz = m.maxNozzleTemp, maxNoz > maxSafeNozzleC {
            out.append(GcodeSafetyWarning(
                id: "nozzle_high",
                severity: .critical,
                title: "Nozzle temperature very high",
                detail: "Target \(Int(maxNoz.rounded()))°C exceeds safe limit (\(Int(maxSafeNozzleC))°C)."
            ))
        }
        if let minNoz = m.minPositiveNozzleTemp, minNoz < minSafeNozzleC, (m.maxNozzleTemp ?? 0) < minSafeNozzleC {
            out.append(GcodeSafetyWarning(
                id: "nozzle_low",
                severity: .warning,
                title: "Low nozzle temperature",
                detail: "Nozzle target \(Int(minNoz.rounded()))°C may be too cold to extrude."
            ))
        }
        if !m.hasHeatingCommand && !m.hasStartMacro {
            out.append(GcodeSafetyWarning(
                id: "no_heating",
                severity: .warning,
                title: "No nozzle heating command",
                detail: "No M104/M109 or PRINT_START macro found — verify hotend heating before printing."
            ))
        }
        if let maxBed = m.maxBedTemp, maxBed > maxSafeBedC {
            out.append(GcodeSafetyWarning(
                id: "bed_high",
                severity: .critical,
                title: "Bed temperature very high",
                detail: "Bed target \(Int(maxBed.rounded()))°C exceeds safe limit (\(Int(maxSafeBedC))°C)."
            ))
        }
        if m.malformedCoordCount > 0 {
            out.append(GcodeSafetyWarning(
                id: "malformed_coords",
                severity: .critical,
                title: "Malformed G-code coordinates",
                detail: "Found \(m.malformedCoordCount) invalid/NaN movement coordinates."
            ))
        }
        return out
    }
}
