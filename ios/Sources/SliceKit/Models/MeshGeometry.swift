//
//  MeshGeometry.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/MeshPart.kt` (the part record,
//  the packing rows, and `PartPlacement`) plus the *data* half of
//  `android/app/src/main/java/world/yemyat/slicepilot/model/MeshData.kt`.
//
//  Why Print setup cannot be ported without them: the tab's first card answers "what is this print"
//  with a bounding box, and every one of its numbers - `fits`, the "Model 62.4×62.4×10.0 mm" line,
//  the per-part dimensions in the parts sheet, the height the slicer will reach - comes from these two
//  files. Porting the UI without them would mean inventing the numbers on the SwiftUI side, which is
//  exactly the drift the port contract forbids.
//
//  Not ported here: the Kotlin STL/3MF *parsers* (`MeshData.kt:71`'s `ModelParser` dispatches to
//  `ThreeMFParser` / `StlParser`, ~430 lines). On iOS the mesh comes from the shared C++ core behind `SliceEngine`
//  (Phase 2), not from a Kotlin parser, so this file carries the type and the maths, and the engine
//  fills it. Until Phase 2 `SliceEngine` is a stub, so a view model hands the UI `mesh == nil` - which
//  is a real state this code already handles, the same one Android shows while a file is unchosen.
//

import Foundation

// MARK: - MeshData

/// A parsed model: the shared vertex/index buffers, the whole-model bounding box, and the parts the
/// file is made of.
///
/// `MeshData.kt:10`. A parsed file used to collapse into a single anonymous blob, which is why a 3MF
/// holding two small parts could only be printed as one lump; the part table is what let that be fixed,
/// and Print setup reads it to decide whether the plate can hold the layout.
public struct MeshData: Hashable, Sendable {
    public let positions: [Float]
    public let normals: [Float]
    public let indices: [Int]
    public let minX: Float
    public let minY: Float
    public let minZ: Float
    public let maxX: Float
    public let maxY: Float
    public let maxZ: Float

    /// The parts the file declares; empty means an older library, and `partsForRendering` answers with
    /// one anonymous part so no caller ever has to branch on "is this multi-part".
    public internal(set) var parts: [MeshPart]

    /// Which extruder each triangle belongs to, when the file says (`triExtruders`); feeds
    /// ``MultiColourMapping/parseInspectJson(_:triExtruders:)``.
    public let triExtruders: [Int]?

    public init(
        positions: [Float],
        normals: [Float],
        indices: [Int],
        minX: Float,
        minY: Float,
        minZ: Float,
        maxX: Float,
        maxY: Float,
        maxZ: Float,
        parts: [MeshPart] = [],
        triExtruders: [Int]? = nil
    ) {
        self.positions = positions
        self.normals = normals
        self.indices = indices
        self.minX = minX
        self.minY = minY
        self.minZ = minZ
        self.maxX = maxX
        self.maxY = maxY
        self.maxZ = maxZ
        self.parts = parts
        self.triExtruders = triExtruders
    }

    public var centerX: Float { (minX + maxX) / 2 }
    public var centerY: Float { (minY + maxY) / 2 }
    public var centerZ: Float { (minZ + maxZ) / 2 }

    /// Always at least one part, so callers never branch on "is this a multi-part mesh".
    /// `MeshData.kt:36`.
    public var partsForRendering: [MeshPart] {
        guard parts.isEmpty else { return parts }
        return [
            MeshPart(
                name: String(localized: "Model"),
                vertexOffset: 0,
                vertexCount: positions.count / 3,
                indexOffset: 0,
                indexCount: indices.count,
                minX: minX, minY: minY, minZ: minZ,
                maxX: maxX, maxY: maxY, maxZ: maxZ
            ),
        ]
    }

    /// This mesh with another part list, on the same vertex and index buffers.
    public func withParts(_ parts: [MeshPart]) -> MeshData {
        var next = self
        next.parts = parts
        return next
    }

    /// This mesh with nothing said about colours: everything is in the print's first filament.
    public func inOneFilament() -> MeshData {
        MeshData(
            positions: positions, normals: normals, indices: indices,
            minX: minX, minY: minY, minZ: minZ, maxX: maxX, maxY: maxY, maxZ: maxZ,
            parts: parts
        )
    }

    /// Which filament each triangle prints in, or nil when the files say nothing about it.
    private var ownFilaments: [Int]? {
        triExtruders.flatMap { $0.count * 3 == indices.count ? $0 : nil }
    }

    /// The 0-based filament indices (tool T<n>) each entry of ``partsForRendering`` prints with,
    /// ascending, so the UI can say what colour a piece or a plate gets. `nil` for a single-colour
    /// mesh: no ``triExtruders``, and no ``MeshPart/filament`` picked. `MeshData.kt filamentsPerPart`.
    public func filamentsPerPart() -> [[Int]]? {
        if ownFilaments == nil, parts.allSatisfy({ $0.filament == nil }) { return nil }
        return zip(partsForRendering, ownFilamentsPerPart()).map { part, own in part.filament.map { [$0] } ?? own }
    }

    /// The same as the files have it, without what was picked. Everything is in filament 0 when they say
    /// nothing. `MeshData.kt ownFilamentsPerPart`.
    public func ownFilamentsPerPart() -> [[Int]] {
        guard let ext = ownFilaments else { return partsForRendering.map { _ in [0] } }
        // Copies repeat the triangles of their source, so each range is read once.
        var byRange: [Int: [Int]] = [:]
        return partsForRendering.map { part in
            if let known = byRange[part.indexOffset] { return known }
            let first = min(max(part.indexOffset / 3, 0), ext.count)
            let last = min(max((part.indexOffset + part.indexCount) / 3, first), ext.count)
            var used = Set<Int>()
            for t in first..<last { used.insert(max(ext[t] - 1, 0)) }
            byRange[part.indexOffset] = used.sorted()
            return used.sorted()
        }
    }

    /// `MeshData.kt:57` - the circumradius of the authored box (clamped to 1 mm so a degenerate mesh
    /// still gives the preview a usable radius).
    public var maxRadius: Float {
        let hx = (maxX - minX) / 2
        let hy = (maxY - minY) / 2
        let hz = (maxZ - minZ) / 2
        return max(1, (hx * hx + hy * hy + hz * hz).squareRoot())
    }
}

// MARK: - MeshPart

/// One printable part inside a ``MeshData``.
///
/// `MeshPart.kt:19`. A part is a *range* of the shared vertex/index buffers (not a copy of them): the
/// renderer draws each range with its own matrix, the slicer rebuilds one model object per range, and
/// the UI can address parts by name.
public struct MeshPart: Hashable, Sendable {
    /// Floats per part in a pose row: 11 ``ModelTransform`` values including scale, the print flag,
    /// which part this one is a copy of, and the filament picked for it.
    public static let poseRowFloats = 14

    /// Floats per part in the native parser's row table: the four range values followed by the authored
    /// bounding box, so one array carries the whole table while the names travel in a parallel string
    /// array. `MeshPart.kt:80`.
    public static let rowFloats = 10

    public internal(set) var name: String
    /// First vertex of this part in ``MeshData/positions`` / 3.
    public let vertexOffset: Int
    public let vertexCount: Int
    /// First index of this part in ``MeshData/indices`` (indices, not bytes).
    public let indexOffset: Int
    /// Number of indices, i.e. triangles * 3.
    public let indexCount: Int
    /// Authored bounding box - where the file put the part, before any user pose.
    public let minX: Float
    public let minY: Float
    public let minZ: Float
    public let maxX: Float
    public let maxY: Float
    public let maxZ: Float
    /// For a copy made on the plate (see ``PartCopies``): the index of the file's own part it
    /// repeats. `nil` for a part the file holds.
    public internal(set) var copyOf: Int?
    /// Which of the files on the plate the part comes from, counted from 0 (see ``PlateMesh``).
    public internal(set) var file: Int
    /// The filament of the print, counted from 0, the user picked for the part (see ``PartColours``).
    /// `nil` for the file's own colours.
    public internal(set) var filament: Int?

    public init(
        name: String,
        vertexOffset: Int,
        vertexCount: Int,
        indexOffset: Int,
        indexCount: Int,
        minX: Float,
        minY: Float,
        minZ: Float,
        maxX: Float,
        maxY: Float,
        maxZ: Float,
        copyOf: Int? = nil,
        file: Int = 0,
        filament: Int? = nil
    ) {
        self.name = name
        self.vertexOffset = vertexOffset
        self.vertexCount = vertexCount
        self.indexOffset = indexOffset
        self.indexCount = indexCount
        self.minX = minX
        self.minY = minY
        self.minZ = minZ
        self.maxX = maxX
        self.maxY = maxY
        self.maxZ = maxZ
        self.copyOf = copyOf
        self.file = file
        self.filament = filament
    }

    public var halfX: Float { max(0, (maxX - minX) / 2) }
    public var halfY: Float { max(0, (maxY - minY) / 2) }
    public var halfZ: Float { max(0, (maxZ - minZ) / 2) }
    public var centerX: Float { (minX + maxX) / 2 }
    public var centerY: Float { (minY + maxY) / 2 }
    public var width: Float { maxX - minX }
    public var depth: Float { maxY - minY }
    public var height: Float { maxZ - minZ }

    /// The pose that leaves this part where the file authored it, on a W×H plate. `MeshPart.kt:50`.
    public func poseAt(plateW: Float, plateH: Float) -> ModelTransform {
        ModelTransform(offsetX: centerX - plateW / 2, offsetY: centerY - plateH / 2)
    }

    /// What the plate has to hold when the part sits in `pose`: width, depth, height (mm).
    /// `MeshPart.kt:57`.
    public func footprint(_ pose: ModelTransform) -> [Float] {
        pose.extents(halfX, halfY, halfZ)
    }

    /// How far (mm, both axes added up) the part sticks out over a plate in `pose`.
    /// `MeshPart.kt overhangMm`.
    public func overhangMm(_ pose: ModelTransform, plateW: Float, plateH: Float) -> Float {
        let ext = footprint(pose)
        return max(0, abs(pose.offsetX) + ext[0] - plateW / 2) + max(0, abs(pose.offsetY) + ext[1] - plateH / 2)
    }

    /// This part's row for the native `setPartPoses` call: the pose, whether it is printed, the file
    /// part it is a copy of (-1 for a part the file holds), and the filament picked for it, counted from
    /// 1 (0 for the file's own colours). `MeshPart.kt poseRow`.
    public func poseRow(_ pose: ModelTransform, print: Bool) -> [Float] {
        pose.toArray() + [print ? 1 : 0, Float(copyOf ?? -1), Float((filament ?? -1) + 1)]
    }

    /// Decodes a native row table (and its names) into parts; a partial row at the tail is dropped
    /// rather than guessed at. `MeshPart.kt:86`.
    public static func fromRows(_ rows: [Float], names: [String]) -> [MeshPart] {
        var out: [MeshPart] = []
        var i = 0
        while (i + 1) * rowFloats <= rows.count {
            let o = i * rowFloats
            out.append(
                MeshPart(
                    name: names.indices.contains(i)
                        ? (names[i].trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "Part \(i + 1)") : names[i])
                        : String(localized: "Part \(i + 1)"),
                    vertexOffset: Int(rows[o]),
                    vertexCount: Int(rows[o + 1]),
                    indexOffset: Int(rows[o + 2]),
                    indexCount: Int(rows[o + 3]),
                    minX: rows[o + 4],
                    minY: rows[o + 5],
                    minZ: rows[o + 6],
                    maxX: rows[o + 7],
                    maxY: rows[o + 8],
                    maxZ: rows[o + 9]
                )
            )
            i += 1
        }
        return out
    }
}

extension [MeshPart] {
    /// True when the parts are from more than one of the files on the plate.
    public var fromSeveralFiles: Bool {
        contains { $0.file != self[0].file }
    }
}

// MARK: - PackRow

/// One row ("shelf") of a packed layout: which parts sit in it, and how big it is. `MeshPart.kt:100`.
struct PackRow {
    let partIndices: [Int]
    /// X of each entry's cell, measured from the left edge of the row.
    let cellLeft: [Float]
    let width: Float
    let depth: Float
}

// MARK: - PartPlacement

/// Where the parts of a model sit on a plate, and whether they will fit there.
///
/// `MeshPart.kt:116`. Three rules keep the answer honest instead of "optimistic":
/// - a single part stays centred on the plate (the behaviour every release before parts existed had,
///   and what an STL authored around the origin needs),
/// - several parts keep the layout the file authored whenever that layout fits, moved to the middle when it
///   was made for another plate or around another origin, and
/// - only when it does not fit do they get packed tighter - the "two small models on one 3MF are too
///   wide for the plate" complaint.
public enum PartPlacement {
    /// Gap kept between parts when packing, in mm. `MeshPart.kt:118`.
    public static let packMarginMm: Float = 3

    /// The flat payload the native `setPartPoses` wants for `poses` and `included`, in part order, or
    /// nil when `mesh` has no pieces of its own (a plain STL, or a decimated copy) so the caller keeps
    /// using the single transform. `MeshPart.kt:125`.
    public static func poseRows(
        _ mesh: MeshData,
        poses: [ModelTransform],
        skipped: Set<Int> = []
    ) -> [Float]? {
        let parts = mesh.partsForRendering
        guard parts.count >= 2, !mesh.parts.isEmpty else { return nil }
        var rows = [Float](repeating: 0, count: parts.count * MeshPart.poseRowFloats)
        for i in 0..<parts.count {
            let pose = poses.indices.contains(i) ? poses[i] : ModelTransform()
            let row = parts[i].poseRow(pose, print: !skipped.contains(i))
            for (j, value) in row.enumerated() {
                rows[i * MeshPart.poseRowFloats + j] = value
            }
        }
        return rows
    }

    /// The pose that centres a part on the plate - the pre-parts behaviour. `MeshPart.kt:143`.
    public static var centeredPose: ModelTransform { ModelTransform() }

    /// How far (mm) a part may stick out over the plate and still count as standing on it.
    public static let edgeToleranceMm: Float = 0.05

    /// True when every part of `included` stands on a `plateW`×`plateH` plate in `poses`.
    /// `MeshPart.kt standOnPlate`.
    public static func standOnPlate(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> Bool {
        included.allSatisfy { parts[$0].overhangMm(poses[$0], plateW: plateW, plateH: plateH) <= edgeToleranceMm }
    }

    /// Default poses for every part of `mesh` on a `plateW`×`plateH` plate: where the file belongs on it
    /// (``homePoses(_:plateW:plateH:included:)``), and next to each other for parts from several files.
    /// `MeshPart.kt defaultPoses`.
    public static func defaultPoses(_ mesh: MeshData, plateW: Float, plateH: Float) -> [ModelTransform] {
        let parts = mesh.partsForRendering
        if parts.count < 2 { return [centeredPose] }
        // Every file starts from its own origin, so side by side they would stand in one another.
        if parts.fromSeveralFiles {
            return centerPartsOnPlate(parts, includedIndices: Set(parts.indices), plateW: plateW, plateH: plateH)
        }
        return homePoses(parts, plateW: plateW, plateH: plateH)
    }

    /// Where the parts of one file belong on a `plateW`×`plateH` plate: where the file put them. A layout
    /// made for another plate, or around another origin, moves to the middle as a whole, and only one that
    /// is too big gets packed tighter. `included` are the parts of the plate at hand (nil: all of them): a
    /// file with several plates has them side by side. `MeshPart.kt homePoses`.
    public static func homePoses(
        _ parts: [MeshPart],
        plateW: Float,
        plateH: Float,
        included: Set<Int>? = nil
    ) -> [ModelTransform] {
        let shown = included ?? Set(parts.indices)
        let authored = parts.map { $0.poseAt(plateW: plateW, plateH: plateH) }
        let own = Set(parts.indices.filter { parts[$0].copyOf == nil })
        if standOnPlate(parts, authored, included: own, plateW: plateW, plateH: plateH) { return authored }
        let size = unionFootprint(parts, authored)
        let together = size.width <= plateW && size.depth <= plateH ? shown.union(own) : shown
        return centerPartsOnPlate(parts, includedIndices: together, plateW: plateW, plateH: plateH)
    }

    /// Pack `parts` into rows across the plate, widest first, and return one pose per part in the
    /// original part order, or nil when even the tightest packing is bigger than the plate. With
    /// `currentPoses` the parts are packed the way they are turned and sized there, and keep that. A
    /// row ends at `rowWidth`: the whole plate, unless the caller wants a narrower block
    /// (``PartCopies/blockPoses(_:_:included:plateW:plateH:)``). `MeshPart.kt packedPoses`.
    public static func packedPoses(
        _ parts: [MeshPart],
        plateW: Float,
        plateH: Float,
        margin: Float = packMarginMm,
        currentPoses: [ModelTransform]? = nil,
        rowWidth: Float? = nil
    ) -> [ModelTransform]? {
        if parts.isEmpty { return [] }
        let rowWidth = rowWidth ?? plateW
        let bases = parts.indices.map { i in
            currentPoses.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? ModelTransform()
        }
        let sizes = parts.indices.map { i -> (width: Float, depth: Float) in
            let half = parts[i].footprint(bases[i])
            return (half[0] * 2, half[1] * 2)
        }
        let order = parts.indices.sorted { a, b in
            if sizes[a].width != sizes[b].width { return sizes[a].width > sizes[b].width }
            if sizes[a].depth != sizes[b].depth { return sizes[a].depth > sizes[b].depth }
            return a < b
        }
        let cellW = order.map { sizes[$0].width + margin }
        let cellD = order.map { sizes[$0].depth + margin }
        guard let widest = cellW.max(), let deepest = cellD.max(),
              widest <= plateW, deepest <= plateH else { return nil }

        var rows: [PackRow] = []
        var rowParts: [Int] = []
        var rowLeft: [Float] = []
        var rowW: Float = 0
        var rowD: Float = 0
        for (slot, partIndex) in order.enumerated() {
            if !rowParts.isEmpty && rowW + cellW[slot] > rowWidth {
                rows.append(PackRow(partIndices: rowParts, cellLeft: rowLeft, width: rowW, depth: rowD))
                rowParts = []
                rowLeft = []
                rowW = 0
                rowD = 0
            }
            rowParts.append(partIndex)
            rowLeft.append(rowW)
            rowW += cellW[slot]
            rowD = max(rowD, cellD[slot])
        }
        if !rowParts.isEmpty {
            rows.append(PackRow(partIndices: rowParts, cellLeft: rowLeft, width: rowW, depth: rowD))
        }

        let blockW = rows.map(\.width).max() ?? 0
        let blockD = rows.reduce(0) { $0 + $1.depth }
        if blockW > plateW || blockD > plateH { return nil }

        // A pose places the part's centre at (plate centre + offset), so a target centre is expressed
        // as offset = target − plate centre; the padding centres the block.
        var poses = [ModelTransform?](repeating: nil, count: parts.count)
        let padX = (plateW - blockW) / 2
        var curY = (plateH - blockD) / 2
        for row in rows {
            for (slot, partIndex) in row.partIndices.enumerated() {
                var pose = bases[partIndex]
                pose.offsetX = padX + row.cellLeft[slot] + sizes[partIndex].width / 2 - plateW / 2
                pose.offsetY = curY + row.depth / 2 - plateH / 2
                poses[partIndex] = pose
            }
            curY += row.depth
        }
        return poses.contains(nil) ? nil : poses.compactMap { $0 }
    }

    /// Pack only `includedIndices` into rows across the plate, keeping skipped parts at their
    /// existing poses. `MeshPart.kt:packedSubsetPoses`.
    public static func packedSubsetPoses(
        _ parts: [MeshPart],
        includedIndices: Set<Int>,
        plateW: Float,
        plateH: Float,
        currentPoses: [ModelTransform]? = nil,
        margin: Float = packMarginMm,
        rowWidth: Float? = nil
    ) -> [ModelTransform]? {
        let active = parts.indices.filter { includedIndices.contains($0) }
        guard !active.isEmpty else {
            return currentPoses ?? Array(repeating: ModelTransform(), count: parts.count)
        }
        let subParts = active.map { parts[$0] }
        var out = (0..<parts.count).map { i in
            currentPoses.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? ModelTransform()
        }
        guard let packedSub = packedPoses(
            subParts,
            plateW: plateW,
            plateH: plateH,
            margin: margin,
            currentPoses: active.map { out[$0] },
            rowWidth: rowWidth
        ) else {
            return nil
        }
        for (slot, partIdx) in active.enumerated() {
            out[partIdx] = packedSub[slot]
        }
        return out
    }

    /// Centre the authored layout of `includedIndices` onto the build plate (falling back to
    /// `packedSubsetPoses` if the combined footprint exceeds `plateW × plateH`). The file says nothing
    /// about where a copy or another file on the plate goes, so those are fitted in around that layout
    /// afterwards. `MeshPart.kt centerPartsOnPlate`.
    public static func centerPartsOnPlate(
        _ parts: [MeshPart],
        includedIndices: Set<Int>,
        plateW: Float,
        plateH: Float,
        currentPoses: [ModelTransform]? = nil
    ) -> [ModelTransform] {
        var out = (0..<parts.count).map { i in
            currentPoses.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? ModelTransform()
        }
        let shown = parts.indices.filter { includedIndices.contains($0) }
        let files = PartCopies.byFile(shown.filter { parts[$0].copyOf == nil }, in: parts)
        if files.count > 1 || shown.contains(where: { parts[$0].copyOf != nil }) {
            // The files behind the first one stay as they are laid out, if they have been.
            for file in currentPoses == nil ? files[...] : files.prefix(1) {
                out = centerPartsOnPlate(parts, includedIndices: Set(file), plateW: plateW, plateH: plateH, currentPoses: out)
            }
            return PartCopies.placingRest(parts, out, included: includedIndices, plateW: plateW, plateH: plateH)
        }
        guard let active = files.first else { return out }

        var minX = Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude
        for idx in active {
            let p = parts[idx]
            minX = min(minX, p.minX)
            maxX = max(maxX, p.maxX)
            minY = min(minY, p.minY)
            maxY = max(maxY, p.maxY)
        }
        let cx = (minX + maxX) * 0.5
        let cy = (minY + maxY) * 0.5
        for idx in active {
            let p = parts[idx]
            var next = out[idx]
            next.offsetX = p.centerX - cx
            next.offsetY = p.centerY - cy
            out[idx] = next
        }
        let width = maxX - minX
        let depth = maxY - minY
        if width <= plateW && depth <= plateH { return out }
        return packedSubsetPoses(parts, includedIndices: includedIndices, plateW: plateW, plateH: plateH, currentPoses: out) ?? out
    }

    /// Uniformly scale and centre all printed parts so their combined box fits inside the build volume
    /// with `marginMm` total clearance per axis. Skipped parts keep their poses. Nil when there is
    /// nothing to fit. `MeshPart.kt fitAllToPlate`.
    public static func fitAllToPlate(
        _ mesh: MeshData,
        poses: [ModelTransform],
        skipped: Set<Int>,
        plateW: Float,
        plateH: Float,
        plateZ: Float,
        marginMm: Float = 2
    ) -> [ModelTransform]? {
        let parts = mesh.partsForRendering
        guard poses.count == parts.count,
              let b = unionBounds(parts, poses, included: parts.indices.map { !skipped.contains($0) })
        else { return nil }
        let height = printedHeightMm(parts, poses, skipped: skipped)
        var ratio = Float.infinity
        for (size, room) in [(b.maxX - b.minX, plateW), (b.maxY - b.minY, plateH), (height, plateZ)] where size > 1e-4 {
            ratio = min(ratio, max(1, room - marginMm) / size)
        }
        guard ratio.isFinite, ratio > 0 else { return nil }
        let cx = (b.minX + b.maxX) / 2
        let cy = (b.minY + b.maxY) / 2
        return poses.enumerated().map { i, pose in
            if skipped.contains(i) { return pose }
            var next = pose
            next.offsetX = (pose.offsetX - cx) * ratio
            next.offsetY = (pose.offsetY - cy) * ratio
            next.scaleX = ModelTransform.clampScale(pose.scaleX * ratio)
            next.scaleY = ModelTransform.clampScale(pose.scaleY * ratio)
            next.scaleZ = ModelTransform.clampScale(pose.scaleZ * ratio)
            return next
        }
    }

    /// How far (mm) the printed pieces reach from the middle of the plate, for a camera that has to show
    /// all of them; 0 for a model that is not laid out piece by piece.
    public static func reachMm(_ mesh: MeshData, poses: [ModelTransform]?, skipped: Set<Int>) -> Float {
        guard let poses, mesh.parts.count > 1, poses.count == mesh.parts.count else { return 0 }
        return mesh.parts.indices.filter { !skipped.contains($0) }.map { i in
            let ext = mesh.parts[i].footprint(poses[i])
            return hypotf(abs(poses[i].offsetX) + ext[0], abs(poses[i].offsetY) + ext[1])
        }.max() ?? 0
    }

    /// How tall what a camera has to show is, and how far (mm) it reaches from its middle. Files that share
    /// a plate were each drawn around an origin of their own, so the box around all of them says nothing:
    /// there it is the pieces as they stand on the plate.
    public static func framing(
        _ mesh: MeshData,
        poses: [ModelTransform]?,
        skipped: Set<Int>
    ) -> (height: Float, radius: Float) {
        let reach = reachMm(mesh, poses: poses, skipped: skipped)
        guard let poses, poses.count == mesh.parts.count, mesh.parts.fromSeveralFiles else {
            return (mesh.maxZ - mesh.minZ, max(mesh.maxRadius, reach))
        }
        let height = printedHeightMm(mesh.parts, poses, skipped: skipped)
        return (height, hypotf(reach, height / 2))
    }

    /// Width and depth (mm) the plate has to hold for these poses. `MeshPart.kt:212`.
    ///
    /// A pose says where the part's centre sits relative to the plate centre, so the plate centre
    /// cancels out of a relative footprint and offsets are enough.
    public static func unionFootprint(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: [Bool] = []
    ) -> (width: Float, depth: Float) {
        guard let b = unionBounds(parts, poses, included: included) else { return (0, 0) }
        return (b.maxX - b.minX, b.maxY - b.minY)
    }

    /// The box (mm, relative to the plate centre) the included pieces cover in `poses`, or nil
    /// when no piece is included. `PartPlacement.unionBounds` in `MeshPart.kt`.
    public static func unionBounds(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: [Bool] = []
    ) -> (minX: Float, minY: Float, maxX: Float, maxY: Float)? {
        guard !parts.isEmpty else { return nil }
        var minX = Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude
        var seen = false
        for i in 0..<parts.count {
            if !included.isEmpty && !(included.indices.contains(i) ? included[i] : true) { continue }
            let pose = poses.indices.contains(i) ? poses[i] : ModelTransform()
            let ext = parts[i].footprint(pose)
            let x = pose.offsetX
            let y = pose.offsetY
            minX = min(minX, x - ext[0])
            maxX = max(maxX, x + ext[0])
            minY = min(minY, y - ext[1])
            maxY = max(maxY, y + ext[1])
            seen = true
        }
        guard seen else { return nil }
        return (minX, minY, maxX, maxY)
    }

    /// Full height (mm) the printed pieces reach in `poses`. `MeshPart.kt:239`.
    ///
    /// ``MeshPart/footprint(_:)`` reports the half-height (the same value doubles to a piece's real
    /// height), so the answer is twice the tallest printed piece - or 0 when every piece is skipped,
    /// which is a real state the UI offers and would make `max` throw. One copy of that maths now
    /// serves the setup sheet's height readout, the plate check and the slicing view's reveal band.
    public static func printedHeightMm(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        skipped: Set<Int> = []
    ) -> Float {
        let printed = parts.indices.filter { !skipped.contains($0) }
        guard let tallest = printed.max(by: { a, b in
            partHeight(parts, poses, a) < partHeight(parts, poses, b)
        }) else { return 0 }
        return partHeight(parts, poses, tallest) * 2
    }

    private static func partHeight(_ parts: [MeshPart], _ poses: [ModelTransform], _ index: Int) -> Float {
        let pose = poses.indices.contains(index) ? poses[index] : ModelTransform()
        return parts[index].footprint(pose)[2]
    }

    /// True when every included part lies inside the plate and under the plate height. `MeshPart.kt:253`.
    public static func fits(
        _ mesh: MeshData,
        poses: [ModelTransform],
        included: [Bool],
        plateW: Float,
        plateH: Float,
        plateZ: Float
    ) -> Bool {
        let parts = mesh.partsForRendering
        guard !parts.isEmpty else { return false }
        let f = unionFootprint(parts, poses, included: included)
        let skipped = Set(parts.indices.filter { !included.isEmpty && !($0 < included.count ? included[$0] : true) })
        return f.width <= plateW && f.depth <= plateH && printedHeightMm(parts, poses, skipped: skipped) <= plateZ
    }
}
