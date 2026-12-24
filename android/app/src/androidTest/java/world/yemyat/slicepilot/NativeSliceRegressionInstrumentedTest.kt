package world.yemyat.slicepilot

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import world.yemyat.slicepilot.ui.buildSupportFilamentOverrides
import java.io.File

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

    /** Tools that print the prime tower's wall (its leftmost line on each layer), and all tools used in the tower. */
    private fun primeTowerTools(gcode: String): Pair<Set<Int>, Set<Int>> {
        val toolChange = Regex("""^T(\d{1,2})(?:\s|$)""")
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
                line.startsWith("T") -> toolChange.find(line)?.let { tool = it.groupValues[1].toInt() }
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
    ): String {
        val out = File(context.cacheDir, model.nameWithoutExtension + ".gcode")
        try {
            val ok =
                NativeLib.nativeSliceWithOverrides(
                    model.absolutePath,
                    printer,
                    filaments.toTypedArray(),
                    process,
                    overrides,
                    false,
                    out.absolutePath,
                    object : NativeLib.SliceCallback {
                        override fun onProgress(step: Int, text: String, percent: Int) = Unit
                    },
                )
            assertTrue("launch failed: ${NativeLib.nativeGetError()}", ok)
            while (NativeLib.nativeIsRunning()) Thread.sleep(100)
            assertEquals("", NativeLib.nativeGetError())
            assertTrue("no G-code written", out.length() > 0)
            return out.readText()
        } finally {
            model.delete()
            out.delete()
        }
    }

    private fun writeCubeStl(name: String, ascii: Boolean): File = writeBoxesStl(name, ascii, floatArrayOf(0f, 0f, 0f, 20f, 20f, 20f))

    /** Each box is x0, y0, z0, x1, y1, z1. */
    private fun writeBoxesStl(name: String, ascii: Boolean, vararg boxes: FloatArray): File {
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
    }
}
