package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class ProjectSettingsReaderTest {

    @Test
    fun noBrimWithNonZeroBrimWidthParsesAsNone() {
        val settings = ProjectSettingsReader.parse(
            """
            {
              "brim_type": "no_brim",
              "brim_width": "5",
              "raft_layers": "0",
              "skirt_loops": "0",
              "skirt_height": "1"
            }
            """.trimIndent(),
        )
        assertNotNull(settings)
        assertEquals("none", settings!!.adhesion)
    }

    @Test
    fun autoBrimWithNonZeroBrimWidthParsesAsAuto() {
        val settings = ProjectSettingsReader.parse(
            """
            {
              "brim_type": "auto_brim",
              "brim_width": "5",
              "raft_layers": "0",
              "skirt_loops": "0",
              "skirt_height": "1"
            }
            """.trimIndent(),
        )
        assertNotNull(settings)
        assertEquals("auto", settings!!.adhesion)
    }

    @Test
    fun outerOnlyBrimParsesAsBrim() {
        val settings = ProjectSettingsReader.parse(
            """
            {
              "brim_type": "outer_only",
              "brim_width": "6",
              "raft_layers": "0",
              "skirt_loops": "0",
              "skirt_height": "1"
            }
            """.trimIndent(),
        )
        assertNotNull(settings)
        assertEquals("brim", settings!!.adhesion)
        assertEquals(6f, settings.brimWidth)
    }

    @Test
    fun skirtRequiresNonZeroSkirtLoopsWhenPresent() {
        val settings = ProjectSettingsReader.parse(
            """
            {
              "brim_type": "no_brim",
              "brim_width": "5",
              "raft_layers": "0",
              "skirt_loops": "2",
              "skirt_height": "1"
            }
            """.trimIndent(),
        )
        assertNotNull(settings)
        assertEquals("skirt", settings!!.adhesion)
    }

    @Test
    fun raftTakesPrecedence() {
        val settings = ProjectSettingsReader.parse(
            """
            {
              "brim_type": "auto_brim",
              "brim_width": "5",
              "raft_layers": "2",
              "skirt_loops": "0",
              "skirt_height": "1"
            }
            """.trimIndent(),
        )
        assertNotNull(settings)
        assertEquals("raft", settings!!.adhesion)
    }

    @Test
    fun legacyConfigWithoutBrimTypeStillInfersAdhesion() {
        val none = ProjectSettingsReader.parse(
            """{"raft_layers": "0", "brim_width": "0", "skirt_height": "0"}""",
        )
        assertEquals("none", none!!.adhesion)

        val brim = ProjectSettingsReader.parse(
            """{"raft_layers": "0", "brim_width": "4", "skirt_height": "0"}""",
        )
        assertEquals("brim", brim!!.adhesion)
    }

    @Test
    fun layerHeightOnlyCountsForTheNozzleItWasChosenFor() {
        val file = ProjectSettingsReader.parse("""{"layer_height": "0.28", "nozzle_diameter": ["0.4"]}""")!!
        assertEquals(0.28f, file.layerHeightFor(0.4f))
        assertNull(file.layerHeightFor(0.6f))
        assertNull(file.layerHeightFor(0.2f))

        // PrusaSlicer writes the nozzles as text, and with several of them the smallest one counts.
        assertEquals(0.4f, ProjectSettingsReader.parse("""{"layer_height": "0.2", "nozzle_diameter": "0.6,0.4"}""")!!.nozzleDiameter)

        // Without a nozzle in the file the height counts as long as this one can print it.
        val anyNozzle = ProjectSettingsReader.parse("""{"layer_height": "0.2"}""")!!
        assertEquals(0.2f, anyNozzle.layerHeightFor(0.4f))
        assertNull(anyNozzle.layerHeightFor(0.2f))
    }

    @Test
    fun numbersThatCannotBePrintedAreLeftOut() {
        for (height in listOf("nan", "inf", "1e60", "0", "-0.2")) {
            val file = ProjectSettingsReader.parse("""{"layer_height": "$height", "nozzle_diameter": ["nan", "0"], "wall_loops": "$height"}""")!!
            assertNull(height, file.layerHeightFor(0.4f))
            assertNull(height, file.nozzleDiameter)
        }
    }
}
