package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.preview.ModelTransform
import kotlin.math.abs

/**
 * Copies of a part on the plate. What has to hold: a copy costs no geometry, the file's own
 * parts keep their index, and no layout the app makes ever puts two pieces on the same spot.
 */
class PartCopiesTest {
    private val plate = 256f

    private fun part(
        name: String,
        width: Float = 20f,
        depth: Float = 20f,
        x: Float = 0f,
        y: Float = 0f,
        range: Int = 0,
        file: Int = 0,
    ) = MeshPart(
        name = name,
        vertexOffset = range * 8,
        vertexCount = 8,
        indexOffset = range * 36,
        indexCount = 36,
        minX = x,
        minY = y,
        minZ = 0f,
        maxX = x + width,
        maxY = y + depth,
        maxZ = 10f,
        file = file,
    )

    private fun meshOf(vararg parts: MeshPart) =
        MeshData(
            positions = FloatArray(24 * parts.size.coerceAtLeast(1)),
            normals = FloatArray(24 * parts.size.coerceAtLeast(1)),
            indices = IntArray(36 * parts.size.coerceAtLeast(1)),
            minX = 0f,
            minY = 0f,
            minZ = 0f,
            maxX = 20f,
            maxY = 20f,
            maxZ = 10f,
            parts = parts.toList(),
        )

    private class Plate(
        val mesh: MeshData,
        val poses: List<ModelTransform>,
    )

    /** One tap on "+" for part [index], the way the view model does it; null when refused. */
    private fun Plate.plus(
        index: Int = mesh.partsForRendering.lastIndex,
        handPlaced: Boolean = false,
        skipped: Set<Int> = emptySet(),
        size: Float = plate,
    ): Plate? {
        val next = PartCopies.add(mesh, index)
        val printed = next.parts.indices.filterTo(HashSet()) { it !in skipped }
        return PartCopies
            .placeNew(next.parts, poses, index, printed, handPlaced, size, size)
            ?.let { Plate(next, it) }
    }

    /** Another model on the plate, the way the view model does it: laid out by itself first; null when refused. */
    private fun Plate.withModel(
        vararg model: MeshPart,
        handPlaced: Boolean = false,
        skipped: Set<Int> = emptySet(),
        size: Float = plate,
    ): Plate? {
        val parts = mesh.partsForRendering + model
        val added = (parts.size - model.size until parts.size).toSet()
        val alone = PartPlacement.centerPartsOnPlate(parts, added, size, size, poses + model.map { ModelTransform() })
        return PartCopies
            .placeModel(parts, alone, added, parts.indices.toSet() - skipped, handPlaced, size, size)
            ?.let { Plate(mesh.withParts(parts), it) }
    }

    private fun assertInTheMiddle(p: Plate) {
        val b = PartPlacement.unionBounds(p.mesh.parts, p.poses)!!
        assertEquals("left and right", 0f, b[0] + b[2], 0.05f)
        assertEquals("front and back", 0f, b[1] + b[3], 0.05f)
    }

    private fun assertStandsFree(
        parts: List<MeshPart>,
        poses: List<ModelTransform>,
        size: Float = plate,
        printed: Set<Int> = parts.indices.toSet(),
    ) {
        assertEquals(parts.size, poses.size)
        for (i in printed) {
            assertEquals("part $i sticks out of the plate", 0f, parts[i].overhangMm(poses[i], size, size), 0.01f)
            for (j in printed) {
                if (j <= i) continue
                val a = parts[i].footprint(poses[i])
                val b = parts[j].footprint(poses[j])
                val gapX = abs(poses[i].offsetX - poses[j].offsetX) - a[0] - b[0]
                val gapY = abs(poses[i].offsetY - poses[j].offsetY) - a[1] - b[1]
                assertTrue("parts $i and $j are ${maxOf(gapX, gapY)} mm apart", maxOf(gapX, gapY) >= PartPlacement.PACK_MARGIN_MM - 0.01f)
            }
        }
    }

    // -- the part list -----------------------------------------------------------------

    @Test
    fun aCopyPointsAtTheSameTrianglesAndLeavesTheFilePartsAlone() {
        val mesh = meshOf(part("lid"), part("box", x = 40f, range = 1))
        val next = PartCopies.add(mesh, 0)
        assertEquals(mesh.parts, next.parts.take(2))
        val copy = next.parts[2]
        assertEquals("lid (2)", copy.name)
        assertEquals(0, copy.copyOf)
        assertEquals(mesh.parts[0].indexOffset, copy.indexOffset)
        assertEquals(mesh.parts[0].indexCount, copy.indexCount)
        assertSame(mesh.positions, next.positions)
        assertSame(mesh.indices, next.indices)
        assertTrue(next.sharesGeometryWith(mesh))
    }

    @Test
    fun aCopyOfACopyStillNamesTheFilePart() {
        val twice = PartCopies.add(PartCopies.add(meshOf(part("cube")), 0), 1)
        assertEquals(listOf("cube", "cube (2)", "cube (3)"), twice.parts.map { it.name })
        assertEquals(listOf(null, 0, 0), twice.parts.map { it.copyOf })
        assertEquals(listOf(0, 1, 2), PartCopies.family(twice.parts, 2))
    }

    @Test
    fun aMeshWithoutAPartTableCanBeCopiedToo() {
        // The Kotlin STL reader leaves the part list empty; the whole mesh is then the part.
        val plain = MeshData(FloatArray(24), FloatArray(24), IntArray(36), 0f, 0f, 0f, 20f, 20f, 10f)
        val next = PartCopies.add(plain, 0)
        assertEquals(2, next.parts.size)
        assertEquals(36, next.parts[1].indexCount)
        assertEquals(20f, next.parts[1].maxX, 0f)
    }

    @Test
    fun removingACopyClosesTheGapInTheNumbers() {
        var mesh = meshOf(part("lid"), part("box", x = 40f, range = 1))
        mesh = PartCopies.add(mesh, 0)
        mesh = PartCopies.add(mesh, 1)
        mesh = PartCopies.add(mesh, 0)
        assertEquals(listOf("lid", "box", "lid (2)", "box (2)", "lid (3)"), mesh.parts.map { it.name })
        val left = PartCopies.remove(mesh, 2)
        assertEquals(listOf("lid", "box", "box (2)", "lid (2)"), left.parts.map { it.name })
        assertEquals(listOf(null, null, 1, 0), left.parts.map { it.copyOf })
        assertEquals(listOf(0, 1, null, 2, 3), (0..4).map { PartCopies.indexAfterRemoval(it, 2) })
    }

    @Test
    fun thePoseRowTellsTheSlicerWhatACopyRepeats() {
        val mesh = PartCopies.add(meshOf(part("lid"), part("box", x = 40f, range = 1)), 1)
        val rows = PartPlacement.poseRows(mesh, List(3) { ModelTransform() }, skipped = setOf(0))!!
        assertEquals(3 * MeshPart.POSE_ROW_FLOATS, rows.size)
        val print = ModelTransform.ARRAY_SIZE
        assertEquals(listOf(0f, 1f, 1f), (0..2).map { rows[it * MeshPart.POSE_ROW_FLOATS + print] })
        assertEquals(listOf(-1f, -1f, 1f), (0..2).map { rows[it * MeshPart.POSE_ROW_FLOATS + print + 1] })
    }

    // -- the layout --------------------------------------------------------------------

    @Test
    fun aCentredModelAndItsCopyStandSideBySideInTheMiddle() {
        val two = Plate(meshOf(part("cube")), listOf(ModelTransform())).plus()!!
        assertStandsFree(two.mesh.parts, two.poses)
        assertEquals(-11.5f, two.poses[0].offsetX, 0.01f)
        assertEquals(11.5f, two.poses[1].offsetX, 0.01f)
        assertEquals(0f, two.poses[0].offsetY, 0.01f)
        assertEquals(0f, two.poses[1].offsetY, 0.01f)
    }

    @Test
    fun copiesGrowIntoASquareNotARow() {
        var p = Plate(meshOf(part("cube")), listOf(ModelTransform()))
        repeat(8) { p = p.plus()!! }
        assertStandsFree(p.mesh.parts, p.poses)
        val (w, d) = PartPlacement.unionFootprint(p.mesh.parts, p.poses)
        assertEquals(66f, w, 0.01f)
        assertEquals(66f, d, 0.01f)
    }

    @Test
    fun aCopyKeepsTheTurnAndSizeOfTheOneItCameFrom() {
        val posed = ModelTransform(rotZ = 90f, mirrorX = true, scaleX = 2f, scaleY = 2f, scaleZ = 2f)
        val two = Plate(meshOf(part("bar", width = 40f, depth = 10f)), listOf(posed)).plus()!!
        assertStandsFree(two.mesh.parts, two.poses)
        assertEquals(posed, two.poses[1].copy(offsetX = 0f, offsetY = 0f))
    }

    @Test
    fun aModelPlacedByHandStaysPutAndGetsItsCopyNextToIt() {
        val corner = ModelTransform(offsetX = -100f, offsetY = -100f)
        val two = Plate(meshOf(part("cube")), listOf(corner)).plus(handPlaced = true)!!
        assertEquals(corner, two.poses[0])
        assertStandsFree(two.mesh.parts, two.poses)
        assertEquals(-77f, two.poses[1].offsetX, 0.01f)
        assertEquals(-100f, two.poses[1].offsetY, 0.01f)
    }

    @Test
    fun aCopyInAFileWithSeveralPartsMovesNothingElse() {
        val mesh = meshOf(part("lid", x = 100f, y = 100f), part("box", x = 123f, y = 100f, range = 1))
        val authored = PartPlacement.defaultPoses(mesh, plate, plate)
        var p = Plate(mesh, authored)
        repeat(5) { p = p.plus(index = 0)!! }
        assertEquals(authored, p.poses.take(2))
        assertStandsFree(p.mesh.parts, p.poses)
    }

    @Test
    fun aSkippedPieceTakesNoRoom() {
        val mesh = meshOf(part("lid"), part("slab", width = 250f, depth = 250f, range = 1))
        val poses = listOf(ModelTransform(), ModelTransform())
        val p = Plate(mesh, poses).plus(index = 0, skipped = setOf(1))!!
        assertStandsFree(p.mesh.parts, p.poses, printed = setOf(0, 2))
        assertEquals(ModelTransform(), p.poses[1])
    }

    @Test
    fun everythingIsPackedAgainWhenThereIsNoFreeSpotLeft() {
        // 100 mm in the middle of a 256 mm plate leaves 78 mm on each side: too little for a
        // second one, although two fit next to each other once the first moves over.
        val two = Plate(meshOf(part("tile", 100f, 100f)), listOf(ModelTransform(offsetX = 1f))).plus(handPlaced = true)!!
        assertStandsFree(two.mesh.parts, two.poses)
    }

    @Test
    fun twoPartsThatFillThePlateExactlyStillFit() {
        val two = Plate(meshOf(part("half", 126.5f, 256f)), listOf(ModelTransform())).plus()
        assertNotNull(two)
        assertStandsFree(two!!.mesh.parts, two.poses)
        assertNull(Plate(meshOf(part("half", 126.6f, 256f)), listOf(ModelTransform())).plus())
    }

    @Test
    fun aFullPlateRefusesAnotherCopy() {
        var p: Plate = Plate(meshOf(part("tile", 80f, 80f)), listOf(ModelTransform()))
        var made = 1
        while (true) {
            p = p.plus() ?: break
            made++
            assertStandsFree(p.mesh.parts, p.poses)
        }
        assertEquals(9, made)
    }

    @Test
    fun aCopyThatGrowsPushesTheOthersAside() {
        val two = Plate(meshOf(part("tile", 100f, 100f)), listOf(ModelTransform())).plus()!!
        val printed = setOf(0, 1)
        val bigger = two.poses[1].scaled(1.4f)
        val grown = PartCopies.withPose(two.mesh.parts, two.poses, 1, bigger, printed, false, plate, plate)!!
        assertStandsFree(two.mesh.parts, grown)
        assertEquals(1.4f, grown[1].scaleX, 1e-4f)
        assertEquals(1f, grown[0].scaleX, 0f)
        // 100 + 3 + 160 mm is more than the plate: refused rather than overlapped.
        assertNull(PartCopies.withPose(two.mesh.parts, two.poses, 1, two.poses[1].scaled(1.6f), printed, false, plate, plate))
    }

    @Test
    fun copiesTooBigForANewPrinterCanStillBeMadeSmaller() {
        // Two 120 mm tiles on the 256 mm plate, then a 180 mm printer is picked.
        val two = Plate(meshOf(part("tile", 120f, 120f)), listOf(ModelTransform())).plus()!!
        val printed = setOf(0, 1)
        val smaller = PartCopies.withPose(two.mesh.parts, two.poses, 1, two.poses[1].scaled(0.8f), printed, false, 180f, 180f)
        assertEquals(0.8f, smaller!![1].scaleX, 1e-4f)
        // Small enough for the plate again: laid out properly.
        val fits = PartCopies.withPose(two.mesh.parts, smaller, 1, smaller[1].scaled(0.4f), printed, false, 180f, 180f)!!
        assertStandsFree(two.mesh.parts, fits, size = 180f)
    }

    @Test
    fun movingACopyLeavesTheRestWhereItIs() {
        val two = Plate(meshOf(part("cube")), listOf(ModelTransform())).plus()!!
        val moved = two.poses[1].nudged(5f, 0f)
        val next = PartCopies.withPose(two.mesh.parts, two.poses, 1, moved, setOf(0, 1), false, plate, plate)
        assertEquals(listOf(two.poses[0], moved), next)
        // And once a plate is hand-placed, turning a copy does not rearrange it either.
        val turned = moved.copy(rotZ = 45f)
        val kept = PartCopies.withPose(two.mesh.parts, next!!, 1, turned, setOf(0, 1), true, plate, plate)
        assertEquals(listOf(two.poses[0], turned), kept)
        // Closer than the app would put it is fine too, when that is where it was moved.
        val touching = two.poses[1].nudged(-3f, 0f)
        val close = PartCopies.withPose(two.mesh.parts, two.poses, 1, touching, setOf(0, 1), true, plate, plate)
        assertEquals(listOf(two.poses[0], touching), close)
    }

    @Test
    fun aCopyThatTurnsIntoItsNeighbourStepsAside() {
        val mesh = meshOf(part("lid", 40f, 30f, x = 100f, y = 100f), part("box", x = 143f, y = 100f, range = 1))
        val p = Plate(mesh, PartPlacement.defaultPoses(mesh, plate, plate)).plus(index = 0)!!
        val next = PartCopies.withPose(p.mesh.parts, p.poses, 2, p.poses[2].copy(rotZ = 90f), setOf(0, 1, 2), false, plate, plate)!!
        assertEquals(p.poses.take(2), next.take(2))
        assertEquals(90f, next[2].rotZ, 0f)
        assertStandsFree(p.mesh.parts, next)
    }

    @Test
    fun aHandPlacedCopyThatGrowsStepsAsideWhileThereIsRoom() {
        val corner = ModelTransform(offsetX = -100f, offsetY = -100f)
        val two = Plate(meshOf(part("cube")), listOf(corner)).plus(handPlaced = true)!!
        val printed = setOf(0, 1)
        val grown = PartCopies.withPose(two.mesh.parts, two.poses, 1, two.poses[1].scaled(2f), printed, true, plate, plate)!!
        assertEquals(corner, grown[0])
        assertStandsFree(two.mesh.parts, grown)
        assertNull(PartCopies.withPose(two.mesh.parts, two.poses, 1, two.poses[1].scaled(12f), printed, true, plate, plate))
    }

    @Test
    fun partsOfTheFileMayStandAsCloseAsTheyLike() {
        val mesh = meshOf(part("lid", x = 100f, y = 100f), part("bar", 10f, 40f, x = 123f, y = 90f, range = 1))
        val p = Plate(mesh, PartPlacement.defaultPoses(mesh, plate, plate)).plus(index = 0)!!
        val turned = p.poses[1].copy(rotZ = 90f)
        val next = PartCopies.withPose(p.mesh.parts, p.poses, 1, turned, setOf(0, 1, 2), false, plate, plate)!!
        assertEquals(listOf(p.poses[0], turned, p.poses[2]), next)
    }

    @Test
    fun aPartThatComesBackStandsNextToTheCopyInItsPlace() {
        // Without the box, the lid and its copies are laid out in the middle, where the box was.
        val mesh = meshOf(part("lid", x = 100f), part("box", x = 40f, range = 1))
        var p = Plate(mesh, listOf(ModelTransform(), ModelTransform()))
        repeat(3) { p = p.plus(index = 0, skipped = setOf(1))!! }
        val all = p.mesh.parts.indices.toSet()
        val back = PartCopies.withPartBack(p.mesh.parts, p.poses, 1, all, plate, plate)!!
        assertStandsFree(p.mesh.parts, back)
        assertEquals(p.poses.filterIndexed { i, _ -> i != 1 }, back.filterIndexed { i, _ -> i != 1 })
        // Nothing in the way: exactly where it was. No room at all: the caller lays the plate out again.
        val free = p.poses.mapIndexed { i, pose -> if (i == 1) pose.nudged(90f, 90f) else pose }
        assertEquals(free, PartCopies.withPartBack(p.mesh.parts, free, 1, all, plate, plate))
        assertNull(PartCopies.withPartBack(p.mesh.parts, p.poses, 1, all, 44f, 44f))
    }

    @Test
    fun resetSendsOnlyAnAuthoredPartBackToItsPlaceInTheFile() {
        val here = ModelTransform(rotX = 90f, scaleX = 2f, scaleY = 2f, scaleZ = 2f, offsetX = 30f, offsetY = -7f)

        fun reset(
            parts: List<MeshPart>,
            index: Int,
        ) = PartCopies.resetPose(parts, parts.map { here }, index, parts.indices.toSet(), plate, plate)

        val several = PartCopies.add(meshOf(part("lid", x = 100f), part("box", x = 40f, range = 1)), 0).parts
        assertEquals(several[0].poseAt(plate, plate), reset(several, 0))
        val inPlace = ModelTransform(offsetX = 30f, offsetY = -7f)
        assertEquals(inPlace, reset(several, 2))
        // An STL authored around its own origin would land in the corner of the plate.
        assertEquals(inPlace, reset(PartCopies.add(meshOf(part("cube")), 0).parts, 0))
    }

    @Test
    fun resetSendsAPartBackToWhereItStoodOnThisPlate() {
        val moved = ModelTransform(rotZ = 45f, offsetX = 30f, offsetY = -7f)
        // Made for a plate this one is smaller than, so the app moved the layout to the middle.
        val wide = meshOf(part("lid", x = 60f, y = 60f), part("box", x = 245f, y = 60f, range = 1)).parts
        val home = PartPlacement.homePoses(wide, 220f, 220f)
        assertEquals(home[1], PartCopies.resetPose(wide, listOf(home[0], moved), 1, setOf(0, 1), 220f, 220f))
        // The second plate of a file stands beside the first, far away from this one.
        val plates = meshOf(part("lid", x = 100f), part("box", x = 420f, range = 1), part("pin", x = 460f, range = 2)).parts
        val second = PartPlacement.centerPartsOnPlate(plates, setOf(1, 2), plate, plate)
        assertEquals(second[2], PartCopies.resetPose(plates, second.dropLast(1) + moved, 2, setOf(1, 2), plate, plate))
    }

    @Test
    fun resetGoesNextToACopyThatTookThePlace() {
        val mesh = meshOf(part("lid", x = 100f, y = 100f), part("box", x = 123f, y = 100f, range = 1))
        val home = PartPlacement.defaultPoses(mesh, plate, plate)
        var p = Plate(mesh, listOf(home[0].copy(offsetX = 90f, offsetY = 90f), home[1]))
        repeat(2) { p = p.plus(index = 1, handPlaced = true)!! }
        assertTrue("a copy stands where the lid was", p.poses.drop(2).any { it.offsetX == home[0].offsetX && it.offsetY == home[0].offsetY })
        val reset = PartCopies.resetPose(p.mesh.parts, p.poses, 0, p.mesh.parts.indices.toSet(), plate, plate)
        assertStandsFree(p.mesh.parts, listOf(reset) + p.poses.drop(1))
    }

    @Test
    fun switchingPlatesPutsCopiesNextToTheirSourceNotOnTopOfIt() {
        var mesh = meshOf(part("lid", x = 300f), part("box", x = 340f, range = 1), part("other plate", x = 0f, range = 2))
        mesh = PartCopies.add(mesh, 0)
        mesh = PartCopies.add(mesh, 1)
        val included = setOf(0, 1, 3, 4)
        val poses = PartPlacement.centerPartsOnPlate(mesh.parts, included, plate, plate)
        assertStandsFree(mesh.parts, poses, printed = included)
        // The file's own parts sit where they would without copies.
        val without = PartPlacement.centerPartsOnPlate(mesh.parts.take(3), setOf(0, 1), plate, plate)
        assertEquals(without.take(2), poses.take(2))
    }

    @Test
    fun copiesThatNoLongerFitReadAsTooBigInsteadOfOverlapping() {
        var mesh = meshOf(part("tile", 110f, 110f), part("tile b", 110f, 110f, x = 113f, range = 1))
        mesh = PartCopies.add(mesh, 0)
        mesh = PartCopies.add(mesh, 1)
        val all = mesh.parts.indices.toSet()
        assertStandsFree(mesh.parts, PartPlacement.centerPartsOnPlate(mesh.parts, all, plate, plate))
        // The same four tiles on a 180 mm printer.
        val small = PartPlacement.centerPartsOnPlate(mesh.parts, all, 180f, 180f)
        assertFalse(PartPlacement.fits(mesh, small, emptyList(), 180f, 180f, 180f))
    }

    // -- another model on the plate ------------------------------------------------------

    @Test
    fun piecesAreLooseWhenEveryFileHasOnePartOnThePlate() {
        val cube = part("cube")
        val clip = part("clip", file = 1)
        val hook = part("hook", file = 1)
        assertTrue(PartCopies.areLoose(listOf(cube, clip), setOf(0, 1)))
        assertTrue(PartCopies.areLoose(listOf(cube, clip, clip.copy(copyOf = 1), cube.copy(copyOf = 0)), setOf(0, 1, 2, 3)))
        assertFalse("clip and hook belong together", PartCopies.areLoose(listOf(cube, clip, hook), setOf(0, 1, 2)))
        assertTrue("without the hook they are loose", PartCopies.areLoose(listOf(cube, clip, hook), setOf(0, 1)))
        assertFalse("one piece has nothing to be laid out with", PartCopies.areLoose(listOf(cube, clip), setOf(0)))
    }

    @Test
    fun aSecondModelStandsNextToTheFirstInTheMiddle() {
        val two = Plate(meshOf(part("cube")), listOf(ModelTransform())).withModel(part("clip", 40f, 10f, x = 500f, file = 1))!!
        assertStandsFree(two.mesh.parts, two.poses)
        assertInTheMiddle(two)
        // One behind the other is 40 mm at most, side by side it would be 63.
        val (w, d) = PartPlacement.unionFootprint(two.mesh.parts, two.poses)
        assertEquals(40f, maxOf(w, d), 0.05f)
    }

    @Test
    fun aModelJoinsCopiesAsOneBlock() {
        val three = Plate(meshOf(part("cube")), listOf(ModelTransform())).plus()!!.plus()!!
        val four = three.withModel(part("clip", file = 1))!!
        assertStandsFree(four.mesh.parts, four.poses)
        assertInTheMiddle(four)
        val (w, d) = PartPlacement.unionFootprint(four.mesh.parts, four.poses)
        assertEquals("2 x 2", listOf(43f, 43f), listOf(w, d).map { Math.round(it * 10) / 10f })
    }

    @Test
    fun theLayoutOfAFileStaysTogetherWhenAnotherModelJoins() {
        val mesh = meshOf(part("lid", x = 100f, y = 100f), part("box", x = 121f, y = 104f, range = 1))
        val before = Plate(mesh, PartPlacement.defaultPoses(mesh, plate, plate))
        val after = before.withModel(part("clip", 30f, 30f, file = 1))!!
        assertEquals(21f, after.poses[1].offsetX - after.poses[0].offsetX, 0.01f)
        assertEquals(4f, after.poses[1].offsetY - after.poses[0].offsetY, 0.01f)
        assertInTheMiddle(after)
        // Lid and box are closer than the app would put them; only the clip has to keep its distance.
        assertStandsFree(after.mesh.parts, after.poses, printed = setOf(0, 2))
        assertStandsFree(after.mesh.parts, after.poses, printed = setOf(1, 2))
    }

    @Test
    fun aModelOfSeveralPartsJoinsAsItWasMade() {
        val after =
            Plate(meshOf(part("cube", 60f, 60f)), listOf(ModelTransform()))
                .withModel(part("lid", x = 10f, file = 1), part("box", x = 31f, y = 5f, range = 1, file = 1))!!
        assertEquals(21f, after.poses[2].offsetX - after.poses[1].offsetX, 0.01f)
        assertEquals(5f, after.poses[2].offsetY - after.poses[1].offsetY, 0.01f)
        assertInTheMiddle(after)
        assertStandsFree(after.mesh.parts, after.poses, printed = setOf(0, 1))
        assertStandsFree(after.mesh.parts, after.poses, printed = setOf(0, 2))
    }

    @Test
    fun aPlateLaidOutByHandStaysAsItIs() {
        val centre = ModelTransform(offsetX = 5f)
        val two = Plate(meshOf(part("cube")), listOf(centre)).withModel(part("clip", file = 1), handPlaced = true)!!
        assertEquals(centre, two.poses[0])
        assertStandsFree(two.mesh.parts, two.poses)
        assertEquals("as close to the middle as it goes", 18f, abs(two.poses[1].offsetX) + abs(two.poses[1].offsetY), 0.01f)
        // The middle is free: that is where it goes.
        val corner = ModelTransform(offsetX = -100f, offsetY = -100f)
        val far = Plate(meshOf(part("cube")), listOf(corner)).withModel(part("clip", file = 1), handPlaced = true)!!
        assertEquals(listOf(corner, ModelTransform()), far.poses)
    }

    @Test
    fun everythingIsPackedWhenAModelFitsNoOtherWay() {
        // The tile stands so that neither side has 100 mm left.
        val tile = Plate(meshOf(part("tile", 100f, 250f)), listOf(ModelTransform(offsetX = 10f)))
        val two = tile.withModel(part("tile b", 100f, 250f, file = 1), handPlaced = true)!!
        assertStandsFree(two.mesh.parts, two.poses)
        assertNull("no room", two.withModel(part("tile c", 100f, 250f, file = 2)))
    }

    @Test
    fun aModelNextToSkippedPartsOnlyGetsThePlateToItself() {
        val mesh = meshOf(part("slab", 250f, 250f))
        val p = Plate(mesh, listOf(ModelTransform())).withModel(part("clip", file = 1), skipped = setOf(0))!!
        assertEquals(listOf(ModelTransform(), ModelTransform()), p.poses)
    }

    @Test
    fun filesOnOnePlateDoNotStartInsideOneAnother() {
        // Every file is drawn around its own origin, so these two overlap as they were made.
        val mesh = meshOf(part("lid", x = 0f), part("box", x = 21f, range = 1), part("clip", 30f, 30f, range = 2, file = 1))
        val poses = PartPlacement.defaultPoses(mesh, plate, plate)
        assertEquals(21f, poses[1].offsetX - poses[0].offsetX, 0.01f)
        assertStandsFree(mesh.parts, poses, printed = setOf(0, 2))
        assertStandsFree(mesh.parts, poses, printed = setOf(1, 2))
    }

    @Test
    fun switchingPlatesKeepsTheOtherModelsClearOfIt() {
        // Plate 1 holds the slab, plate 2 two small parts; the clip and its copy joined on plate 1.
        val clip = part("clip", file = 1)
        val mesh =
            meshOf(part("slab", 120f, 120f, x = 0f), part("lid", x = 400f), part("box", x = 421f, range = 1), clip, clip.copy(copyOf = 3))
        val first = PartPlacement.centerPartsOnPlate(mesh.parts, setOf(0, 3, 4), plate, plate)
        assertStandsFree(mesh.parts, first, printed = setOf(0, 3, 4))
        val second = PartPlacement.centerPartsOnPlate(mesh.parts, setOf(1, 2, 3, 4), plate, plate, first)
        assertEquals(21f, second[2].offsetX - second[1].offsetX, 0.01f)
        assertStandsFree(mesh.parts, second, printed = setOf(1, 3, 4))
        assertStandsFree(mesh.parts, second, printed = setOf(2, 3, 4))
    }

    @Test
    fun whatIsLeftClosesUpWhenAModelLeaves() {
        val two = Plate(meshOf(part("cube")), listOf(ModelTransform())).withModel(part("clip", 40f, 10f, file = 1))!!
        val alone = PartCopies.closeUp(two.mesh.parts.take(1), two.poses.take(1), setOf(0), plate, plate)
        assertEquals(0f, abs(alone[0].offsetX) + abs(alone[0].offsetY), 0.01f)
        // The parts of a file move back to the middle together.
        val mesh = meshOf(part("lid", x = 100f), part("box", x = 121f, y = 4f, range = 1))
        val aside = PartPlacement.defaultPoses(mesh, plate, plate).map { it.nudged(-20f, 30f) }
        val left = Plate(mesh, PartCopies.closeUp(mesh.parts, aside, setOf(0, 1), plate, plate))
        assertEquals(21f, left.poses[1].offsetX - left.poses[0].offsetX, 0.01f)
        assertInTheMiddle(left)
    }

    @Test
    fun aPartThatGrowsKeepsClearOfTheOtherModel() {
        val two = Plate(meshOf(part("cube")), listOf(ModelTransform())).withModel(part("clip", file = 1))!!
        val printed = setOf(0, 1)
        val pushed = PartCopies.withPose(two.mesh.parts, two.poses, 0, two.poses[0].scaled(3f), printed, false, plate, plate)!!
        assertStandsFree(two.mesh.parts, pushed)
        val aside = PartCopies.withPose(two.mesh.parts, two.poses, 0, two.poses[0].scaled(3f), printed, true, plate, plate)!!
        assertEquals("placed by hand, so the clip stays", two.poses[1], aside[1])
        assertStandsFree(two.mesh.parts, aside)
    }

    @Test
    fun resetLeavesAPartOfSeveralFilesWhereItStands() {
        val parts = listOf(part("lid", x = 100f), part("box", x = 121f, range = 1), part("clip", file = 1))
        val here = ModelTransform(rotZ = 30f, offsetX = 40f, offsetY = -7f)
        val reset = PartCopies.resetPose(parts, parts.map { here }, 0, setOf(0, 1, 2), plate, plate)
        assertEquals(ModelTransform(offsetX = 40f, offsetY = -7f), reset)
    }
}
