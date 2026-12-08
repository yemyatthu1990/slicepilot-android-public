//
//  GcodeToolpath.swift
//
//  Port of the upgraded toolpath geometry parser from
//  `android/app/src/main/java/world/yemyat/slicepilot/model/GcodePreview.kt` (v1.14.0).
//  Parses sliced G-code files into per-layer 3D extruded segments + travel moves tagged by
//  detailed feature type, tool index, and feedrate speed, plus safety metrics in a single pass.
//

import Foundation

public enum GcodePart: UInt8, Hashable, Sendable, CaseIterable {
    case outerWall
    case innerWall
    case infill
    case topShell
    case bottomShell
    case overhang
    case bridge
    case support
    case supportInterface
    case brim
    case other

    public var label: String {
        switch self {
        case .outerWall: return "Outer wall"
        case .innerWall: return "Inner wall"
        case .infill: return "Infill"
        case .topShell: return "Top"
        case .bottomShell: return "Bottom"
        case .overhang: return "Overhang"
        case .bridge: return "Bridge"
        case .support: return "Support"
        case .supportInterface: return "Interface"
        case .brim: return "Brim"
        case .other: return "Other"
        }
    }
}

public enum GcodeColorMode: String, Hashable, Sendable, CaseIterable {
    case filament = "Filament"
    case lineType = "Type"
    case speed = "Speed"
}

public struct GcodeSegment: Hashable, Sendable {
    public let x0: Float
    public let y0: Float
    public let z0: Float
    public let x1: Float
    public let y1: Float
    public let z1: Float
    public let part: GcodePart
    public let tool: UInt8
    public let speedMmS: Float

    public init(
        x0: Float, y0: Float, z0: Float,
        x1: Float, y1: Float, z1: Float,
        part: GcodePart,
        tool: UInt8 = 0,
        speedMmS: Float = 0
    ) {
        self.x0 = x0
        self.y0 = y0
        self.z0 = z0
        self.x1 = x1
        self.y1 = y1
        self.z1 = z1
        self.part = part
        self.tool = tool
        self.speedMmS = speedMmS
    }
}

public struct GcodeTravelSegment: Hashable, Sendable {
    public let x0: Float
    public let y0: Float
    public let z0: Float
    public let x1: Float
    public let y1: Float
    public let z1: Float

    public init(x0: Float, y0: Float, z0: Float, x1: Float, y1: Float, z1: Float) {
        self.x0 = x0
        self.y0 = y0
        self.z0 = z0
        self.x1 = x1
        self.y1 = y1
        self.z1 = z1
    }
}

public struct GcodeLayerToolpath: Hashable, Sendable {
    public let index: Int
    public let z: Float
    public let segments: [GcodeSegment]
    public let travelSegments: [GcodeTravelSegment]

    public init(index: Int, z: Float, segments: [GcodeSegment], travelSegments: [GcodeTravelSegment] = []) {
        self.index = index
        self.z = z
        self.segments = segments
        self.travelSegments = travelSegments
    }
}

public struct GcodeToolpath: Hashable, Sendable {
    public let layers: [GcodeLayerToolpath]
    public let minX: Float
    public let minY: Float
    public let maxX: Float
    public let maxY: Float
    public let maxZ: Float
    public let filamentColors: [String]
    public let minSpeedMmS: Float
    public let maxSpeedMmS: Float
    public let presentParts: Set<GcodePart>
    public let safety: GcodeSafetyMetrics

    public var centerX: Float { (minX + maxX) / 2 }
    public var centerY: Float { (minY + maxY) / 2 }
    public var centerZ: Float { maxZ / 2 }
    public var maxRadius: Float {
        let hx = (maxX - minX) / 2
        let hy = (maxY - minY) / 2
        let hz = maxZ / 2
        return max(1, (hx * hx + hy * hy + hz * hz).squareRoot())
    }

    public init(
        layers: [GcodeLayerToolpath],
        minX: Float, minY: Float,
        maxX: Float, maxY: Float,
        maxZ: Float,
        filamentColors: [String] = [],
        minSpeedMmS: Float = 20,
        maxSpeedMmS: Float = 200,
        presentParts: Set<GcodePart> = [],
        safety: GcodeSafetyMetrics = GcodeSafetyMetrics()
    ) {
        self.layers = layers
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
        self.maxZ = maxZ
        self.filamentColors = filamentColors
        self.minSpeedMmS = minSpeedMmS
        self.maxSpeedMmS = maxSpeedMmS
        self.presentParts = presentParts
        self.safety = safety
    }
}

public enum GcodeToolpathParser {
    private static let maxTotalSegments = 300_000
    private static let maxTravelPerLayer = 600

    /// Parses a sliced `.gcode` file into per-layer 3D extruded segments, travel moves,
    /// feedrate speed ranges, present feature types, and thermal/bounds safety metrics.
    public static func parse(url: URL) -> GcodeToolpath {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return GcodeToolpath(layers: [], minX: 0, minY: 0, maxX: 0, maxY: 0, maxZ: 0)
        }

        let byteCount = text.utf8.count
        let minSegLenSq: Float = byteCount > 10_000_000 ? 1.2 : (byteCount > 4_000_000 ? 0.45 : (byteCount > 1_500_000 ? 0.16 : 0.04))
        let dropInfill = byteCount > 6_000_000
        let outerWallsOnly = byteCount > 16_000_000

        var x: Float = 0
        var y: Float = 0
        var z: Float = 0
        var e: Float = 0
        var feedMmS: Float = 60
        var layerZ: Float = 0
        var relativePos = false
        var relativeExt = false
        var currentPart: GcodePart = .outerWall
        var currentTool: UInt8 = 0
        var filamentColors: [String] = []

        var layers: [GcodeLayerToolpath] = []
        var curSegments: [GcodeSegment] = []
        var curTravels: [GcodeTravelSegment] = []
        var totalSegments = 0
        var inCustomStartEnd = false

        var minX = Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude
        var maxZ: Float = 0

        var minSpeed = Float.greatestFiniteMagnitude
        var maxSpeed: Float = 0
        var presentParts: Set<GcodePart> = []

        // Safety metrics
        var maxNozzleTemp: Float?
        var minPositiveNozzleTemp: Float?
        var maxBedTemp: Float?
        var hasHeatingCommand = false
        var hasStartMacro = false
        var malformedCoordCount = 0

        var penDown = false
        var penX: Float = 0
        var penY: Float = 0
        var penZ: Float = 0
        var hasPositioned = false

        func flushLayer() {
            penDown = false
            guard !curSegments.isEmpty else {
                curTravels.removeAll(keepingCapacity: true)
                return
            }
            layers.append(GcodeLayerToolpath(
                index: layers.count + 1,
                z: layerZ,
                segments: curSegments,
                travelSegments: curTravels
            ))
            curSegments.removeAll(keepingCapacity: true)
            curTravels.removeAll(keepingCapacity: true)
        }

        func addSegment(x0: Float, y0: Float, z0: Float, x1: Float, y1: Float, z1: Float) {
            // Track exact bounds even if LOD drops dense infill so safety validation is always truthful.
            if x0 < minX { minX = x0 }; if x1 < minX { minX = x1 }
            if y0 < minY { minY = y0 }; if y1 < minY { minY = y1 }
            if x0 > maxX { maxX = x0 }; if x1 > maxX { maxX = x1 }
            if y0 > maxY { maxY = y0 }; if y1 > maxY { maxY = y1 }
            if z1 > maxZ { maxZ = z1 }

            if dropInfill && currentPart == .infill { penDown = false; return }
            if outerWallsOnly && currentPart == .innerWall { penDown = false; return }
            if !penDown || abs(x0 - penX) > 0.05 || abs(y0 - penY) > 0.05 || abs(z0 - penZ) > 0.05 {
                penX = x0; penY = y0; penZ = z0; penDown = true
            }
            let dx = x1 - penX
            let dy = y1 - penY
            let dz = z1 - penZ
            let adaptiveMinLenSq: Float = totalSegments > 220_000 ? max(minSegLenSq, 1.8) : minSegLenSq
            if dx * dx + dy * dy + dz * dz < adaptiveMinLenSq { return }
            // Keep upper layers visible by skipping only infill/innerWall near the cap instead of stopping all layers.
            if totalSegments >= maxTotalSegments && (currentPart == .infill || currentPart == .innerWall) {
                return
            }
            let clampedSpeed = feedMmS.isFinite && feedMmS > 0 ? feedMmS : 60
            curSegments.append(
                GcodeSegment(
                    x0: penX, y0: penY, z0: penZ,
                    x1: x1, y1: y1, z1: z1,
                    part: currentPart,
                    tool: currentTool,
                    speedMmS: clampedSpeed
                )
            )
            presentParts.insert(currentPart)
            if clampedSpeed < minSpeed { minSpeed = clampedSpeed }
            if clampedSpeed > maxSpeed { maxSpeed = clampedSpeed }
            penX = x1; penY = y1; penZ = z1
            totalSegments += 1
        }

        func addTravel(x0: Float, y0: Float, z0: Float, x1: Float, y1: Float, z1: Float) {
            guard hasPositioned, !inCustomStartEnd, z1 > 0.001, curTravels.count < maxTravelPerLayer else { return }
            let dx = x1 - x0
            let dy = y1 - y0
            let dz = z1 - z0
            if dx * dx + dy * dy + dz * dz < 0.25 { return }
            curTravels.append(GcodeTravelSegment(x0: x0, y0: y0, z0: z0, x1: x1, y1: y1, z1: z1))
        }

        text.enumerateLines { raw, _ in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }

            if trimmed.hasPrefix(";") {
                let comment = trimmed.drop(while: { $0 == ";" || $0 == " " })
                if comment.hasPrefix("LAYER_CHANGE") {
                    inCustomStartEnd = false
                    flushLayer()
                } else if comment.hasPrefix("Z:") {
                    if let val = Float(comment.dropFirst(2).trimmingCharacters(in: .whitespaces)), val.isFinite {
                        layerZ = val
                    }
                } else if comment.hasPrefix("TYPE:") {
                    let kind = comment.dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased()
                    inCustomStartEnd = kind.contains("custom")
                    currentPart = classifyFeature(kind)
                } else if comment.hasPrefix("filament_colour"), filamentColors.isEmpty {
                    if let eq = comment.firstIndex(of: "=") {
                        let rhs = comment[comment.index(after: eq)...]
                        filamentColors = rhs
                            .split(whereSeparator: { $0 == ";" || $0 == "|" || $0 == "," })
                            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
                            .filter { !$0.isEmpty }
                    }
                }
                return
            }

            let cmdStr: Substring
            if let semi = trimmed.firstIndex(of: ";") {
                cmdStr = trimmed[..<semi]
            } else {
                cmdStr = trimmed[...]
            }

            let tokens = cmdStr.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = tokens.first else { return }
            let upperFirst = first.uppercased()

            if upperFirst == "PRINT_START" || upperFirst == "START_PRINT" {
                hasStartMacro = true
                return
            }

            switch upperFirst {
            case "G90":
                relativePos = false
            case "G91":
                relativePos = true
            case "M82":
                relativeExt = false
            case "M83":
                relativeExt = true
            case "M104", "M109":
                for tok in tokens.dropFirst() {
                    if tok.first == "S" || tok.first == "s",
                       let temp = Float(tok.dropFirst()), temp.isFinite, temp > 0 {
                        hasHeatingCommand = true
                        maxNozzleTemp = max(maxNozzleTemp ?? temp, temp)
                        minPositiveNozzleTemp = min(minPositiveNozzleTemp ?? temp, temp)
                    }
                }
            case "M140", "M190":
                for tok in tokens.dropFirst() {
                    if tok.first == "S" || tok.first == "s",
                       let temp = Float(tok.dropFirst()), temp.isFinite, temp > 0 {
                        maxBedTemp = max(maxBedTemp ?? temp, temp)
                    }
                }
            case "G92":
                for tok in tokens.dropFirst() {
                    if (tok.first == "E" || tok.first == "e"), let v = Float(tok.dropFirst()), v.isFinite { e = v }
                }
            case "G0", "G1":
                var nx = x
                var ny = y
                var nz = z
                var ne = e
                var hasE = false
                var movedXY = false
                for tok in tokens.dropFirst() {
                    guard let c = tok.first else { continue }
                    let valStr = tok.dropFirst()
                    guard let v = Float(valStr) else {
                        if "XYZEFxyzef".contains(c) { malformedCoordCount += 1 }
                        continue
                    }
                    guard v.isFinite else {
                        malformedCoordCount += 1
                        continue
                    }
                    switch c {
                    case "X", "x": nx = relativePos ? x + v : v; movedXY = true
                    case "Y", "y": ny = relativePos ? y + v : v; movedXY = true
                    case "Z", "z": nz = relativePos ? z + v : v
                    case "F", "f": if v > 0 { feedMmS = v / 60.0 }
                    case "E", "e":
                        hasE = true
                        ne = relativeExt ? e + v : v
                    default: break
                    }
                }
                let extruded = hasE && (ne > e + 0.00001)
                if extruded && !inCustomStartEnd && nz > 0.001 {
                    if layerZ == 0 || (abs(nz - layerZ) > 0.05 && curSegments.isEmpty) {
                        layerZ = nz
                    }
                    addSegment(x0: x, y0: y, z0: z > 0 ? z : nz, x1: nx, y1: ny, z1: nz)
                    hasPositioned = true
                } else {
                    penDown = false
                    if movedXY {
                        addTravel(x0: x, y0: y, z0: z > 0 ? z : nz, x1: nx, y1: ny, z1: nz)
                    }
                }
                if movedXY { hasPositioned = true }
                x = nx; y = ny; z = nz; e = ne

            case "G2", "G3":
                let cw = (upperFirst == "G2")
                var nx = x
                var ny = y
                var nz = z
                var ni: Float = 0
                var nj: Float = 0
                var ne = e
                var hasE = false
                for tok in tokens.dropFirst() {
                    guard let c = tok.first, let v = Float(tok.dropFirst()), v.isFinite else { continue }
                    switch c {
                    case "X", "x": nx = relativePos ? x + v : v
                    case "Y", "y": ny = relativePos ? y + v : v
                    case "Z", "z": nz = relativePos ? z + v : v
                    case "I", "i": ni = v
                    case "J", "j": nj = v
                    case "F", "f": if v > 0 { feedMmS = v / 60.0 }
                    case "E", "e":
                        hasE = true
                        ne = relativeExt ? e + v : v
                    default: break
                    }
                }
                let extruded = hasE && (ne > e + 0.00001)
                if extruded && !inCustomStartEnd && nz > 0.001 {
                    let cx = x + ni
                    let cy = y + nj
                    let r = hypot(ni, nj)
                    if r > 0.01 {
                        let a0 = atan2(y - cy, x - cx)
                        let a1 = atan2(ny - cy, nx - cx)
                        var sweep = a1 - a0
                        if cw {
                            if sweep >= 0 { sweep -= 2 * .pi }
                        } else {
                            if sweep <= 0 { sweep += 2 * .pi }
                        }
                        let steps = min(24, max(3, Int(ceil(abs(sweep) * r / 0.8))))
                        let startZ: Float = z > 0 ? z : nz
                        var px = x
                        var py = y
                        var pz = startZ
                        for s in 1...steps {
                            let t = Float(s) / Float(steps)
                            let a = a0 + sweep * t
                            let qx = (s == steps) ? nx : (cx + r * cos(a))
                            let qy = (s == steps) ? ny : (cy + r * sin(a))
                            let qz = startZ + (nz - startZ) * t
                            addSegment(x0: px, y0: py, z0: pz, x1: qx, y1: qy, z1: qz)
                            px = qx; py = qy; pz = qz
                        }
                    } else {
                        addSegment(x0: x, y0: y, z0: z > 0 ? z : nz, x1: nx, y1: ny, z1: nz)
                    }
                    hasPositioned = true
                }
                x = nx; y = ny; z = nz; e = ne

            default:
                if upperFirst.hasPrefix("T"), let t = UInt8(upperFirst.dropFirst()) {
                    currentTool = t
                }
            }
        }
        flushLayer()

        let safety = GcodeSafetyMetrics(
            maxNozzleTemp: maxNozzleTemp,
            minPositiveNozzleTemp: minPositiveNozzleTemp,
            maxBedTemp: maxBedTemp,
            hasHeatingCommand: hasHeatingCommand,
            hasStartMacro: hasStartMacro,
            malformedCoordCount: malformedCoordCount
        )
        let resolvedMinSpeed = minSpeed == Float.greatestFiniteMagnitude ? 20 : minSpeed
        let resolvedMaxSpeed = max(resolvedMinSpeed + 1, maxSpeed)

        if minX == Float.greatestFiniteMagnitude {
            return GcodeToolpath(
                layers: layers,
                minX: 0, minY: 0, maxX: 256, maxY: 256, maxZ: max(1, maxZ),
                filamentColors: filamentColors,
                minSpeedMmS: resolvedMinSpeed,
                maxSpeedMmS: resolvedMaxSpeed,
                presentParts: presentParts,
                safety: safety
            )
        }
        return GcodeToolpath(
            layers: layers,
            minX: minX, minY: minY,
            maxX: maxX, maxY: maxY,
            maxZ: max(0.2, maxZ),
            filamentColors: filamentColors,
            minSpeedMmS: resolvedMinSpeed,
            maxSpeedMmS: resolvedMaxSpeed,
            presentParts: presentParts,
            safety: safety
        )
    }

    private static func classifyFeature(_ kind: String) -> GcodePart {
        if kind.contains("overhang") { return .overhang }
        if kind.contains("bridge") { return .bridge }
        if kind.contains("inner wall") || (kind.contains("perimeter") && !kind.contains("external")) {
            return .innerWall
        }
        if kind.contains("outer wall") || kind.contains("external perimeter") || kind.contains("wall") || kind.contains("perimeter") {
            return .outerWall
        }
        if kind.contains("top surface") || kind.contains("top shell") {
            return .topShell
        }
        if kind.contains("bottom surface") || kind.contains("bottom shell") {
            return .bottomShell
        }
        if kind.contains("support interface") {
            return .supportInterface
        }
        if kind.contains("support") {
            return .support
        }
        if kind.contains("skirt") || kind.contains("brim") || kind.contains("prime tower") {
            return .brim
        }
        if kind.contains("infill") {
            return .infill
        }
        return .other
    }
}
