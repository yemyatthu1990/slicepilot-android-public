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
        case .outerWall: return String(localized: "Outer wall")
        case .innerWall: return String(localized: "Inner wall")
        case .infill: return String(localized: "Infill")
        case .topShell: return String(localized: "Top")
        case .bottomShell: return String(localized: "Bottom")
        case .overhang: return String(localized: "Overhang")
        case .bridge: return String(localized: "Bridge")
        case .support: return String(localized: "Support")
        case .supportInterface: return String(localized: "Interface")
        case .brim: return String(localized: "Brim")
        case .other: return String(localized: "Other")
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
    public let width: Float
    public let height: Float

    public init(
        x0: Float, y0: Float, z0: Float,
        x1: Float, y1: Float, z1: Float,
        part: GcodePart,
        tool: UInt8 = 0,
        speedMmS: Float = 0,
        width: Float = 0.45,
        height: Float = 0.20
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
        self.width = width
        self.height = height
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
    /// Extrusion segments kept for the 3D preview. The Metal viewport spends 32 bytes per
    /// segment (an instanced prism), so this is ~48 MB of GPU memory at the cap.
    private static let maxTotalSegments = 1_500_000
    /// Sliced G-code averages 25-35 bytes per extrusion move (24.7 measured on a 7.5 MB Benchy);
    /// the low end keeps the up-front estimate on the safe side.
    private static let bytesPerSegmentEstimate = 24
    private static let maxTravelPerLayer = 800
    /// Written instead of the engine's own `T<colour>` when the file names the printer's slots.
    private static let colourChange = "MANUAL_TOOL_CHANGE T"

    /// Parses a sliced `.gcode` file into per-layer 3D extruded segments (carrying real line
    /// width and layer height for solid 3D ribbon rendering), travel moves, feedrate speed
    /// ranges, present feature types, and thermal/bounds safety metrics.
    public static func parse(url: URL, defaultWidth: Float = 0.45) -> GcodeToolpath {
        guard let lines = GcodeLines(url: url) else {
            return GcodeToolpath(layers: [], minX: 0, minY: 0, maxX: 0, maxY: 0, maxZ: 0)
        }

        // Level of detail is chosen from the segment budget, not the file size: anything that
        // fits keeps every layer, every feature and 0.25 mm detail. Only files whose estimated
        // segment count overflows the budget shed detail, least visible first (infill hides
        // inside the walls, then chord length, then inner walls).
        let estimatedSegments = lines.byteCount / bytesPerSegmentEstimate
        let budget = maxTotalSegments
        var minSegLenSq: Float = estimatedSegments > budget * 2 ? 0.25 : 0.0625
        var dropInfill = estimatedSegments > budget
        var dropInnerWall = estimatedSegments > budget * 4
        var layerStride = 1

        var x: Float = 0
        var y: Float = 0
        var z: Float = 0
        var e: Float = 0
        var feedMmS: Float = 60
        var layerZ: Float = 0
        var prevLayerZ: Float = 0
        var currentWidth: Float = defaultWidth
        var currentThickness: Float = 0.20
        var sawExplicitThickness = false
        var relativePos = false
        var relativeExt = false
        var currentPart: GcodePart = .outerWall
        var currentTool: UInt8 = 0
        var filamentColors: [String] = []

        var layers: [GcodeLayerToolpath] = []
        var curSegments: [GcodeSegment] = []
        var curTravels: [GcodeTravelSegment] = []
        var totalSegments = 0
        var rawLayerIndex = 0
        var sawExtrusionInLayer = false
        var seenLayerMarker = false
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

        // The path being drawn: its last drawn point, and the last move that came after it. Moves too short to draw
        // on their own are collected until they add up to a line, and what is left is drawn when the path ends.
        var penDown = false
        var penX: Float = 0
        var penY: Float = 0
        var penZ: Float = 0
        var tip = GcodeSegment(x0: 0, y0: 0, z0: 0, x1: 0, y1: 0, z1: 0, part: .outerWall, tool: 0, speedMmS: 0, width: 0, height: 0)
        var undrawn: Float = 0
        var hasPositioned = false

        func drawToTip() {
            let isLine = undrawn > 0 && (tip.x1 != penX || tip.y1 != penY || tip.z1 != penZ)
            undrawn = 0
            if !isLine || totalSegments >= maxTotalSegments { return }
            curSegments.append(
                GcodeSegment(
                    x0: penX, y0: penY, z0: penZ,
                    x1: tip.x1, y1: tip.y1, z1: tip.z1,
                    part: tip.part,
                    tool: tip.tool,
                    speedMmS: tip.speedMmS,
                    width: tip.width,
                    height: tip.height
                )
            )
            presentParts.insert(tip.part)
            if tip.speedMmS < minSpeed { minSpeed = tip.speedMmS }
            if tip.speedMmS > maxSpeed { maxSpeed = tip.speedMmS }
            penX = tip.x1; penY = tip.y1; penZ = tip.z1
            totalSegments += 1
        }

        func liftPen() {
            if penDown { drawToTip() }
            penDown = false
        }

        func clearPreLayerPurge() {
            penDown = false
            undrawn = 0
            curSegments.removeAll(keepingCapacity: true)
            curTravels.removeAll(keepingCapacity: true)
            totalSegments = 0
            sawExtrusionInLayer = false
            minX = Float.greatestFiniteMagnitude
            minY = Float.greatestFiniteMagnitude
            maxX = -Float.greatestFiniteMagnitude
            maxY = -Float.greatestFiniteMagnitude
            maxZ = 0
            minSpeed = Float.greatestFiniteMagnitude
            maxSpeed = 0
            presentParts.removeAll(keepingCapacity: true)
        }

        func flushLayer() {
            liftPen()
            let hadExtrusion = sawExtrusionInLayer
            sawExtrusionInLayer = false
            if !curSegments.isEmpty {
                // Copies that are only as big as the layer. Sharing the arrays gives every later layer the room of the biggest
                // one so far, and a tall print with one dense layer then used up the address space iOS gives an app.
                layers.append(GcodeLayerToolpath(
                    index: layers.count + 1,
                    z: layerZ,
                    segments: curSegments.withUnsafeBufferPointer { Array($0) },
                    travelSegments: curTravels.withUnsafeBufferPointer { Array($0) }
                ))
                curSegments.removeAll(keepingCapacity: true)
                curTravels.removeAll(keepingCapacity: true)
                if layerZ > prevLayerZ {
                    if !sawExplicitThickness && prevLayerZ > 0.01 {
                        let dz = layerZ - prevLayerZ
                        if dz >= 0.05 && dz <= 0.65 {
                            currentThickness = dz
                        }
                    }
                    prevLayerZ = layerZ
                }
            } else {
                curTravels.removeAll(keepingCapacity: true)
            }
            if hadExtrusion {
                rawLayerIndex += 1
                // Safety net when the up-front estimate was low: coarsen the remaining layers as
                // the budget fills so the top of the print still renders instead of being cut off.
                if totalSegments > budget * 92 / 100 {
                    dropInfill = true
                    dropInnerWall = true
                    minSegLenSq = max(minSegLenSq, 1.44)
                    layerStride = max(layerStride, 2)
                } else if totalSegments > budget * 80 / 100 {
                    dropInfill = true
                    dropInnerWall = true
                    minSegLenSq = max(minSegLenSq, 0.64)
                } else if totalSegments > budget * 60 / 100 {
                    dropInfill = true
                    minSegLenSq = max(minSegLenSq, 0.25)
                }
            }
        }

        func addSegment(x0: Float, y0: Float, z0: Float, x1: Float, y1: Float, z1: Float) {
            // Track exact bounds even if LOD drops dense infill so safety validation is always truthful.
            if x0 < minX { minX = x0 }; if x1 < minX { minX = x1 }
            if y0 < minY { minY = y0 }; if y1 < minY { minY = y1 }
            if x0 > maxX { maxX = x0 }; if x1 > maxX { maxX = x1 }
            if y0 > maxY { maxY = y0 }; if y1 > maxY { maxY = y1 }
            if z1 > maxZ { maxZ = z1 }

            sawExtrusionInLayer = true
            if rawLayerIndex % layerStride != 0 { liftPen(); return }
            if dropInfill && currentPart == .infill { liftPen(); return }
            if dropInnerWall && currentPart == .innerWall { liftPen(); return }
            if !penDown || abs(x0 - tip.x1) > 0.05 || abs(y0 - tip.y1) > 0.05 || abs(z0 - tip.z1) > 0.05 {
                liftPen()
                penX = x0; penY = y0; penZ = z0; penDown = true
            }
            let clampedSpeed = feedMmS.isFinite && feedMmS > 0 ? feedMmS : 60
            let wallHeight = min(2.0, max(0.05, currentThickness * Float(layerStride)))
            tip = GcodeSegment(
                x0: x0, y0: y0, z0: z0,
                x1: x1, y1: y1, z1: z1,
                part: currentPart,
                tool: currentTool,
                speedMmS: clampedSpeed,
                width: currentWidth,
                height: wallHeight
            )
            undrawn += hypot(x1 - x0, y1 - y0)
            let dx = x1 - penX
            let dy = y1 - penY
            let dz = z1 - penZ
            // Slightly coarser coalescing on organic/tree supports when LOD is elevated.
            let thresholdSq = (currentPart == .support && layerStride > 1) ? minSegLenSq * 1.6 : minSegLenSq
            // A tight curl counts by the way travelled: its ends can stay close together.
            if dx * dx + dy * dy + dz * dz < thresholdSq && undrawn * undrawn < thresholdSq * 2.25 { return }
            drawToTip()
        }

        func addTravel(x0: Float, y0: Float, z0: Float, x1: Float, y1: Float, z1: Float) {
            guard hasPositioned, !inCustomStartEnd, z1 > 0.001, rawLayerIndex % layerStride == 0, curTravels.count < maxTravelPerLayer else { return }
            let dx = x1 - x0
            let dy = y1 - y0
            let dz = z1 - z0
            if dx * dx + dy * dy + dz * dz < 0.0625 { return }
            curTravels.append(GcodeTravelSegment(x0: x0, y0: y0, z0: z0, x1: x1, y1: y1, z1: z1))
        }

        var inQuestion = false
        lines.forEach { raw in
            // The question about a part to skip is no part of the print.
            if inQuestion || raw.hasPrefix(StockPartSkip.begin) {
                inQuestion = !raw.hasPrefix(StockPartSkip.end)
                return
            }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }

            if trimmed.hasPrefix(";") {
                let comment = trimmed.drop(while: { $0 == ";" || $0 == " " || $0 == "\t" })
                let upper = comment.uppercased()
                if upper.hasPrefix("HEIGHT:") {
                    if let v = Float(comment.dropFirst(7).trimmingCharacters(in: .whitespaces)), v.isFinite, (0.02...2.0).contains(v) {
                        currentThickness = v
                        sawExplicitThickness = true
                    }
                } else if upper.hasPrefix("LAYER_HEIGHT:") {
                    if let v = Float(comment.dropFirst(13).trimmingCharacters(in: .whitespaces)), v.isFinite, (0.02...2.0).contains(v) {
                        currentThickness = v
                        sawExplicitThickness = true
                    }
                } else if upper.hasPrefix("LAYER_HEIGHT"), let eq = comment.firstIndex(of: "=") {
                    if let v = Float(comment[comment.index(after: eq)...].trimmingCharacters(in: .whitespaces)), v.isFinite, (0.02...2.0).contains(v) {
                        currentThickness = v
                        sawExplicitThickness = true
                    }
                } else if upper.hasPrefix("WIDTH:") {
                    if let v = Float(comment.dropFirst(6).trimmingCharacters(in: .whitespaces)), v.isFinite, (0.05...3.0).contains(v) {
                        currentWidth = v
                    }
                } else if upper.hasPrefix("LINE_WIDTH:") {
                    if let v = Float(comment.dropFirst(11).trimmingCharacters(in: .whitespaces)), v.isFinite, (0.05...3.0).contains(v) {
                        currentWidth = v
                    }
                } else if isLayerChangeComment(upper) {
                    if !seenLayerMarker && layers.isEmpty && isPreLayerZeroPurge(upper, inCustomFeature: inCustomStartEnd) {
                        clearPreLayerPurge()
                    } else {
                        flushLayer()
                    }
                    seenLayerMarker = true
                    inCustomStartEnd = false
                } else if upper.hasPrefix("Z:") {
                    if let val = Float(comment.dropFirst(2).trimmingCharacters(in: .whitespaces)), val.isFinite {
                        layerZ = val
                    }
                } else if upper.hasPrefix("TYPE:") || upper.hasPrefix("FEATURE:") {
                    liftPen()
                    let colon = comment.firstIndex(of: ":")!
                    let kind = comment[comment.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                    inCustomStartEnd = kind.contains("custom")
                    currentPart = classifyFeature(kind)
                } else if upper.hasPrefix(colourChange), let t = UInt8(upper.dropFirst(colourChange.count)) {
                    // The `T<n>` before it names a slot of the printer; this is the colour.
                    liftPen()
                    currentTool = t
                } else if let eq = comment.firstIndex(of: "="),
                          ["FILAMENT_COLOUR", "FILAMENT_COLOR"].contains(comment[..<eq].trimmingCharacters(in: .whitespaces).uppercased()) {
                    // Exact key: `filament_colour_type = 1;1` follows in the config footer and
                    // used to overwrite the tool colours through a prefix match.
                    let rhs = comment[comment.index(after: eq)...]
                    let parsed = rhs
                        .split(whereSeparator: { $0 == ";" || $0 == "|" || $0 == "," })
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
                        .filter { !$0.isEmpty }
                    if !parsed.isEmpty { filamentColors = parsed }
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
            case "G9111":
                // Anycubic start command (Kobra 3 / S1 / X): `G9111 bedTemp=60 extruderTemp=220`.
                for tok in tokens.dropFirst() {
                    guard let eq = tok.firstIndex(of: "="),
                          let temp = Float(tok[tok.index(after: eq)...]), temp.isFinite, temp > 0 else { continue }
                    switch tok[..<eq].lowercased() {
                    case "extrudertemp":
                        hasHeatingCommand = true
                        maxNozzleTemp = max(maxNozzleTemp ?? temp, temp)
                        minPositiveNozzleTemp = min(minPositiveNozzleTemp ?? temp, temp)
                    case "bedtemp":
                        maxBedTemp = max(maxBedTemp ?? temp, temp)
                    default: break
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
                // Filament pushed out without moving (into the waste chute or the bucket beside the plate) is not part of the print.
                let moved = abs(nx - x) > 0.0001 || abs(ny - y) > 0.0001
                if extruded && moved && !inCustomStartEnd && nz > 0.001 {
                    if layerZ == 0 || (abs(nz - layerZ) > 0.05 && curSegments.isEmpty) {
                        layerZ = nz
                    }
                    addSegment(x0: x, y0: y, z0: z > 0 ? z : nz, x1: nx, y1: ny, z1: nz)
                    hasPositioned = true
                } else {
                    liftPen()
                    if movedXY {
                        addTravel(x0: x, y0: y, z0: z > 0 ? z : nz, x1: nx, y1: ny, z1: nz)
                    }
                }
                if movedXY { hasPositioned = true }
                x = nx; y = ny; z = nz
                // Not added up: after about 60 m of filament a Float has no room left for a short move.
                e = relativeExt ? 0 : ne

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
                        let steps = min(24, max(3, ceil(abs(sweep) * r / 0.8).wholeNumber))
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
                x = nx; y = ny; z = nz
                e = relativeExt ? 0 : ne

            default:
                // T255 and T1000 are Bambu's "no filament".
                if upperFirst.hasPrefix("T"), let t = UInt8(upperFirst.dropFirst()), t < 255 {
                    liftPen()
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

    private static func isLayerChangeComment(_ upper: String) -> Bool {
        if upper.contains("LAYER_CHANGE") || upper.contains("CHANGE_LAYER") { return true }
        if upper.hasPrefix("LAYER:") || upper.hasPrefix("LAYER ") {
            let rest = upper.dropFirst(6).trimmingCharacters(in: .whitespaces)
            if let first = rest.first, first.isNumber || first == "-" {
                return true
            }
        }
        return false
    }

    private static func isPreLayerZeroPurge(_ upper: String, inCustomFeature: Bool) -> Bool {
        if inCustomFeature { return true }
        if upper.hasPrefix("LAYER:") || upper.hasPrefix("LAYER ") {
            return upper.dropFirst(6).trimmingCharacters(in: .whitespaces) == "0"
        }
        return false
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
