//
//  PartCopies.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/PartCopies.kt`.
//

import Foundation

/// "Print two of these": copies of a part on the plate.
///
/// A copy is one more ``MeshPart`` behind the parts the file holds, pointing at the same triangles.
/// Everything that works per part - pose, skip, text, colours, the slicer's pose table - then works per
/// copy, and the mesh itself is never duplicated. The file's own parts stay first and keep their index,
/// because that index is how the slicer matches them to its objects.
public enum PartCopies {
    /// Pieces one print can hold: the slicer's pose table ends there (`kMaxPartPoses`).
    public static let maxParts = 512

    /// Rounding slack when a part exactly fills the gap or the plate, in mm.
    private static let epsilonMm: Float = 1e-3

    // MARK: - The part list

    /// The file's own part that `index` is, or is a copy of.
    public static func source(of index: Int, in parts: [MeshPart]) -> Int {
        parts.indices.contains(index) ? parts[index].copyOf ?? index : index
    }

    /// The file's part behind `index` and all its copies, in part order.
    public static func family(of index: Int, in parts: [MeshPart]) -> [Int] {
        let wanted = source(of: index, in: parts)
        return parts.indices.filter { source(of: $0, in: parts) == wanted }
    }

    /// `mesh` with one more copy of part `index`, as the last part.
    public static func adding(copyOf index: Int, to mesh: MeshData) -> MeshData {
        var parts = mesh.partsForRendering
        let source = source(of: index, in: parts)
        var copy = parts[source]
        copy.copyOf = source
        parts.append(copy)
        return mesh.withParts(numbered(parts))
    }

    /// `mesh` without the copy at `index`; what sat behind it moves up
    /// (``index(_:afterRemoving:)``).
    public static func removing(copyAt index: Int, from mesh: MeshData) -> MeshData {
        var parts = mesh.parts
        parts.remove(at: index)
        return mesh.withParts(numbered(parts))
    }

    /// The index part `index` has once `removed` is gone, or nil for `removed` itself.
    public static func index(_ index: Int, afterRemoving removed: Int) -> Int? {
        if index == removed { return nil }
        return index > removed ? index - 1 : index
    }

    /// "Cube", "Cube (2)", "Cube (3)": counted per source, so removing a copy leaves no gap.
    private static func numbered(_ parts: [MeshPart]) -> [MeshPart] {
        var seen: [Int: Int] = [:]
        return parts.map { part in
            guard let source = part.copyOf else { return part }
            let number = (seen[source] ?? 1) + 1
            seen[source] = number
            var next = part
            next.name = "\(parts[source].name) (\(number))"
            return next
        }
    }

    // MARK: - The layout

    /// Several pieces are `printed` and all of them are the same part of the file.
    public static func isOneFamily(_ parts: [MeshPart], printed: Set<Int>) -> Bool {
        guard printed.count > 1, let first = printed.first else { return false }
        let wanted = source(of: first, in: parts)
        return printed.allSatisfy { source(of: $0, in: parts) == wanted }
    }

    /// Poses for all of `parts` once the copy at their end has joined the plate, or nil when there is no
    /// room for it. `poses` covers the parts that were there before, and the copy is turned and sized
    /// like part `like`.
    ///
    /// A plate holding one part and its copies, none of them `handPlaced`, is laid out afresh as one
    /// centred block. On any other plate the copy goes to the closest free spot next to `like` and
    /// nothing else moves; everything is packed again only when there is no such spot.
    public static func placingNew(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        like: Int,
        printed: Set<Int>,
        handPlaced: Bool,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        var pose = poses[like]
        let all = poses + [pose]
        if handPlaced || !isOneFamily(parts, printed: printed) {
            let copy = parts.count - 1
            let standing = printed.sorted().filter { $0 != copy }.map { box(parts[$0], all[$0]) }
            if let spot = freeSpot(standing, box(parts[copy], pose), plateW: plateW, plateH: plateH) {
                pose.offsetX = spot.x
                pose.offsetY = spot.y
                return poses + [pose]
            }
        }
        return blockPoses(parts, all, included: printed, plateW: plateW, plateH: plateH)
    }

    /// `poses` with part `index` in `pose`. A part that grows or turns never runs into a copy: in a block
    /// nobody touched (`handPlaced` false) the others are pushed aside, anywhere else the part itself
    /// steps aside. Nil when the plate has no room for that. Where a part is moved to is up to the user.
    public static func posing(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        index: Int,
        as pose: ModelTransform,
        printed: Set<Int>,
        handPlaced: Bool,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        let was = poses[index]
        var next = poses
        next[index] = pose
        var there = was
        there.offsetX = pose.offsetX
        there.offsetY = pose.offsetY
        if pose == there || !printed.contains(index) { return next }
        let moved = pose.offsetX != was.offsetX || pose.offsetY != was.offsetY
        if handPlaced || moved || !isOneFamily(parts, printed: printed) {
            guard let clear = clearOfCopies(
                parts, poses, index: index, was: was, pose: pose, printed: printed, plateW: plateW, plateH: plateH
            ) else { return nil }
            next[index] = clear
            return next
        }
        if let block = blockPoses(parts, next, included: printed, plateW: plateW, plateH: plateH) { return block }
        // Too much for the plate already (a smaller printer was picked since): making a part smaller is
        // the way out, so it has to stay possible.
        return blockPoses(parts, poses, included: printed, plateW: plateW, plateH: plateH) == nil ? next : nil
    }

    /// `poses` for a plate that gets part `index` back after it was left off: where it was, or next to that
    /// when a copy stands there by now. Nil when there is no free spot for it.
    public static func bringingBack(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        index: Int,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        guard let pose = clearOfCopies(
            parts, poses, index: index, was: nil, pose: poses[index], printed: printed, plateW: plateW, plateH: plateH
        ) else { return nil }
        var next = poses
        next[index] = pose
        return next
    }

    /// `pose` for part `index`, or the closest free spot to it when it would run into something it stands
    /// clear of at `was` (nil: it was not on the plate). Only where a copy is involved: how close the parts
    /// of a file are to each other - or one inside the other - is the file's business. Nil when there is no
    /// free spot.
    private static func clearOfCopies(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        index: Int,
        was: ModelTransform?,
        pose: ModelTransform,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> ModelTransform? {
        let before = was.map { box(parts[index], $0) }
        let wanted = box(parts[index], pose)
        let others = printed.sorted().filter { $0 != index }.map { ($0, box(parts[$0], poses[$0])) }
        let runsIntoOne = others.contains { other, standing in
            (parts[index].copyOf != nil || parts[other].copyOf != nil)
                && wanted.crowds(standing)
                && before?.crowds(standing) != true
        }
        if !runsIntoOne { return pose }
        guard let spot = freeSpot(others.map { $0.1 }, wanted, plateW: plateW, plateH: plateH) else { return nil }
        var clear = pose
        clear.offsetX = spot.x
        clear.offsetY = spot.y
        return clear
    }

    /// What Reset means for part `index`. Only a part of a file with several parts has an authored place
    /// to go back to, or next to when a copy stands there by now; a copy, or the one part of its file, stays
    /// where it stands and loses its rotation, mirror and size.
    public static func resetPose(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        index: Int,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> ModelTransform {
        let was = poses[index]
        let here = ModelTransform(offsetX: was.offsetX, offsetY: was.offsetY)
        guard parts[index].copyOf == nil, parts.filter({ $0.copyOf == nil }).count > 1 else { return here }
        return clearOfCopies(
            parts, poses, index: index, was: was, pose: parts[index].poseAt(plateW: plateW, plateH: plateH),
            printed: printed, plateW: plateW, plateH: plateH
        ) ?? here
    }

    /// `included` packed into one block in the middle of the plate, as close to square as the parts
    /// allow: four copies become 2 × 2 rather than a row of four. Rotation, mirror and size stay as they
    /// are in `poses`. Nil when the parts do not fit the plate together.
    public static func blockPoses(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        let margin = PartPlacement.packMarginMm
        let flags = parts.indices.map { included.contains($0) }
        let cells = parts.indices
            .filter { flags[$0] }
            .map { parts[$0].footprint(poses[$0])[0] * 2 + margin }
            .sorted(by: >)
        var best: [ModelTransform]?
        var bestSize = Float.greatestFiniteMagnitude
        var rowWidth: Float = 0
        for cell in cells {
            rowWidth += cell
            // Packing reserves a gap behind every part; the last one in a row needs no room.
            if rowWidth > plateW + margin + epsilonMm { break }
            guard let packed = PartPlacement.packedSubsetPoses(
                parts,
                includedIndices: included,
                plateW: plateW + margin + epsilonMm,
                plateH: plateH + margin + epsilonMm,
                currentPoses: poses,
                margin: margin,
                rowWidth: rowWidth + epsilonMm
            ) else { continue }
            let size = PartPlacement.unionFootprint(parts, packed, included: flags)
            // On a tie the wider block wins: two copies side by side, not one behind the other.
            if max(size.width, size.depth) <= bestSize + epsilonMm {
                best = packed
                bestSize = max(size.width, size.depth)
            }
        }
        guard let block = best, let b = PartPlacement.unionBounds(parts, block, included: flags) else { return nil }
        let cx = (b.minX + b.maxX) / 2
        let cy = (b.minY + b.maxY) / 2
        return block.enumerated().map { i, pose in flags[i] ? pose.nudged(-cx, -cy) : pose }
    }

    /// `poses` with every copy in `included` moved to the closest free spot next to its source, for a
    /// layout that only says where the file's own parts go (switching build plates).
    public static func placeCopies(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform] {
        let shown = parts.indices.filter { included.contains($0) }
        let own = shown.filter { parts[$0].copyOf == nil }
        let copies = shown.filter { parts[$0].copyOf != nil }
        var out = poses
        var standing = own.map { box(parts[$0], out[$0]) }
        for copy in copies {
            let source = out[source(of: copy, in: parts)]
            var wanted = out[copy]
            wanted.offsetX = source.offsetX
            wanted.offsetY = source.offsetY
            guard let spot = freeSpot(standing, box(parts[copy], wanted), plateW: plateW, plateH: plateH) else {
                return blockPoses(parts, out, included: included, plateW: plateW, plateH: plateH)
                    ?? linedUp(parts, out, own: own, copies: copies)
            }
            out[copy].offsetX = spot.x
            out[copy].offsetY = spot.y
            standing.append(spot)
        }
        return out
    }

    /// More copies than this plate holds (a smaller printer was picked since): in a row to the right of
    /// the file's parts, past the edge. Print setup then says "too big" instead of slicing copies that
    /// stand inside one another.
    private static func linedUp(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        own: [Int],
        copies: [Int]
    ) -> [ModelTransform] {
        var out = poses
        var right = own.map { box(parts[$0], out[$0]) }.map { $0.x + $0.halfX }.max() ?? 0
        for copy in copies {
            let halfX = box(parts[copy], out[copy]).halfX
            out[copy].offsetX = right + PartPlacement.packMarginMm + halfX
            out[copy].offsetY = 0
            right = out[copy].offsetX + halfX
        }
        return out
    }

    /// The rectangle a part covers on the plate, in mm from the plate centre.
    private struct Box {
        let x: Float
        let y: Float
        let halfX: Float
        let halfY: Float

        /// Closer to `other` than the packing margin, or right through it.
        func crowds(_ other: Box) -> Bool {
            abs(x - other.x) < halfX + other.halfX + PartPlacement.packMarginMm - epsilonMm
                && abs(y - other.y) < halfY + other.halfY + PartPlacement.packMarginMm - epsilonMm
        }
    }

    private static func box(_ part: MeshPart, _ pose: ModelTransform) -> Box {
        let ext = part.footprint(pose)
        return Box(x: pose.offsetX, y: pose.offsetY, halfX: ext[0], halfY: ext[1])
    }

    /// `wanted` moved to the closest place where it stands on the plate and keeps the packing margin to
    /// everything already `standing` there, or nil when there is none. Only spots right against another
    /// part are tried, so what is left free stays in one piece. Of equally close spots the one nearer the
    /// middle of the plate wins, which grows repeated copies into a cluster rather than a line.
    private static func freeSpot(_ standing: [Box], _ wanted: Box, plateW: Float, plateH: Float) -> Box? {
        let margin = PartPlacement.packMarginMm
        var best: Box?
        var bestNear = Int.max
        var bestMiddle = Int.max

        func consider(_ x: Float, _ y: Float) {
            // Compared in tenths of a millimetre, so rounding noise never decides between two spots.
            let near = Int((hypotf(x - wanted.x, y - wanted.y) * 10).rounded())
            let middle = Int((hypotf(x, y) * 10).rounded())
            if near > bestNear || (near == bestNear && middle >= bestMiddle) { return }
            guard abs(x) + wanted.halfX <= plateW / 2 + epsilonMm,
                  abs(y) + wanted.halfY <= plateH / 2 + epsilonMm else { return }
            let spot = Box(x: x, y: y, halfX: wanted.halfX, halfY: wanted.halfY)
            if standing.contains(where: spot.crowds) { return }
            best = spot
            bestNear = near
            bestMiddle = middle
        }

        consider(wanted.x, wanted.y)
        for other in standing {
            let dx = other.halfX + wanted.halfX + margin
            let dy = other.halfY + wanted.halfY + margin
            // Centred on the neighbour, or flush with either of its edges.
            for side: Float in [0, -1, 1] {
                let slideX = side * (other.halfX - wanted.halfX)
                let slideY = side * (other.halfY - wanted.halfY)
                consider(other.x + dx, other.y + slideY)
                consider(other.x - dx, other.y + slideY)
                consider(other.x + slideX, other.y + dy)
                consider(other.x + slideX, other.y - dy)
            }
        }
        return best
    }
}
