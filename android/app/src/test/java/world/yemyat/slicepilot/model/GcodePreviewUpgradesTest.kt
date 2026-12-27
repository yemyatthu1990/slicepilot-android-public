package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.preview.PreviewGeometry
import java.io.File

class GcodePreviewUpgradesTest {
    @Test
    fun `classifies inner wall, overhang, and bridge separately from outer wall and infill`() {
        val tmp = File.createTempFile("feature_types_test", ".gcode")
        try {
            tmp.writeText(
                """
                M104 S210
                M140 S60
                M83
                G90
                ; CHANGE_LAYER
                ; LAYER_HEIGHT: 0.2
                G1 X50 Y50 Z0.2 F6000
                ; FEATURE: Outer wall
                G1 X70 Y50 E1.0 F3000
                ; FEATURE: Inner wall
                G1 X70 Y70 E1.0 F6000
                ; FEATURE: Overhang wall
                G1 X50 Y70 E1.0 F1200
                ; FEATURE: Bridge
                G1 X50 Y50 E1.0 F1800
                ; FEATURE: Sparse infill
                G1 X60 Y60 E1.0 F18000
                """.trimIndent(),
            )
            val preview = GcodePreviewParser.parse(tmp)
            assertEquals(1, preview.layers.size)
            val parts = preview.layers[0].parts.map { it.part }.toSet()
            assertTrue(GcodePart.PERIMETER in parts)
            assertTrue(GcodePart.INNER_WALL in parts)
            assertTrue(GcodePart.OVERHANG in parts)
            assertTrue(GcodePart.BRIDGE in parts)
            assertTrue(GcodePart.INFILL in parts)
            // Speed range: 1200/60 = 20 mm/s .. 18000/60 = 300 mm/s
            assertEquals(20f, preview.minSpeedMmS ?: -1f, 0.1f)
            assertEquals(300f, preview.maxSpeedMmS ?: -1f, 0.1f)

            // Slowest bucket should be bluish (b > r), fastest should be reddish (r > b).
            val slowColor = GcodePreviewParser.speedColorForBucket(GcodePreviewParser.speedBucketFor(20f), preview)
            val fastColor = GcodePreviewParser.speedColorForBucket(GcodePreviewParser.speedBucketFor(300f), preview)
            assertTrue("Expected slow speed to be blue-ish, got ${slowColor.toList()}", slowColor[2] > slowColor[0])
            assertTrue("Expected fast speed to be red-ish, got ${fastColor.toList()}", fastColor[0] > fastColor[2])
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun `extracts travel moves separately and preserves chronological layer runs`() {
        val tmp = File.createTempFile("travel_and_runs_test", ".gcode")
        try {
            tmp.writeText(
                """
                M109 S215
                M140 S60
                M83
                G90
                ; CHANGE_LAYER
                ; LAYER_HEIGHT: 0.2
                G1 X10 Y10 Z0.2 F12000
                ; FEATURE: Outer wall
                G1 X30 Y10 E1.0 F3000
                ; Travel move across gap (should be captured)
                G0 X80 Y10 F18000
                ; FEATURE: Sparse infill
                G1 X100 Y10 E1.0 F12000
                ; Second outer wall island after infill
                G0 X120 Y10 F18000
                ; FEATURE: Outer wall
                G1 X140 Y10 E1.0 F3000
                """.trimIndent(),
            )
            val preview = GcodePreviewParser.parse(tmp)
            assertEquals(1, preview.layers.size)
            val layer = preview.layers[0]
            // Two travel moves after first extrusion (30->80 and 100->120) -> 2 * 6 = 12 floats.
            assertEquals(12, layer.travelVertices.size)
            // Three chronological runs: Outer wall -> Infill -> Outer wall.
            assertEquals(3, layer.runs.size)
            assertEquals(GcodePart.PERIMETER, layer.runs[0].part)
            assertEquals(GcodePart.INFILL, layer.runs[1].part)
            assertEquals(GcodePart.PERIMETER, layer.runs[2].part)
            assertEquals(0, layer.runs[0].vertexOffset)
            assertEquals(18, layer.runs[0].vertexCount)
            assertEquals(18, layer.runs[2].vertexOffset)
            assertEquals(18, layer.runs[2].vertexCount)

            val bundle = PreviewGeometry.gcodeRenderBundle(preview, PreviewGeometry.GCODE_DEFAULT_COLOR)
            val travelGeom = bundle.parts.firstOrNull { it.isLines && it.part == GcodePart.TRAVEL }
            assertNotNull("Expected TRAVEL GL_LINES geometry in render bundle", travelGeom)
            assertEquals(4, travelGeom!!.cumulativeVertices[1])
            assertEquals(3, bundle.layerRuns[0].size)
            // Runs must point to valid VBO ranges inside their respective part geometry.
            for (r in bundle.layerRuns[0]) {
                val geom = bundle.parts[r.partIndex]
                assertFalse(geom.isLines)
                assertTrue(r.vboVertexOffset + r.vertexCount <= geom.vertices.size / 3)
            }
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun `safety validator passes normal print and flags bounds, temp, and missing heat`() {
        val clean = File.createTempFile("safety_clean", ".gcode")
        val unsafe = File.createTempFile("safety_unsafe", ".gcode")
        val klipper = File.createTempFile("safety_klipper", ".gcode")
        try {
            clean.writeText(
                """
                M140 S60
                M109 S210
                M83
                ; CHANGE_LAYER
                G1 X50 Y50 Z0.2 F6000
                ; FEATURE: Outer wall
                G1 X100 Y50 E2.0
                """.trimIndent(),
            )
            val cleanPreview = GcodePreviewParser.parse(clean)
            val cleanWarnings = GcodeSafetyValidator.validate(cleanPreview, 256f, 256f, 256f)
            assertTrue("Expected no warnings for valid G-code, got $cleanWarnings", cleanWarnings.isEmpty())

            unsafe.writeText(
                """
                M140 S135
                M109 S360
                M83
                ; CHANGE_LAYER
                G1 X250 Y50 Z270.0 F6000
                ; FEATURE: Outer wall
                G1 X280 Y50 E2.0
                """.trimIndent(),
            )
            val unsafePreview = GcodePreviewParser.parse(unsafe)
            val unsafeWarnings = GcodeSafetyValidator.validate(unsafePreview, 256f, 256f, 256f)
            val titles = unsafeWarnings.map { it.title }
            assertTrue("Expected build plate warning, got $titles", titles.any { "build plate" in it.lowercase() })
            assertTrue("Expected height warning, got $titles", titles.any { "height" in it.lowercase() })
            assertTrue("Expected nozzle temp warning, got $titles", titles.any { "nozzle" in it.lowercase() })
            assertTrue("Expected bed temp warning, got $titles", titles.any { "bed" in it.lowercase() })
            assertTrue(unsafeWarnings.all { it.severity == GcodeSafetySeverity.CRITICAL })

            // Klipper PRINT_START macro should suppress missing M104/M109 warning.
            klipper.writeText(
                """
                PRINT_START EXTRUDER=215 BED=60
                M83
                ; CHANGE_LAYER
                G1 X50 Y50 Z0.2 F6000
                ; FEATURE: Outer wall
                G1 X80 Y50 E1.0
                """.trimIndent(),
            )
            val klipperPreview = GcodePreviewParser.parse(klipper)
            val klipperWarnings = GcodeSafetyValidator.validate(klipperPreview, 256f, 256f, 256f)
            assertTrue("PRINT_START should not trigger missing-heat warning, got $klipperWarnings", klipperWarnings.isEmpty())
        } finally {
            clean.delete()
            unsafe.delete()
            klipper.delete()
        }
    }

    @Test
    fun `a plate with its zero point in the middle is checked from its corner`() {
        val f = File.createTempFile("safety_origin", ".gcode")

        fun warningsFor(x: Int): List<String> {
            f.writeText(
                """
                M109 S215
                M83
                ; CHANGE_LAYER
                G1 X-10 Y-10 Z0.2 F6000
                ; FEATURE: Outer wall
                G1 X$x Y-10 E1.0
                """.trimIndent(),
            )
            return GcodeSafetyValidator
                .validate(GcodePreviewParser.parse(f), 220f, 220f, 220f, bedOriginXMm = -110f, bedOriginYMm = -110f)
                .map { it.detail }
        }
        try {
            assertTrue("a centred print fits, got ${warningsFor(10)}", warningsFor(10).isEmpty())
            assertTrue("115 mm is off the plate", warningsFor(115).isNotEmpty())
        } finally {
            f.delete()
        }
    }

    @Test
    fun `anycubic G9111 start command counts as heating and is range-checked`() {
        val f = File.createTempFile("safety_g9111", ".gcode")
        fun warningsFor(extruder: Int): List<String> {
            f.writeText(
                """
                G9111 bedTemp=60 extruderTemp=$extruder
                M83
                ; CHANGE_LAYER
                G1 X50 Y50 Z0.2 F6000
                ; FEATURE: Outer wall
                G1 X80 Y50 E1.0
                """.trimIndent(),
            )
            val preview = GcodePreviewParser.parse(f)
            assertTrue("bed temp from G9111, got ${preview.safetyMetrics.maxBedTempC}", preview.safetyMetrics.maxBedTempC == 60f)
            return GcodeSafetyValidator.validate(preview, 256f, 256f, 256f).map { it.title }
        }
        try {
            assertTrue("G9111 should not trigger missing-heat warning", warningsFor(220).isEmpty())
            assertTrue("G9111 temps should be range-checked", warningsFor(360).any { "nozzle" in it.lowercase() })
        } finally {
            f.delete()
        }
    }

    @Test
    fun `a Bambu file's purge line is no layer and its T1000 no filament`() {
        val tmp = File.createTempFile("bambu_purge", ".gcode")
        try {
            tmp.writeText(
                """
                ; filament_colour = #FF0000;#0000FF
                ; layer_change_gcode = ; layer num/total_layer_count
                ; time_lapse_gcode = ; SKIPTYPE: timelapse
                M83
                ; FEATURE: Custom
                T1
                G1 X18 Y-0.9 Z0.8 F18000
                G1 X240 E15 F1200
                T1000
                ; CHANGE_LAYER
                ; Z_HEIGHT: 0.2
                ; FEATURE: Outer wall
                G1 X100 Y100 Z0.2 F6000
                G1 X120 Y100 E1 F3000
                ; CHANGE_LAYER
                ; Z_HEIGHT: 0.4
                ; FEATURE: Outer wall
                G1 X100 Y100 Z0.4 F6000
                G1 X120 Y100 E1 F3000
                T255
                """.trimIndent(),
            )
            val preview = GcodePreviewParser.parse(tmp)
            assertEquals(2, preview.sourceLayerCount)
            assertEquals(setOf(1), preview.layers.flatMap { layer -> layer.parts.map { it.tool } }.toSet())
            assertEquals(100f, preview.minY, 1f)
            assertEquals(120f, preview.maxX, 1f)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun `filament pushed out on the spot before the first layer makes no layer`() {
        val tmp = File.createTempFile("primed_start", ".gcode")
        try {
            tmp.writeText(
                """
                M83
                G1 X10 Y10 Z0.2 F6000
                G1 E20 F200
                ;LAYER_CHANGE
                ;Z:0.2
                G1 X100 Y100 Z0.2 F6000
                G1 X120 Y100 E1 F3000
                ;LAYER_CHANGE
                ;Z:0.4
                G1 X100 Y100 Z0.4 F6000
                G1 X120 Y100 E1 F3000
                """.trimIndent(),
            )
            assertEquals(2, GcodePreviewParser.parse(tmp).sourceLayerCount)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun `a print longer than a day has a time`() {
        val tmp = File.createTempFile("long_print", ".gcode")
        try {
            tmp.writeText("; estimated printing time (normal mode) = 1d 1h 12m 48s\n")
            assertEquals(90768L, GcodePreviewParser.parseStats(tmp).estimatedSeconds)
        } finally {
            tmp.delete()
        }
    }

    @Test
    fun `the end of a merged line keeps its own speed, not that of the travel after it`() {
        val tmp = File.createTempFile("merged_speed", ".gcode")
        try {
            tmp.writeText(
                buildString {
                    appendLine("M83")
                    for (layer in 1..60) {
                        appendLine(";LAYER_CHANGE")
                        appendLine(";TYPE:Outer wall")
                        appendLine("G1 X10 Y10 Z${layer * 0.2} F30000")
                        for (i in 1..41) appendLine("G1 X${10 + i * 0.3} Y10 E0.01 F6000")
                    }
                },
            )
            assertEquals(100f, GcodePreviewParser.parse(tmp, maxFloats = 40_000L).maxSpeedMmS ?: -1f, 0.1f)
        } finally {
            tmp.delete()
        }
    }
}
