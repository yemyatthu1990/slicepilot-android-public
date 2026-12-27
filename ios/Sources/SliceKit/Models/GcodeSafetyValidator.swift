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
        plateHeight: Float,
        plateOriginX: Float = 0,
        plateOriginY: Float = 0
    ) -> [GcodeSafetyWarning] {
        var out: [GcodeSafetyWarning] = []
        let m = toolpath.safety

        if toolpath.layers.isEmpty {
            out.append(GcodeSafetyWarning(
                id: "empty_layers",
                severity: .critical,
                title: String(localized: "No extruded layers found"),
                detail: String(localized: "This G-code contains no printable extrusion moves.")
            ))
            return out
        }

        if plateWidth > 0 && plateDepth > 0 {
            let minX = toolpath.minX - plateOriginX
            let maxX = toolpath.maxX - plateOriginX
            let minY = toolpath.minY - plateOriginY
            let maxY = toolpath.maxY - plateOriginY
            if minX < -boundsMarginMm || maxX > plateWidth + boundsMarginMm {
                out.append(GcodeSafetyWarning(
                    id: "bounds_x",
                    severity: .critical,
                    title: String(localized: "Exceeds build plate (X)"),
                    detail: String(localized: "X \(minX.rounded().wholeNumber)..\(maxX.rounded().wholeNumber) mm (bed 0..\(Int(plateWidth)))")
                ))
            }
            if minY < -boundsMarginMm || maxY > plateDepth + boundsMarginMm {
                out.append(GcodeSafetyWarning(
                    id: "bounds_y",
                    severity: .critical,
                    title: String(localized: "Exceeds build plate (Y)"),
                    detail: String(localized: "Y \(minY.rounded().wholeNumber)..\(maxY.rounded().wholeNumber) mm (bed 0..\(Int(plateDepth)))")
                ))
            }
        }
        if plateHeight > 0 && toolpath.maxZ > plateHeight + boundsMarginMm {
            out.append(GcodeSafetyWarning(
                id: "bounds_z",
                severity: .critical,
                title: String(localized: "Exceeds build height (Z)"),
                detail: String(localized: "Max Z \(displayDecimal(toolpath.maxZ, digits: 1)) mm (limit \(Int(plateHeight)) mm)")
            ))
        }

        if let maxNoz = m.maxNozzleTemp, maxNoz > maxSafeNozzleC {
            out.append(GcodeSafetyWarning(
                id: "nozzle_high",
                severity: .critical,
                title: String(localized: "Nozzle temperature very high"),
                detail: String(localized: "Target \(maxNoz.rounded().wholeNumber)°C exceeds safe limit (\(Int(maxSafeNozzleC))°C).")
            ))
        }
        if let minNoz = m.minPositiveNozzleTemp, minNoz < minSafeNozzleC, (m.maxNozzleTemp ?? 0) < minSafeNozzleC {
            out.append(GcodeSafetyWarning(
                id: "nozzle_low",
                severity: .warning,
                title: String(localized: "Low nozzle temperature"),
                detail: String(localized: "Nozzle target \(minNoz.rounded().wholeNumber)°C may be too cold to extrude.")
            ))
        }
        if !m.hasHeatingCommand && !m.hasStartMacro {
            out.append(GcodeSafetyWarning(
                id: "no_heating",
                severity: .warning,
                title: String(localized: "No nozzle heating command"),
                detail: String(localized: "No M104/M109 or PRINT_START macro found — verify hotend heating before printing.")
            ))
        }
        if let maxBed = m.maxBedTemp, maxBed > maxSafeBedC {
            out.append(GcodeSafetyWarning(
                id: "bed_high",
                severity: .critical,
                title: String(localized: "Bed temperature very high"),
                detail: String(localized: "Bed target \(maxBed.rounded().wholeNumber)°C exceeds safe limit (\(Int(maxSafeBedC))°C).")
            ))
        }
        if m.malformedCoordCount > 0 {
            out.append(GcodeSafetyWarning(
                id: "malformed_coords",
                severity: .critical,
                title: String(localized: "Malformed G-code coordinates"),
                detail: String(localized: "Found \(m.malformedCoordCount) invalid/NaN movement coordinates.")
            ))
        }
        return out
    }
}
