package world.yemyat.slicepilot.repo

import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PrintpalApiTest {
    // Trimmed from https://printpal.io/model/90b7b223b97e45a7877f610cacee0528 (2026-12-21).
    private val page =
        """
        <script type="application/ld+json">
        {"@context": "https://schema.org", "@type": "BreadcrumbList", "itemListElement": []}
        </script>
        <script type="application/ld+json">
        {
          "@context": "https://schema.org",
          "@type": "3DModel",
          "name": "Phone stand ",
          "description": "Headphone stand with voronoi texture3D printing settingsWall line count: 2",
          "image": ["https://cdn.printpal.io/models/a.png", "https://cdn.printpal.io/models/b.png"],
          "datePublished": "2025-03-05T06:02:07",
          "author": {"@type": "Person", "name": "INDIRECT SHAPES"},
          "isAccessibleForFree": true,
          "interactionStatistic": [
            {"@type": "InteractionCounter", "interactionType": "https://schema.org/LikeAction", "userInteractionCount": 7},
            {"@type": "InteractionCounter", "interactionType": "https://schema.org/DownloadAction", "userInteractionCount": 49}
          ]
        }
        </script>
        <div id="content" class="ql-editor model-description">
          <p>Headphone stand with voronoi texture</p><p><br></p><h2>3D printing settings</h2><p>Wall line count: 2</p>
        </div>
        <script>const price = 0.0;  // Dynamic price</script>
        """.trimIndent()

    @Test
    fun parsesModelPage() {
        val p = PrintpalApi.parseModelPage(page)
        assertEquals("Phone stand", p.name)
        assertEquals("INDIRECT SHAPES", p.author)
        assertEquals(
            listOf(
                "https://cdn.printpal.io/cdn-cgi/image/width=1280/models/a.png",
                "https://cdn.printpal.io/cdn-cgi/image/width=1280/models/b.png",
            ),
            p.images,
        )
        assertEquals(7, p.likes)
        assertEquals(49, p.downloads)
        assertEquals("2025-03-05", p.published)
        assertFalse(p.paid)
        // Paragraphs survive from the Quill block instead of the run-together JSON-LD copy.
        assertTrue(p.description, p.description.startsWith("Headphone stand with voronoi texture\n"))
        assertTrue(p.description, p.description.contains("3D printing settings\n\nWall line count: 2"))
    }

    @Test
    fun pricedModelIsPaid() {
        val paid = page.replace("const price = 0.0", "const price = 4.99")
        assertTrue(PrintpalApi.parseModelPage(paid).paid)
        val notFree = page.replace("\"isAccessibleForFree\": true", "\"isAccessibleForFree\": false")
        assertTrue(PrintpalApi.parseModelPage(notFree).paid)
    }

    @Test
    fun fileFormatPicksSliceableExtension() {
        assertEquals("Phone stand.stl", PrintpalApi.modelFileFor("u1", "Phone stand ", "stl")?.name)
        assertEquals("printpal://file/u1", PrintpalApi.modelFileFor("u1", "x", "3mf")?.url)
        // Several formats are packed into one ZIP.
        assertEquals("a_b.zip", PrintpalApi.modelFileFor("u1", "a/b", "obj, 3mf")?.name)
        assertEquals("x.zip", PrintpalApi.modelFileFor("u1", "x", "stl,zip")?.name)
        assertEquals("x.zip", PrintpalApi.modelFileFor("u1", "x", "ZIP")?.name)
        // Unknown format: assume STL. Known but unsliceable: no file.
        assertEquals("x.stl", PrintpalApi.modelFileFor("u1", "x", "")?.name)
        assertNull(PrintpalApi.modelFileFor("u1", "x", "glb"))
    }

    @Test
    fun parsesExploreRows() {
        val rows =
            JSONArray(
                """[{"uid":"449b","title":"Simple Ironing Calibration Test","display_name":"inovitek_3d",
                   "username":"inovitek3d","media":"https://cdn.printpal.io/models/7.png"},
                   {"title":"no uid"}]""",
            )
        val out = PrintpalApi.parseExploreRows(rows)
        assertEquals(1, out.size)
        assertEquals("printpal", out[0].source)
        assertEquals("449b", out[0].id)
        assertEquals("inovitek_3d", out[0].author)
        assertEquals("https://cdn.printpal.io/cdn-cgi/image/width=512/models/7.png", out[0].thumbnailUrl)
    }

    @Test
    fun resizesOnlyPrintpalCdnImages() {
        val cf = "https://imagedelivery.net/x/y/public"
        assertEquals(cf, PrintpalApi.resized(cf, 512))
        val done = "https://cdn.printpal.io/cdn-cgi/image/width=512/models/a.png"
        assertEquals(done, PrintpalApi.resized(done, 1280))
    }

    @Test
    fun providerIdForPrintpalUrls() {
        assertEquals("printpal", modelProviderIdFor("printpal://file/abc"))
        assertEquals(
            "printpal",
            modelProviderIdFor("https://s3-us-east-2.amazonaws.com/printpal-modelshare-platform/x.stl"),
        )
    }
}
