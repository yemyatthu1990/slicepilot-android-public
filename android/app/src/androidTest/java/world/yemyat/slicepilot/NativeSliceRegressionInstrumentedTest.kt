package world.yemyat.slicepilot

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import world.yemyat.slicepilot.model.MeshPart
import world.yemyat.slicepilot.preview.ModelTransform
import world.yemyat.slicepilot.ui.buildSupportFilamentOverrides
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.math.roundToInt

/**
 * Slices through the real engine for native crashes seen in production. A regression here
 * kills the instrumentation process (SIGSEGV/SIGABRT), not just a failed assertion.
 */
@RunWith(AndroidJUnit4::class)
class NativeSliceRegressionInstrumentedTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    @Before
    fun loadEngine() {
        assertTrue(NativeLib.init(context))
    }

    @After
    fun forgetPosesAndText() {
        NativeLib.nativeSetPartPoses(null, 0)
        setModelTransform(ModelTransform())
        NativeLib.nativeSetTextModifiers(null, null, null, null, null, null, null, null)
    }

    /** Crashlytics 7bdbf7ce: WipeTower2::prime read tools[-1] when the tower primes one filament. */
    @Test
    fun singleFilamentSmoothTimelapseBuildsPrimeTower() {
        val gcode = slice(writeCubeStl("single_timelapse.stl", ascii = false), "timelapse_type = 1\nenable_prime_tower = 1\n")
        assertTrue("prime tower expected in G-code", gcode.contains("CP PRIMING START") || gcode.contains("WIPE_TOWER"))
    }

    /** Crashlytics 733af215: stl_open aborted in freopen() on the ASCII-STL path. */
    @Test
    fun asciiStlSlices() {
        repeat(3) { slice(writeCubeStl("ascii_cube_$it.stl", ascii = true), "") }
    }

    /** The preview plans its level of detail from this count; the engine's extra speed vertices tripled it. */
    @Test
    fun previewSegmentCountMatchesTheMovesInTheGcode() {
        val gcode = slice(writeCubeStl("preview_count.stl", ascii = false), "")
        val counted = Regex("; slicepilot_preview_segments: (\\d+)").find(gcode)!!.groupValues[1].toInt()
        val moves = Regex("^G1 X\\S+ Y\\S+ E\\.?\\d", RegexOption.MULTILINE).findAll(gcode).count()
        assertEquals(moves.toDouble(), counted.toDouble(), moves * 0.02)
    }

    /**
     * "Reinforce prime tower" has to hold on both tower generators. Bambu and Qidi printers use WipeTower,
     * which ignores `wipe_tower_filament` upstream: the setting only works through our patch there, so this
     * fails if an engine update drops it. PETG with full PLA support is a case where it did nothing.
     */
    @Test
    fun reinforcedPrimeTowerKeepsItsWallInTheModelFilament() {
        val overrides =
            "enable_support = 1\nsupport_type = normal(auto)\n" +
                buildSupportFilamentOverrides(interfaceOnly = false, towerWallInModelMaterial = true)
        val cases =
            listOf(
                Triple(PRINTER, listOf("Elegoo PLA @ECC2", "Elegoo PETG @ECC2"), PROCESS),
                Triple("Bambu Lab X1 Carbon 0.4 nozzle", listOf("Bambu PETG HF @BBL X1C", "Bambu PLA Basic @BBL X1C"), "0.20mm Standard @BBL X1C"),
            )
        for ((printer, filaments, process) in cases) {
            // A pillar with a wide slab on top, so both sides of the slab need support.
            val model = writeBoxesStl("overhang.stl", ascii = false, floatArrayOf(-4f, -8f, 0f, 4f, 8f, 4.4f), floatArrayOf(-14f, -8f, 3.2f, 14f, 8f, 4.4f))
            val (wall, used) = primeTowerTools(slice(model, overrides, printer, filaments, process))
            assertEquals("$printer: both filaments should pass through the tower", setOf(0, 1), used)
            assertEquals("$printer: tools printing the tower wall", setOf(0), wall)
        }
    }

    /** A copy made on the plate is only a row in the pose table; the engine has to make the piece for it. */
    @Test
    fun copyOnThePlateIsPrintedNextToItsSource() {
        val copy = CUBE.copy(copyOf = 0)
        setPoses(CUBE to ModelTransform(offsetX = -20f), copy to ModelTransform(offsetX = 20f, rotZ = 45f))
        val walls = outerWallX(slice(writeCubeStl("copied_cube.stl", ascii = false), ""))
        val (source, copied) = walls.partition { it < 128f }
        // The bed centre is at 128. Turned by 45 degrees the 20 mm cube is 28.3 mm wide.
        assertEquals("source from", 98f, source.min(), 1f)
        assertEquals("source to", 118f, source.max(), 1f)
        assertEquals("copy from", 133.9f, copied.min(), 1f)
        assertEquals("copy to", 162.1f, copied.max(), 1f)
    }

    /** "Skip a part" during a print goes by object name, so every copy needs a name of its own around its own moves. */
    @Test
    fun everyCopyCanBeSkippedDuringThePrint() {
        setPoses(CUBE to ModelTransform(offsetX = -20f), CUBE.copy(copyOf = 0) to ModelTransform(offsetX = 20f))
        val gcode = slice(writeCubeStl("labelled_cube.stl", ascii = false), "exclude_object=1\n")
        val extrusion = Regex("""^G1 X([\d.]+) Y\S+ E\.?\d""")
        val sides = HashMap<String, MutableSet<String>>()
        var name: String? = null
        for (line in gcode.lineSequence()) {
            if (line.startsWith("EXCLUDE_OBJECT_START NAME=")) name = line.substringAfter("NAME=")
            if (line.startsWith("EXCLUDE_OBJECT_END")) name = null
            val x = extrusion.find(line)?.groupValues?.get(1)?.toFloat() ?: continue
            name?.let { sides.getOrPut(it, ::HashSet) += if (x < 128f) "left" else "right" }
        }
        val defined = Regex("^EXCLUDE_OBJECT_DEFINE NAME=(\\S+)", RegexOption.MULTILINE).findAll(gcode).map { it.groupValues[1] }.toList()
        assertEquals("one name per piece", 2, defined.toSet().size)
        assertEquals("moves under each name: $sides", listOf(setOf("left"), setOf("right")), defined.map { sides[it] })
    }

    /** Poses that do not match the file are ignored, so with copies among them the slice has to fail, not print one piece. */
    @Test
    fun copiesThatDoNotMatchTheFileFailTheSlice() {
        setPoses(CUBE to ModelTransform(), CUBE to ModelTransform(offsetX = 40f), CUBE.copy(copyOf = 1) to ModelTransform(offsetX = -40f))
        val (error, _) = runSlice(writeCubeStl("other_file.stl", ascii = false), "")
        assertTrue("unexpected error: '$error'", error.contains("can't be copied"))
    }

    /**
     * A file can place one object several times. The app lists every placement as a part of its own, so the
     * engine needs an object for each, in the same order: here the second one is left out and the third copied.
     */
    @Test
    fun objectPlacedTwiceInTheFileIsTwoParts() {
        val wide = floatArrayOf(-15f, -5f, 0f, 15f, 5f, 1f)
        val narrow = floatArrayOf(-5f, -15f, 0f, 5f, 15f, 1f)
        // The 3MF reader treats files of its own family differently from all others.
        for (application in listOf(BAMBU_STUDIO, "PrusaSlicer-2.9.0")) {
            setPoses(
                CUBE to ModelTransform(offsetX = -60f),
                CUBE to null,
                CUBE to ModelTransform(),
                CUBE.copy(copyOf = 2) to ModelTransform(offsetX = 60f),
            )
            val model = write3mf("placed_twice.3mf", application, listOf(wide, narrow), listOf(0 to UPRIGHT, 0 to UPRIGHT, 1 to UPRIGHT))
            val walls = outerWallX(slice(model, "", filaments = TWO_FILAMENTS))
            assertEquals("$application: widths of the pieces", listOf(30, 10, 10), widths(walls, 98f, 158f))
        }
    }

    /** The app shows a part the way the file places it. A turn or a text from the user goes on top of the file's own turn. */
    @Test
    fun partTurnedInTheFileIsPrintedAsShown() {
        // The file tips a 20 x 4 x 8 mm box over, so the app shows 20 x 8 x 4 mm. Turned by 90 degrees that is 8 x 20 x 4 mm.
        val box = floatArrayOf(-10f, -2f, -4f, 10f, 2f, 4f)
        val textOnTop = floatArrayOf(1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 2f, 1f)
        for (parts in 1..2) {
            if (parts == 1) {
                setModelTransform(ModelTransform(rotZ = 90f))
            } else {
                setPoses(CUBE to ModelTransform(rotZ = 90f, offsetX = -30f), CUBE to ModelTransform(rotZ = 90f, offsetX = 30f))
            }
            NativeLib.nativeSetTextModifiers(
                intArrayOf(if (parts == 1) -1 else 0),
                arrayOf("I"),
                arrayOf("/system/fonts/Roboto-Regular.ttf"),
                floatArrayOf(5f),
                floatArrayOf(1f),
                booleanArrayOf(false),
                intArrayOf(0),
                textOnTop,
            )
            val gcode = slice(write3mf("tipped_$parts.3mf", BAMBU_STUDIO, listOf(box), List(parts) { 0 to TIPPED_OVER }), "", filaments = TWO_FILAMENTS)
            val walls = outerWallX(gcode)
            assertEquals("$parts in the file: widths", List(parts) { 8 }, if (parts == 1) widths(walls) else widths(walls, 128f))
            val top = Regex("^;Z:([\\d.]+)", RegexOption.MULTILINE).findAll(gcode).maxOf { it.groupValues[1].toFloat() }
            assertEquals("$parts in the file: height with the text", 5f, top, 0.21f)
        }
    }

    /** The rows go by the order of the files: the parts of the first one, those of the next one, and all copies behind them. */
    @Test
    fun modelsOfTwoFilesArePrintedOnOnePlate() {
        val wide = floatArrayOf(-15f, -5f, 0f, 15f, 5f, 1f)
        val narrow = floatArrayOf(-5f, -15f, 0f, 5f, 15f, 1f)
        // With one filament a 3MF is read by its triangles only, with two in full.
        for (filaments in listOf(listOf(FILAMENT), TWO_FILAMENTS)) {
            setPoses(
                CUBE to ModelTransform(offsetX = -80f),
                CUBE to ModelTransform(offsetX = -30f),
                CUBE to null,
                CUBE to ModelTransform(offsetX = 20f),
                CUBE.copy(copyOf = 1) to ModelTransform(offsetX = 70f),
            )
            val first = writeBoxesStl("first.stl", ascii = false, floatArrayOf(0f, 0f, 0f, 20f, 20f, 1f))
            val added = write3mf("added.3mf", BAMBU_STUDIO, listOf(wide, narrow), listOf(0 to UPRIGHT, 0 to UPRIGHT, 1 to UPRIGHT))
            val walls = outerWallX(slice(first, "", filaments = filaments, added = listOf(added)))
            assertEquals("${filaments.size} filaments: widths of the pieces", listOf(20, 30, 10, 30), widths(walls, 70f, 128f, 168f))
        }
    }

    /** Every file counts its filaments from 1, so the same number is another spool in each of them, painted or not. */
    @Test
    fun everyFileKeepsItsOwnColours() {
        setPoses(*Array(5) { CUBE to ModelTransform(offsetX = -80f + 40f * it) })
        val gcode =
            slice(
                writeTwoColours("sign.3mf"),
                "",
                filaments = List(3) { FILAMENT },
                added = listOf(writeTwoColours("badge.3mf", withPaintedBox = true)),
                fileFilaments = listOf(intArrayOf(0, 1), intArrayOf(2, 0)),
                multiColour = true,
            )
        assertEquals("tools on each piece", listOf(setOf(0), setOf(1), setOf(2), setOf(0), setOf(0)), wallTools(gcode, 68f, 108f, 148f, 188f))
    }

    /** The single transform places one model as a whole: two files without a place for each would print inside each other. */
    @Test
    fun filesWithoutAPlaceForEachPartFailTheSlice() {
        for (rows in 0..1) {
            if (rows > 0) setPoses(CUBE to ModelTransform())
            val (error, _) = runSlice(writeCubeStl("one.stl", ascii = false), "", added = listOf(writeCubeStl("two.stl", ascii = false)))
            assertTrue("$rows rows, unexpected error: '$error'", error.contains("can't be placed"))
        }
    }

    /** A file can ask for one object after the other, which ends where another model leaves the toolhead no room. */
    @Test
    fun oneObjectAfterTheOtherOnlyWhereTheToolheadGetsAround() {
        // Taller than the nozzle: that alone would still fit next to a finished object.
        val box = floatArrayOf(-5f, -5f, 0f, 5f, 5f, 8f)
        for ((offset, inTurn) in listOf(60f to true, 10f to false)) {
            setPoses(CUBE to ModelTransform(offsetX = -offset), CUBE to ModelTransform(offsetX = offset))
            val first = write3mf("in_turn.3mf", BAMBU_STUDIO, listOf(box), listOf(0 to UPRIGHT), print = mapOf("print_sequence" to "by object"))
            val walls = outerWallX(slice(first, "", added = listOf(writeBoxesStl("next.stl", ascii = false, box))))
            val switches = walls.map { it < 128f }.zipWithNext().count { (from, to) -> from != to }
            assertTrue("$offset mm from the middle: $switches switches between the pieces", if (inTurn) switches == 1 else switches >= 30)
        }
    }

    /** What a file asks for its own objects gives way to the prime tower, and to the nozzle that is in the printer. */
    @Test
    fun layersOfAnAddedFileGoWithTheRestOfThePlate() {
        val box = floatArrayOf(-5f, -5f, 0f, 5f, 5f, 1f)
        val cases = listOf(true to mapOf("layer_height" to "0.12"), false to mapOf("layer_height" to "0.56"))
        for ((multiColour, settings) in cases) {
            setPoses(*Array(3) { CUBE to ModelTransform(offsetX = -40f + 40f * it) })
            val print = if (multiColour) emptyMap() else mapOf("nozzle_diameter" to JSONArray(listOf("0.8")))
            val added = write3mf("own_layers.3mf", BAMBU_STUDIO, listOf(box), listOf(0 to UPRIGHT), listOf(settings), print)
            val gcode =
                slice(
                    writeTwoColours("sign.3mf"),
                    "",
                    filaments = TWO_FILAMENTS,
                    added = listOf(added),
                    fileFilaments = List(if (multiColour) 2 else 0) { intArrayOf(0, 1) },
                    multiColour = multiColour,
                )
            val heights = Regex("^;Z:([\\d.]+)", RegexOption.MULTILINE).findAll(gcode).map { it.groupValues[1].toFloat() }.toSortedSet()
            assertEquals("$settings: layers", listOf(0.2f, 0.4f, 0.6f, 0.8f, 1f), heights.toList())
            if (multiColour) assertEquals("filaments in the prime tower", setOf(0, 1), primeTowerTools(gcode).second)
        }
    }

    /** A second filament can be there for the supports alone. With the colours off, the model does not use it. */
    @Test
    fun withColoursOffTheModelIsPrintedInOneFilament() {
        setPoses(CUBE to ModelTransform(offsetX = -20f), CUBE to ModelTransform(offsetX = 20f))
        assertEquals(listOf(setOf(0), setOf(0)), wallTools(slice(writeTwoColours("sign.3mf"), "", filaments = TWO_FILAMENTS), 128f))
    }

    /** A null pose leaves the part out. */
    private fun setPoses(vararg parts: Pair<MeshPart, ModelTransform?>) =
        NativeLib.nativeSetPartPoses(
            parts.map { (part, pose) -> part.poseRow(pose ?: ModelTransform(), print = pose != null) }.reduce(FloatArray::plus),
            parts.size,
        )

    private fun setModelTransform(t: ModelTransform) =
        NativeLib.nativeSetModelTransform(
            t.rotX, t.rotY, t.rotZ, t.mirrorX, t.mirrorY, t.mirrorZ, t.offsetX, t.offsetY, t.scaleX, t.scaleY, t.scaleZ,
        )

    /** How wide the pieces are that stand between [borders], from the X of their outer walls. */
    private fun widths(walls: List<Float>, vararg borders: Float): List<Int> =
        (listOf(0f) + borders.toList() + 256f).zipWithNext { from, to ->
            val piece = walls.filter { it in from..to }
            if (piece.isEmpty()) 0 else (piece.max() - piece.min() + LINE_WIDTH).roundToInt()
        }

    /** The tools that print the outer walls of the pieces standing between [borders]. */
    private fun wallTools(gcode: String, vararg borders: Float): List<Set<Int>> {
        val walls = outerWalls(gcode)
        return (listOf(0f) + borders.toList() + 256f).zipWithNext { from, to -> walls.filter { it.first in from..to }.map { it.second }.toSet() }
    }

    /** X of every move that prints an outer wall. */
    private fun outerWallX(gcode: String): List<Float> = outerWalls(gcode).map { it.first }

    /** X and tool of every move that prints an outer wall. */
    private fun outerWalls(gcode: String): List<Pair<Float, Int>> {
        val move = Regex("""^G1 X([\d.]+) Y\S+ E\.?\d""")
        var wall = false
        var tool = 0
        return gcode
            .lineSequence()
            .mapNotNull { line ->
                if (line.startsWith(";TYPE:") || line.startsWith("; FEATURE:")) wall = line.endsWith("Outer wall")
                TOOL_CHANGE.find(line)?.let { tool = it.groupValues[1].toInt() }
                if (wall) move.find(line)?.let { it.groupValues[1].toFloat() to tool } else null
            }.toList()
    }

    /** Tools that print the prime tower's wall (its leftmost line on each layer), and all tools used in the tower. */
    private fun primeTowerTools(gcode: String): Pair<Set<Int>, Set<Int>> {
        val xWord = Regex(""" X(-?[\d.]+)""")
        val extrudes = Regex(""" E\.?\d""")
        var tool = 0
        var layer = 0
        var inTower = false
        var x = 0f
        val used = mutableSetOf<Int>()
        val leftmost = mutableMapOf<Int, Pair<Float, Int>>()
        for (line in gcode.lineSequence()) {
            when {
                line.startsWith(";TYPE:") || line.startsWith("; FEATURE:") -> inTower = line.endsWith("rime tower")
                line.startsWith(";LAYER_CHANGE") || line.startsWith("; CHANGE_LAYER") -> layer++
                line.startsWith("T") -> TOOL_CHANGE.find(line)?.let { tool = it.groupValues[1].toInt() }
                line.startsWith("G1 ") || line.startsWith("G2 ") || line.startsWith("G3 ") -> {
                    val to = xWord.find(line)?.groupValues?.get(1)?.toFloat() ?: x
                    if (inTower && extrudes.containsMatchIn(line) && (" X" in line || " Y" in line)) {
                        used += tool
                        val left = minOf(x, to)
                        if (left < (leftmost[layer]?.first ?: Float.MAX_VALUE)) leftmost[layer] = left to tool
                    }
                    x = to
                }
            }
        }
        return leftmost.values.map { it.second }.toSet() to used
    }

    private fun slice(
        model: File,
        overrides: String,
        printer: String = PRINTER,
        filaments: List<String> = listOf(FILAMENT),
        process: String = PROCESS,
        added: List<File> = emptyList(),
        fileFilaments: List<IntArray> = emptyList(),
        multiColour: Boolean = false,
    ): String {
        val (error, gcode) = runSlice(model, overrides, printer, filaments, process, added, fileFilaments, multiColour)
        assertEquals("", error)
        assertTrue("no G-code written", gcode.isNotEmpty())
        return gcode
    }

    /** The engine's error ("" when there is none) and the G-code. */
    private fun runSlice(
        model: File,
        overrides: String,
        printer: String = PRINTER,
        filaments: List<String> = listOf(FILAMENT),
        process: String = PROCESS,
        added: List<File> = emptyList(),
        fileFilaments: List<IntArray> = emptyList(),
        multiColour: Boolean = false,
    ): Pair<String, String> {
        val out = File(context.cacheDir, model.nameWithoutExtension + ".gcode")
        try {
            val ok =
                NativeLib.nativeSliceWithOverrides(
                    model.absolutePath,
                    printer,
                    filaments.toTypedArray(),
                    process,
                    overrides,
                    multiColour,
                    out.absolutePath,
                    object : NativeLib.SliceCallback {
                        override fun onProgress(step: Int, text: String, percent: Int) = Unit
                    },
                    added.map { it.absolutePath }.toTypedArray(),
                    fileFilaments.toTypedArray(),
                )
            assertTrue("launch failed: ${NativeLib.nativeGetError()}", ok)
            while (NativeLib.nativeIsRunning()) Thread.sleep(100)
            return NativeLib.nativeGetError() to (if (out.exists()) out.readText() else "")
        } finally {
            (added + model + out).forEach { it.delete() }
        }
    }

    private fun writeCubeStl(name: String, ascii: Boolean): File = writeBoxesStl(name, ascii, floatArrayOf(0f, 0f, 0f, 20f, 20f, 20f))

    /** Vertices and triangles of [boxes]; each box is x0, y0, z0, x1, y1, z1. */
    private fun boxMesh(vararg boxes: FloatArray): Pair<List<FloatArray>, List<IntArray>> {
        val v = boxes.flatMap { box ->
            val (x0, y0, z0) = box
            val (x1, y1, z1) = box.drop(3)
            listOf(
                floatArrayOf(x0, y0, z0), floatArrayOf(x1, y0, z0), floatArrayOf(x1, y1, z0), floatArrayOf(x0, y1, z0),
                floatArrayOf(x0, y0, z1), floatArrayOf(x1, y0, z1), floatArrayOf(x1, y1, z1), floatArrayOf(x0, y1, z1),
            )
        }
        val t = boxes.indices.flatMap { box ->
            listOf(0 to 2 to 1, 0 to 3 to 2, 4 to 5 to 6, 4 to 6 to 7, 0 to 1 to 5, 0 to 5 to 4,
                1 to 2 to 6, 1 to 6 to 5, 2 to 3 to 7, 2 to 7 to 6, 3 to 0 to 4, 3 to 4 to 7)
                .map { (ab, c) -> intArrayOf(ab.first + 8 * box, ab.second + 8 * box, c + 8 * box) }
        }
        return v to t
    }

    /** A box in the file's first filament, one in its second, and one in the first that is painted all over in the second. */
    private fun writeTwoColours(name: String, withPaintedBox: Boolean = false): File {
        val extruders = if (withPaintedBox) listOf("1", "2", "1") else listOf("1", "2")
        return write3mf(
            name,
            BAMBU_STUDIO,
            extruders.map { floatArrayOf(-5f, -5f, 0f, 5f, 5f, 1f) },
            extruders.indices.map { it to UPRIGHT },
            extruders.map { mapOf("extruder" to it) },
            painted = if (withPaintedBox) 2 else null,
        )
    }

    /**
     * Every box is an object of the file, and every one of [items] places one: which box, and how it is turned.
     * [settings] are those of each object, [print] those of the whole print; the object [painted] is painted in filament 2.
     */
    private fun write3mf(
        name: String,
        application: String,
        boxes: List<FloatArray>,
        items: List<Pair<Int, String>>,
        settings: List<Map<String, String>> = emptyList(),
        print: Map<String, Any> = emptyMap(),
        painted: Int? = null,
    ): File {
        val objects = boxes.withIndex().joinToString("") { (i, box) ->
            val (v, t) = boxMesh(box)
            """<object id="${i + 1}" type="model"><mesh><vertices>""" +
                v.joinToString("") { """<vertex x="${it[0]}" y="${it[1]}" z="${it[2]}"/>""" } + "</vertices><triangles>" +
                t.joinToString("") { """<triangle v1="${it[0]}" v2="${it[1]}" v3="${it[2]}"${if (i == painted) " paint_color=\"8\"" else ""}/>""" } +
                "</triangles></mesh></object>"
        }
        val build = items.withIndex().joinToString("") { (i, item) -> """<item objectid="${item.first + 1}" transform="${item.second} ${50 + 50 * i} 100 0"/>""" }
        val header = """<?xml version="1.0" encoding="UTF-8"?>"""
        val entries =
            mutableMapOf(
                "[Content_Types].xml" to """$header<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>""",
                "_rels/.rels" to """$header<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="/3D/3dmodel.model" Id="rel-1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>""",
                "3D/3dmodel.model" to """$header<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"><metadata name="Application">$application</metadata><resources>$objects</resources><build>$build</build></model>""",
            )
        if (settings.isNotEmpty()) {
            entries["Metadata/model_settings.config"] =
                settings.withIndex().joinToString("", "$header<config>", "</config>") { (i, own) ->
                    val metadata = own.entries.joinToString("") { (key, value) -> """<metadata key="$key" value="$value"/>""" }
                    """<object id="${i + 1}">$metadata<part id="${i + 1}" subtype="normal_part"/></object>"""
                }
        }
        if (print.isNotEmpty()) entries["Metadata/project_settings.config"] = JSONObject(print).toString()
        val file = File(context.cacheDir, name)
        ZipOutputStream(file.outputStream()).use { zip ->
            for ((entry, text) in entries) {
                zip.putNextEntry(ZipEntry(entry))
                zip.write(text.toByteArray())
            }
        }
        return file
    }

    private fun writeBoxesStl(name: String, ascii: Boolean, vararg boxes: FloatArray): File {
        val (v, t) = boxMesh(*boxes)
        val file = File(context.cacheDir, name)
        if (ascii) {
            file.writeText(buildString {
                appendLine("solid cube")
                for (tri in t) {
                    appendLine("  facet normal 0 0 0\n    outer loop")
                    for (i in tri) appendLine("      vertex ${v[i][0]} ${v[i][1]} ${v[i][2]}")
                    appendLine("    endloop\n  endfacet")
                }
                appendLine("endsolid cube")
            })
        } else {
            val buf = java.nio.ByteBuffer.allocate(84 + 50 * t.size).order(java.nio.ByteOrder.LITTLE_ENDIAN)
            buf.put(ByteArray(80)).putInt(t.size)
            for (tri in t) {
                repeat(3) { buf.putFloat(0f) }
                for (i in tri) v[i].forEach { buf.putFloat(it) }
                buf.putShort(0)
            }
            file.writeBytes(buf.array())
        }
        return file
    }

    private companion object {
        const val PRINTER = "Elegoo Centauri Carbon 2 0.4 nozzle"
        const val FILAMENT = "Generic PLA @Elegoo Centauri"
        const val PROCESS = "0.20mm Standard @Elegoo CC2 0.4 nozzle"
        const val LINE_WIDTH = 0.42f
        val TOOL_CHANGE = Regex("""^T(\d{1,2})(?:\s|$)""")

        /** With more than one filament the engine reads a 3MF in full, not only its triangles. */
        val TWO_FILAMENTS = listOf(FILAMENT, FILAMENT)
        const val BAMBU_STUDIO = "BambuStudio-01.10.00.00"
        const val UPRIGHT = "1 0 0 0 1 0 0 0 1"
        const val TIPPED_OVER = "1 0 0 0 0 1 0 -1 0"

        /** The one piece of [writeCubeStl]. */
        val CUBE = MeshPart("Cube", 0, 8, 0, 36, 0f, 0f, 0f, 20f, 20f, 20f)
    }
}
