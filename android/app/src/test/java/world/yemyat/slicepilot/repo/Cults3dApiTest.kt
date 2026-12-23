package world.yemyat.slicepilot.repo

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class Cults3dApiTest {
    @get:Rule
    val tmp = TemporaryFolder()

    // What JS_READ in CultsWeb makes of the site's pages (2026-12-23).
    private fun rows(vararg row: String) = JSONObject("""{"rows":[${row.joinToString(",")}]}""")

    private val turtle =
        """{"slug":"flexi-turtle","name":"Flexi turtle","image":"https://images.cults3d.com/a/246x246/turtle.png","price":""}"""

    private fun page(
        price: String = "",
        free: Boolean = true,
        tip: Boolean = false,
    ) = JSONObject(
        """{"url":"https://cults3d.com/en/3d-model/game/flexi-turtle","name":"Flexi turtle","author":"maker",
           "published":"2021-05-30T08:04:40Z","price":"$price","free":$free,"tip":$tip,
           "images":["https://images.cults3d.com/1.png","","data:,x"],"files":["turtle.stl","readme.pdf","t%C3%BCr.3mf"],
           "likes":12,"downloads":1200,"license":"CC BY","description":"Prints in place.\nNo supports."}""",
    )

    private fun detail(page: JSONObject) = Cults3dApi.parseDetail(Cults3dApi.parseRows(rows(turtle)).single(), page)

    @Test
    fun aCardBecomesAListing() {
        val m = Cults3dApi.parseRows(rows(turtle)).single()
        assertEquals("cults3d", m.source)
        assertEquals("flexi-turtle", m.id)
        assertEquals("Flexi turtle", m.name)
        assertEquals("https://images.cults3d.com/a/246x246/turtle.png", m.thumbnailUrl)
        assertNull(m.price)
        assertNull(m.author)
    }

    @Test
    fun aPricedCardKeepsItsPriceAndABrokenOneIsDropped() {
        val list = Cults3dApi.parseRows(rows("""{"slug":"rhino","name":"Rhino","image":"","price":"€ 4.50"}""", """{"slug":""}""", "null"))
        assertEquals("€ 4.50", list.single().price)
        assertNull(list.single().thumbnailUrl)
        assertTrue(Cults3dApi.parseRows(JSONObject()).isEmpty())
    }

    @Test
    fun aFreeModelListsItsFilesForThePicker() {
        val d = detail(page())
        assertNull(d.webDownloadUrl)
        assertEquals("maker", d.listing.author)
        assertEquals(1200, d.listing.downloads)
        assertEquals(12, d.likes)
        assertEquals("2021-05-30", d.published)
        assertEquals("Prints in place.\nNo supports.\n\nCC BY", d.description)
        assertEquals(listOf("https://images.cults3d.com/1.png"), d.images)
        assertEquals(listOf("turtle.stl", "tür.3mf"), d.files.map { it.name })
        assertEquals("flexi-turtle" to false, Cults3dApi.parseFileRef(d.files.first().url))
    }

    @Test
    fun aPaidModelStaysOnTheSite() {
        val d = detail(page(price = "€ 0.61", free = false))
        assertEquals("https://cults3d.com/en/3d-model/game/flexi-turtle", d.webDownloadUrl)
        assertEquals("€ 0.61", d.listing.price)
        // "€ 1.75+" is a price the buyer picks, but not below that.
        assertEquals(d.webDownloadUrl, detail(page(price = "€ 1.75+", free = true, tip = true)).webDownloadUrl)
        // No download button this app knows: the page itself is the safe way.
        assertEquals(d.webDownloadUrl, detail(page(free = false)).webDownloadUrl)
    }

    @Test
    fun aModelThatIsGoneIsAnError() {
        assertTrue(runCatching { detail(JSONObject("""{"gone":true}""")) }.isFailure)
        assertTrue(runCatching { detail(page().put("url", "https://evil.example/")) }.isFailure)
    }

    @Test
    fun fileRefsRoundTrip() {
        assertEquals("a-b" to false, Cults3dApi.parseFileRef("cults3d://file/a-b/one-of"))
        assertNull(Cults3dApi.parseFileRef("cults3d://file/"))
        assertNull(Cults3dApi.parseFileRef("https://cults3d.com/a/only"))
        assertEquals("cults3d", modelProviderIdFor("cults3d://file/a-b/only"))
    }

    @Test
    fun credentialsCannotBreakOutOfTheSignInScript() {
        val script = CultsWeb.signInScript("a@b.c", "x\");alert(1);//\\")
        assertTrue(script.contains("""b.set('user[password]',"x\");alert(1);//\\");"""))
    }

    @Test
    fun onlyDownloadPathsAreFollowed() {
        assertTrue(CultsWeb.DOWNLOAD_PATH.matches("/en/downloads/123?creation=eyJ_a-b%3D%3D--9f"))
        assertFalse(CultsWeb.DOWNLOAD_PATH.matches("//evil.example/en/downloads/1?creation=a"))
        assertFalse(CultsWeb.DOWNLOAD_PATH.matches("/en/orders/1"))
    }

    @Test
    fun onlyHttpsCultsHostsCount() {
        assertTrue(Cults3dApi.isCultsUrl("https://cults3d.com/en/users/sign-in"))
        assertTrue(Cults3dApi.isCultsUrl("https://files.cults3d.com/x.stl"))
        assertFalse(Cults3dApi.isCultsUrl("http://cults3d.com/en"))
        assertFalse(Cults3dApi.isCultsUrl("https://evilcults3d.com/"))
        assertFalse(Cults3dApi.isCultsUrl("https://cults3d.com.evil.example/"))
        assertFalse(Cults3dApi.isCultsUrl("https://cults3d.com@evil.example/"))
        assertFalse(Cults3dApi.isCultsUrl(null))
    }

    private fun zip(vararg entries: Pair<String, String>): File {
        val f = tmp.newFile("download.zip")
        ZipOutputStream(f.outputStream()).use { z ->
            entries.forEach { (n, body) ->
                z.putNextEntry(ZipEntry(n))
                z.write(body.toByteArray())
                z.closeEntry()
            }
        }
        return f
    }

    @Test
    fun zipGivesItsLargestStl() {
        val out = File(unwrapModelZip(zip("a/small.stl" to "1", "../../big.stl" to "12345", "note.txt" to "123456789").path))
        assertEquals("big.stl", out.name)
        assertEquals(tmp.root.canonicalPath, out.canonicalFile.parent)
        assertEquals("12345", out.readText())
    }

    @Test
    fun thePickedFileComesOutOfTheZip() {
        val f = zip("kit/Head_big.stl" to "123456789", "kit/Body-part 1.stl" to "12")
        val out = File(extractFromModelZip(f.path, "Body part_1.stl", only = false))
        assertEquals("Body-part 1.stl", out.name)
        assertEquals("12", out.readText())
    }

    @Test
    fun encodedNamesAreReadable() {
        assertEquals("female_dişi.stl", percentDecoded("female_di%C5%9Fi.stl"))
        assertEquals("tree+3d.stl", percentDecoded("tree+3d.stl"))
        assertEquals("100%.stl", percentDecoded("100%.stl"))
        val f = zip("me/latch/female_di%C5%9Fi.stl" to "12", "me/latch/..%2F..%2Fup.stl" to "3")
        assertEquals("female_dişi.stl", File(extractFromModelZip(f.path, "female_dişi.stl", only = false)).name)
        assertEquals(tmp.root.canonicalPath, File(extractFromModelZip(f.path, "../../up.stl", only = false)).canonicalFile.parent)
    }

    @Test
    fun aMissingFileIsAnErrorUnlessItIsTheOnlyOne() {
        val f = zip("renamed.stl" to "12")
        assertTrue(runCatching { extractFromModelZip(f.path, "turtle.stl", only = false) }.isFailure)
        assertEquals("renamed.stl", File(extractFromModelZip(f.path, "turtle.stl", only = true)).name)
    }

    @Test
    fun aZipInsideTheZipIsUnpackedToo() {
        val inner = java.io.ByteArrayOutputStream()
        ZipOutputStream(inner).use {
            it.putNextEntry(ZipEntry("body.stl"))
            it.write("abc".toByteArray())
            it.closeEntry()
        }
        val f = tmp.newFile("outer.zip")
        ZipOutputStream(f.outputStream()).use {
            it.putNextEntry(ZipEntry("Body.stl.zip"))
            it.write(inner.toByteArray())
            it.closeEntry()
        }
        assertEquals("abc", File(extractFromModelZip(f.path, "Body.stl.zip", only = false)).readText())
    }

    @Test
    fun threeMfAndPlainStlAreLeftAlone() {
        val mf = zip("3D/3dmodel.model" to "<model/>", "extra.stl" to "1")
        assertEquals(mf.path, unwrapModelZip(mf.path))
        val stl = tmp.newFile("part.stl").apply { writeText("solid x") }
        assertEquals(stl.path, unwrapModelZip(stl.path))
    }

    @Test
    fun `an unseen page loads itself and the whole check, but no pictures or trackers`() {
        for (needed in listOf(
            "https://cults3d.com/en/creations/popular",
            "https://assets.cults3d.com/assets/application.js",
            "https://challenges.cloudflare.com/turnstile/v0/api.js",
            "https://brunhild.challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/i/1",
            "blob:https://challenges.cloudflare.com/1",
        )) {
            assertFalse(needed, CultsWeb.isExtra(needed, isImage = false))
        }
        assertFalse(CultsWeb.isExtra("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/di/1", isImage = true))
        assertFalse(CultsWeb.isExtra("https://cults3d.com/cdn-cgi/challenge-platform/h/g/cmg/1", isImage = true))
        assertTrue(CultsWeb.isExtra("https://images.cults3d.com/1.png", isImage = true))
        assertTrue(CultsWeb.isExtra("https://www.googletagmanager.com/gtm.js", isImage = false))
        assertTrue(CultsWeb.isExtra("https://notchallenges.cloudflare.com.example/", isImage = false))
    }

    @Test
    fun `only ad servers are blocked on a page the user sees`() {
        assertTrue(CultsWeb.isAd("https://scripts.opti-digital.com/modules/?site=cults3d_com"))
        assertTrue(CultsWeb.isAd("https://securepubads.g.doubleclick.net/tag/js/gpt.js"))
        for (needed in listOf(
            "https://cults3d.com/en/cart",
            "https://js.stripe.com/v3/",
            "https://www.paypal.com/sdk/js",
            "https://challenges.cloudflare.com/turnstile/v0/api.js",
            "https://notdoubleclick.net/",
            null,
        )) {
            assertFalse(needed.toString(), CultsWeb.isAd(needed))
        }
    }
}
