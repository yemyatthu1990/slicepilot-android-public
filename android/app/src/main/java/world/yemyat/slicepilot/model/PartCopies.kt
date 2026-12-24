package world.yemyat.slicepilot.model

import world.yemyat.slicepilot.preview.ModelTransform
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * "Print two of these": copies of a part on the plate.
 *
 * A copy is one more [MeshPart] behind the parts the file holds, pointing at the same triangles.
 * Everything that works per part - pose, skip, text, colours, the slicer's pose table - then works
 * per copy, and the mesh itself is never duplicated. The file's own parts stay first and keep
 * their index, because that index is how the slicer matches them to its objects.
 */
object PartCopies {
    /** Pieces one print can hold: the slicer's pose table ends there (kMaxPartPoses). */
    const val MAX_PARTS = 512

    /** Rounding slack when a part exactly fills the gap or the plate, in mm. */
    private const val EPSILON_MM = 1e-3f

    // -- the part list -----------------------------------------------------------------

    /** The file's own part that [index] is, or is a copy of. */
    fun sourceOf(
        parts: List<MeshPart>,
        index: Int,
    ): Int = parts.getOrNull(index)?.copyOf ?: index

    /** The file's part behind [index] and all its copies, in part order. */
    fun family(
        parts: List<MeshPart>,
        index: Int,
    ): List<Int> {
        val source = sourceOf(parts, index)
        return parts.indices.filter { sourceOf(parts, it) == source }
    }

    /** [mesh] with one more copy of part [index], as the last part. */
    fun add(
        mesh: MeshData,
        index: Int,
    ): MeshData {
        val parts = mesh.partsForRendering
        val source = sourceOf(parts, index)
        return mesh.withParts(numbered(parts + parts[source].copy(copyOf = source)))
    }

    /** [mesh] without the copy at [index]; what sat behind it moves up ([indexAfterRemoval]). */
    fun remove(
        mesh: MeshData,
        index: Int,
    ): MeshData = mesh.withParts(numbered(mesh.parts.filterIndexed { i, _ -> i != index }))

    /** The index part [index] has once [removed] is gone, or null for [removed] itself. */
    fun indexAfterRemoval(
        index: Int,
        removed: Int,
    ): Int? =
        when {
            index == removed -> null
            index > removed -> index - 1
            else -> index
        }

    /** "Cube", "Cube (2)", "Cube (3)": counted per source, so removing a copy leaves no gap. */
    private fun numbered(parts: List<MeshPart>): List<MeshPart> {
        val seen = HashMap<Int, Int>()
        return parts.map { part ->
            val source = part.copyOf ?: return@map part
            val number = (seen[source] ?: 1) + 1
            seen[source] = number
            part.copy(name = "${parts[source].name} ($number)")
        }
    }

    // -- the layout --------------------------------------------------------------------

    /** Several pieces are [printed] and all of them are the same part of the file. */
    fun isOneFamily(
        parts: List<MeshPart>,
        printed: Set<Int>,
    ): Boolean = printed.size > 1 && printed.all { sourceOf(parts, it) == sourceOf(parts, printed.first()) }

    /**
     * Poses for all of [parts] once the copy at their end has joined the plate, or null when
     * there is no room for it. [poses] covers the parts that were there before, and the copy is
     * turned and sized like part [like].
     *
     * A plate holding one part and its copies, none of them [handPlaced], is laid out afresh as
     * one centred block. On any other plate the copy goes to the closest free spot next to
     * [like] and nothing else moves; everything is packed again only when there is no such spot.
     */
    fun placeNew(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        like: Int,
        printed: Set<Int>,
        handPlaced: Boolean,
        plateW: Float,
        plateH: Float,
    ): List<ModelTransform>? {
        val pose = poses[like]
        val all = poses + pose
        if (handPlaced || !isOneFamily(parts, printed)) {
            val copy = parts.lastIndex
            val standing = printed.filter { it != copy }.map { boxOf(parts[it], all[it]) }
            val spot = freeSpot(standing, boxOf(parts[copy], pose), plateW, plateH)
            if (spot != null) return poses + pose.copy(offsetX = spot.x, offsetY = spot.y)
        }
        return blockPoses(parts, all, printed, plateW, plateH)
    }

    /**
     * [poses] with part [index] in [pose]. A part that grows or turns never runs into a copy: in a
     * block nobody touched ([handPlaced] false) the others are pushed aside, anywhere else the part
     * itself steps aside. Null when the plate has no room for that. Where a part is moved to is up
     * to the user.
     */
    fun withPose(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        index: Int,
        pose: ModelTransform,
        printed: Set<Int>,
        handPlaced: Boolean,
        plateW: Float,
        plateH: Float,
    ): List<ModelTransform>? {
        fun with(pose: ModelTransform) = poses.mapIndexed { i, current -> if (i == index) pose else current }

        val was = poses[index]
        val onlyMoved = pose == was.copy(offsetX = pose.offsetX, offsetY = pose.offsetY)
        if (onlyMoved || index !in printed) return with(pose)
        val moved = pose.offsetX != was.offsetX || pose.offsetY != was.offsetY
        if (handPlaced || moved || !isOneFamily(parts, printed)) {
            return clearOfCopies(parts, poses, index, was, pose, printed, plateW, plateH)?.let(::with)
        }
        return blockPoses(parts, with(pose), printed, plateW, plateH)
            // Too much for the plate already (a smaller printer was picked since): making a part
            // smaller is the way out, so it has to stay possible.
            ?: with(pose).takeIf { blockPoses(parts, poses, printed, plateW, plateH) == null }
    }

    /**
     * [poses] for a plate that gets part [index] back after it was left off: where it was, or next
     * to that when a copy stands there by now. Null when there is no free spot for it.
     */
    fun withPartBack(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        index: Int,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float,
    ): List<ModelTransform>? {
        val pose = clearOfCopies(parts, poses, index, null, poses[index], printed, plateW, plateH) ?: return null
        return poses.mapIndexed { i, current -> if (i == index) pose else current }
    }

    /**
     * [pose] for part [index], or the closest free spot to it when it would run into something it
     * stands clear of at [was] (null: it was not on the plate). Only where a copy is involved: how
     * close the parts of a file are to each other - or one inside the other - is the file's
     * business. Null when there is no free spot.
     */
    private fun clearOfCopies(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        index: Int,
        was: ModelTransform?,
        pose: ModelTransform,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float,
    ): ModelTransform? {
        val before = was?.let { boxOf(parts[index], it) }
        val wanted = boxOf(parts[index], pose)
        val others = printed.filter { it != index }.associateWith { boxOf(parts[it], poses[it]) }
        val runsIntoOne =
            others.any { (other, box) ->
                (parts[index].copyOf != null || parts[other].copyOf != null) &&
                    wanted.crowds(box) &&
                    before?.crowds(box) != true
            }
        if (!runsIntoOne) return pose
        return freeSpot(others.values, wanted, plateW, plateH)?.let { pose.copy(offsetX = it.x, offsetY = it.y) }
    }

    /**
     * What Reset means for part [index]. Only a part of a file with several parts has an authored
     * place to go back to, or next to when a copy stands there by now; a copy, or the one part of
     * its file, stays where it stands and loses its rotation, mirror and size.
     */
    fun resetPose(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        index: Int,
        printed: Set<Int>,
        plateW: Float,
        plateH: Float,
    ): ModelTransform {
        val was = poses[index]
        val here = ModelTransform(offsetX = was.offsetX, offsetY = was.offsetY)
        val authored = parts[index].copyOf == null && parts.count { it.copyOf == null } > 1
        if (!authored) return here
        val home = parts[index].poseAt(plateW, plateH)
        return clearOfCopies(parts, poses, index, was, home, printed, plateW, plateH) ?: here
    }

    /**
     * [included] packed into one block in the middle of the plate, as close to square as the
     * parts allow: four copies become 2 × 2 rather than a row of four. Rotation, mirror and size
     * stay as they are in [poses]. Null when the parts do not fit the plate together.
     */
    fun blockPoses(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        included: Set<Int>,
        plateW: Float,
        plateH: Float,
    ): List<ModelTransform>? {
        val margin = PartPlacement.PACK_MARGIN_MM
        val flags = List(parts.size) { it in included }
        val cells =
            included
                .filter { it in parts.indices }
                .map { parts[it].dimensionsMm(poses[it])[0] + margin }
                .sortedDescending()
        var best: List<ModelTransform>? = null
        var bestSize = Float.MAX_VALUE
        var rowWidth = 0f
        for (cell in cells) {
            rowWidth += cell
            // Packing reserves a gap behind every part; the last one in a row needs no room.
            if (rowWidth > plateW + margin + EPSILON_MM) break
            val packed =
                PartPlacement.packedSubsetPoses(
                    parts,
                    included,
                    plateW + margin + EPSILON_MM,
                    plateH + margin + EPSILON_MM,
                    margin,
                    poses,
                    rowWidth + EPSILON_MM,
                ) ?: continue
            val (w, d) = PartPlacement.unionFootprint(parts, packed, flags)
            // On a tie the wider block wins: two copies side by side, not one behind the other.
            if (max(w, d) <= bestSize + EPSILON_MM) {
                best = packed
                bestSize = max(w, d)
            }
        }
        val block = best ?: return null
        val b = PartPlacement.unionBounds(parts, block, flags) ?: return null
        val cx = (b[0] + b[2]) / 2f
        val cy = (b[1] + b[3]) / 2f
        return block.mapIndexed { i, pose -> if (flags[i]) pose.nudged(-cx, -cy) else pose }
    }

    /**
     * [poses] with every copy in [included] moved to the closest free spot next to its source,
     * for a layout that only says where the file's own parts go (switching build plates).
     */
    fun placeCopies(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        included: Set<Int>,
        plateW: Float,
        plateH: Float,
    ): List<ModelTransform> {
        val (copies, own) = included.filter { it in parts.indices }.sorted().partition { parts[it].copyOf != null }
        val out = poses.toMutableList()
        val standing = own.mapTo(ArrayList()) { boxOf(parts[it], out[it]) }
        for (copy in copies) {
            val source = out[sourceOf(parts, copy)]
            val wanted = boxOf(parts[copy], out[copy].copy(offsetX = source.offsetX, offsetY = source.offsetY))
            val spot =
                freeSpot(standing, wanted, plateW, plateH)
                    ?: return blockPoses(parts, out, included, plateW, plateH) ?: linedUp(parts, out, own, copies)
            out[copy] = out[copy].copy(offsetX = spot.x, offsetY = spot.y)
            standing.add(spot)
        }
        return out
    }

    /**
     * More copies than this plate holds (a smaller printer was picked since): in a row to the
     * right of the file's parts, past the edge. Print setup then says "too big" instead of
     * slicing copies that stand inside one another.
     */
    private fun linedUp(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        own: List<Int>,
        copies: List<Int>,
    ): List<ModelTransform> {
        val out = poses.toMutableList()
        var right = own.maxOfOrNull { boxOf(parts[it], out[it]).let { box -> box.x + box.halfX } } ?: 0f
        for (copy in copies) {
            val box = boxOf(parts[copy], out[copy])
            val x = right + PartPlacement.PACK_MARGIN_MM + box.halfX
            out[copy] = out[copy].copy(offsetX = x, offsetY = 0f)
            right = x + box.halfX
        }
        return out
    }

    /** The rectangle a part covers on the plate, in mm from the plate centre. */
    private class Box(
        val x: Float,
        val y: Float,
        val halfX: Float,
        val halfY: Float,
    ) {
        /** Closer to [other] than the packing margin, or right through it. */
        fun crowds(other: Box): Boolean =
            abs(x - other.x) < halfX + other.halfX + PartPlacement.PACK_MARGIN_MM - EPSILON_MM &&
                abs(y - other.y) < halfY + other.halfY + PartPlacement.PACK_MARGIN_MM - EPSILON_MM
    }

    private fun boxOf(
        part: MeshPart,
        pose: ModelTransform,
    ): Box {
        val ext = part.footprint(pose)
        return Box(pose.offsetX, pose.offsetY, ext[0], ext[1])
    }

    /**
     * [wanted] moved to the closest place where it stands on the plate and keeps the packing
     * margin to everything already [standing] there, or null when there is none. Only spots right
     * against another part are tried, so what is left free stays in one piece. Of equally close
     * spots the one nearer the middle of the plate wins, which grows repeated copies into a
     * cluster rather than a line.
     */
    private fun freeSpot(
        standing: Collection<Box>,
        wanted: Box,
        plateW: Float,
        plateH: Float,
    ): Box? {
        val margin = PartPlacement.PACK_MARGIN_MM
        var best: Box? = null
        var bestNear = Int.MAX_VALUE
        var bestMiddle = Int.MAX_VALUE

        fun consider(
            x: Float,
            y: Float,
        ) {
            // Compared in tenths of a millimetre, so rounding noise never decides between two spots.
            val near = (hypot(x - wanted.x, y - wanted.y) * 10f).roundToInt()
            val middle = (hypot(x, y) * 10f).roundToInt()
            if (near > bestNear || (near == bestNear && middle >= bestMiddle)) return
            val onPlate =
                abs(x) + wanted.halfX <= plateW / 2f + EPSILON_MM && abs(y) + wanted.halfY <= plateH / 2f + EPSILON_MM
            if (!onPlate) return
            val spot = Box(x, y, wanted.halfX, wanted.halfY)
            if (standing.any(spot::crowds)) return
            best = spot
            bestNear = near
            bestMiddle = middle
        }

        consider(wanted.x, wanted.y)
        for (box in standing) {
            val dx = box.halfX + wanted.halfX + margin
            val dy = box.halfY + wanted.halfY + margin
            // Centred on the neighbour, or flush with either of its edges.
            for (side in floatArrayOf(0f, -1f, 1f)) {
                val slideX = side * (box.halfX - wanted.halfX)
                val slideY = side * (box.halfY - wanted.halfY)
                consider(box.x + dx, box.y + slideY)
                consider(box.x - dx, box.y + slideY)
                consider(box.x + slideX, box.y + dy)
                consider(box.x + slideX, box.y - dy)
            }
        }
        return best
    }
}
