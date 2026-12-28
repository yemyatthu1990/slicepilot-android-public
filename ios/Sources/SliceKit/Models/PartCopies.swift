//
//  PartCopies.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/PartCopies.kt`.
//

import Foundation

/// "Print two of these": copies of a part on the plate, and where on the plate a copy or another model goes.
///
/// A copy is one more ``MeshPart`` behind the parts the files hold, pointing at the same triangles.
/// Everything that works per part - pose, skip, text, colours, the slicer's pose table - then works per
/// copy, and the mesh itself is never duplicated. The files' own parts stay first and keep their index,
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

    /// `mesh` with one more copy of part `index`, in its colour, as the last part.
    public static func adding(copyOf index: Int, to mesh: MeshData) -> MeshData {
        var parts = mesh.partsForRendering
        let source = source(of: index, in: parts)
        var copy = parts[source]
        copy.copyOf = source
        copy.filament = parts[index].filament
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
    static func numbered(_ parts: [MeshPart]) -> [MeshPart] {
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

    /// Several pieces are `printed` and none of them has a place next to another: from each file it is one
    /// part, and its copies. Such pieces can be laid out in any order; how the parts of one file stand to
    /// each other can mean something, so those are kept together.
    public static func areLoose(_ parts: [MeshPart], printed: Set<Int>) -> Bool {
        printed.count > 1 && byFile(printed.sorted(), in: parts).allSatisfy { file in
            file.allSatisfy { source(of: $0, in: parts) == source(of: file[0], in: parts) }
        }
    }

    /// `indices` in one list per file they are from, in the order of the files.
    static func byFile(_ indices: [Int], in parts: [MeshPart]) -> [[Int]] {
        Dictionary(grouping: indices) { parts[$0].file }.sorted { $0.key < $1.key }.map(\.value)
    }

    /// Poses for all of `parts` once the copy at their end has joined the plate, or nil when there is no
    /// room for it. `poses` covers the parts that were there before, and the copy is turned and sized
    /// like part `like`.
    ///
    /// A plate of loose pieces (``areLoose(_:printed:)``), none of them `handPlaced`, is laid out afresh
    /// as one centred block. On any other plate the copy goes to the closest free spot next to `like` and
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
        if handPlaced || !areLoose(parts, printed: printed) {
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

    /// Poses for all of `parts` once another model has joined the plate, or nil when there is no room for
    /// it. In `poses` the parts from before are where they stand, and the `added` ones are laid out among
    /// themselves; they stay together like that.
    ///
    /// A plate nobody arranged by hand is laid out afresh: loose pieces (``areLoose(_:printed:)``) as one
    /// block, and anything else with the new model where it makes for the most compact, centred layout. On
    /// a `handPlaced` plate the model takes the free spot closest to the middle and nothing else moves.
    /// Everything is packed piece by piece only when the model does not fit otherwise.
    public static func placingModel(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        added: Set<Int>,
        printed: Set<Int>,
        handPlaced: Bool,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        let shown = printed.sorted()
        let standing = shown.filter { !added.contains($0) }.map { box(parts[$0], poses[$0]) }
        guard !standing.isEmpty,
              let model = around(shown.filter { added.contains($0) }.map { box(parts[$0], poses[$0]) })
        else { return poses }
        if handPlaced || !areLoose(parts, printed: printed) {
            let spot = handPlaced
                ? freeSpot(standing, model, plateW: plateW, plateH: plateH)
                : compactSpot(standing, model, plateW: plateW, plateH: plateH)
            if let spot {
                let next = poses.enumerated().map { i, pose in
                    added.contains(i) ? pose.nudged(spot.x - model.x, spot.y - model.y) : pose
                }
                return handPlaced ? next : centred(parts, next, printed: printed)
            }
        }
        return blockPoses(parts, poses, included: printed, plateW: plateW, plateH: plateH)
    }

    /// `poses` after something left a plate nobody arranged by hand: loose pieces close up into a block
    /// again, and anything else moves back to the middle as it is.
    public static func closingUp(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        printed: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform] {
        let block = areLoose(parts, printed: printed)
            ? blockPoses(parts, poses, included: printed, plateW: plateW, plateH: plateH)
            : nil
        return block ?? centred(parts, poses, printed: printed)
    }

    /// `poses` with everything `printed` slid, as it is, to the middle of the plate.
    private static func centred(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        printed: Set<Int>
    ) -> [ModelTransform] {
        guard let all = around(printed.map { box(parts[$0], poses[$0]) }) else { return poses }
        return poses.enumerated().map { i, pose in printed.contains(i) ? pose.nudged(-all.x, -all.y) : pose }
    }

    /// `poses` with part `index` in `pose`. A part that grows or turns never runs into a copy or another
    /// model: among loose pieces nobody touched (`handPlaced` false) the others are pushed aside, anywhere
    /// else the part itself steps aside. Nil when the plate has no room for that. Where a part is moved to
    /// is up to the user.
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
        if handPlaced || moved || !areLoose(parts, printed: printed) {
            guard let clear = clearOfOthers(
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
    /// when something stands there by now. Nil when there is no free spot for it.
    public static func bringingBack(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        index: Int,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform]? {
        guard let pose = clearOfOthers(
            parts, poses, index: index, was: nil, pose: poses[index], printed: printed, plateW: plateW, plateH: plateH
        ) else { return nil }
        var next = poses
        next[index] = pose
        return next
    }

    /// `pose` for part `index`, or the closest free spot to it when it would run into something it stands
    /// clear of at `was` (nil: it was not on the plate). That goes for copies and for other files: how close
    /// the parts of one file are to each other - or one inside the other - is the file's business. Nil when
    /// there is no free spot.
    private static func clearOfOthers(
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
            (parts[index].copyOf != nil || parts[other].copyOf != nil || parts[index].file != parts[other].file)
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
    /// to go back to, or next to when a copy stands there by now; a copy, the one part of its file, or a
    /// part next to another file stays where it stands and loses its rotation, mirror and size.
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
        guard parts[index].copyOf == nil, parts.filter({ $0.copyOf == nil }).count > 1, !parts.fromSeveralFiles
        else { return here }
        let own = printed.filter { parts[$0].copyOf == nil }.union([index])
        let home = PartPlacement.homePoses(parts, plateW: plateW, plateH: plateH, included: own)[index]
        return clearOfOthers(
            parts, poses, index: index, was: was, pose: home, printed: printed, plateW: plateW, plateH: plateH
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

    /// `poses` for a layout that only says where the parts of the first file in `included` go (switching
    /// build plates): every other file moves, as it is laid out, to the closest free spot, and every copy to
    /// the closest one next to its source.
    static func placingRest(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        included: Set<Int>,
        plateW: Float,
        plateH: Float
    ) -> [ModelTransform] {
        let shown = parts.indices.filter { included.contains($0) }
        let files = byFile(shown.filter { parts[$0].copyOf == nil }, in: parts)
        let copies = shown.filter { parts[$0].copyOf != nil }
        let first = files.first ?? []
        var out = poses
        var standing = first.map { box(parts[$0], out[$0]) }

        /// Moves `pieces` together to the free spot closest to where they are; false when there is none.
        func settle(_ pieces: [Int]) -> Bool {
            guard let wanted = around(pieces.map { box(parts[$0], out[$0]) }) else { return true }
            guard let spot = freeSpot(standing, wanted, plateW: plateW, plateH: plateH) else { return false }
            for i in pieces {
                out[i] = out[i].nudged(spot.x - wanted.x, spot.y - wanted.y)
                standing.append(box(parts[i], out[i]))
            }
            return true
        }

        func settleCopy(_ copy: Int) -> Bool {
            let original = out[source(of: copy, in: parts)]
            out[copy].offsetX = original.offsetX
            out[copy].offsetY = original.offsetY
            return settle([copy])
        }

        if files.dropFirst().allSatisfy({ settle($0) }), copies.allSatisfy({ settleCopy($0) }) { return out }
        return blockPoses(parts, out, included: included, plateW: plateW, plateH: plateH)
            ?? linedUp(parts, out, first: first, others: files.dropFirst().flatMap { $0 } + copies)
    }

    /// More than this plate holds (a smaller printer was picked since): the `others` in a row to the right
    /// of the `first` file's parts, past the edge. Print setup then says "too big" instead of slicing
    /// pieces that stand inside one another.
    private static func linedUp(
        _ parts: [MeshPart],
        _ poses: [ModelTransform],
        first: [Int],
        others: [Int]
    ) -> [ModelTransform] {
        var out = poses
        var right = first.map { box(parts[$0], out[$0]) }.map { $0.x + $0.halfX }.max() ?? 0
        for i in others {
            let halfX = box(parts[i], out[i]).halfX
            out[i].offsetX = right + PartPlacement.packMarginMm + halfX
            out[i].offsetY = 0
            right = out[i].offsetX + halfX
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

    /// The rectangle around all `boxes`, or nil when there are none.
    private static func around(_ boxes: [Box]) -> Box? {
        guard let left = boxes.map({ $0.x - $0.halfX }).min(), let right = boxes.map({ $0.x + $0.halfX }).max(),
              let front = boxes.map({ $0.y - $0.halfY }).min(), let back = boxes.map({ $0.y + $0.halfY }).max()
        else { return nil }
        return Box(x: (left + right) / 2, y: (front + back) / 2, halfX: (right - left) / 2, halfY: (back - front) / 2)
    }

    /// In tenths of a millimetre, so rounding noise never decides between two spots.
    private static func tenths(_ mm: Float) -> Int { Int((mm * 10).rounded()) }

    /// `wanted` moved to the closest place where it stands on the plate and keeps the packing margin to
    /// everything already `standing` there, or nil when there is none. Of equally close spots the one
    /// nearer the middle of the plate wins, which grows repeated copies into a cluster rather than a line.
    private static func freeSpot(_ standing: [Box], _ wanted: Box, plateW: Float, plateH: Float) -> Box? {
        var best: Box?
        var bestNear = Int.max
        var bestMiddle = Int.max
        forEachSpot(around: standing, for: wanted) { spot in
            let near = tenths(hypotf(spot.x - wanted.x, spot.y - wanted.y))
            let middle = tenths(hypotf(spot.x, spot.y))
            guard near < bestNear || (near == bestNear && middle < bestMiddle),
                  abs(spot.x) + spot.halfX <= plateW / 2 + epsilonMm,
                  abs(spot.y) + spot.halfY <= plateH / 2 + epsilonMm,
                  !standing.contains(where: spot.crowds)
            else { return }
            best = spot
            bestNear = near
            bestMiddle = middle
        }
        return best
    }

    /// Where next to `standing` a model of `wanted`'s size makes for the most compact layout, when that
    /// layout can still slide as a whole: it has to be no larger than the plate, not on it. Of equally
    /// compact spots the one nearer the middle of the layout wins.
    private static func compactSpot(_ standing: [Box], _ wanted: Box, plateW: Float, plateH: Float) -> Box? {
        guard let block = around(standing) else { return nil }
        var best: Box?
        var bestSize = Int.max
        var bestMiddle = Int.max
        forEachSpot(around: standing, for: wanted) { spot in
            guard let both = around([block, spot]) else { return }
            let size = tenths(max(both.halfX, both.halfY) * 2)
            let middle = tenths(hypotf(spot.x - block.x, spot.y - block.y))
            guard size < bestSize || (size == bestSize && middle < bestMiddle),
                  both.halfX * 2 <= plateW + epsilonMm,
                  both.halfY * 2 <= plateH + epsilonMm,
                  !standing.contains(where: spot.crowds)
            else { return }
            best = spot
            bestSize = size
            bestMiddle = middle
        }
        return best
    }

    /// The spots worth trying for `wanted`: where it is, and right against each side of everything
    /// `standing`, centred on that neighbour or flush with either of its edges. Nothing further away, so
    /// what is left free stays in one piece.
    private static func forEachSpot(around standing: [Box], for wanted: Box, _ consider: (Box) -> Void) {
        func at(_ x: Float, _ y: Float) {
            consider(Box(x: x, y: y, halfX: wanted.halfX, halfY: wanted.halfY))
        }
        at(wanted.x, wanted.y)
        for box in standing {
            let dx = box.halfX + wanted.halfX + PartPlacement.packMarginMm
            let dy = box.halfY + wanted.halfY + PartPlacement.packMarginMm
            for side: Float in [0, -1, 1] {
                let slideX = side * (box.halfX - wanted.halfX)
                let slideY = side * (box.halfY - wanted.halfY)
                at(box.x + dx, box.y + slideY)
                at(box.x - dx, box.y + slideY)
                at(box.x + slideX, box.y + dy)
                at(box.x + slideX, box.y - dy)
            }
        }
    }
}
