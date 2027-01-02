package world.yemyat.slicepilot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import world.yemyat.slicepilot.ui.MakerWorldOriginPolicy
import java.io.File

class SecurityHardeningTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun makerWorldOriginPolicyAllowsFirstPartyHttpsOnly() {
        assertEquals(
            "https://makerworld.com",
            MakerWorldOriginPolicy.trustedOriginOf("https://makerworld.com/en/makerlab/parametricModelMaker?designId=123"),
        )
        assertEquals(
            "https://sub.makerworld.com",
            MakerWorldOriginPolicy.trustedOriginOf("https://SUB.MakerWorld.com/path"),
        )
        assertEquals(
            "https://bambulab.com",
            MakerWorldOriginPolicy.trustedOriginOf("https://bambulab.com/en/sign-in"),
        )
        assertEquals(
            "https://account.bambulab.com",
            MakerWorldOriginPolicy.trustedOriginOf("https://account.bambulab.com:443/login"),
        )
        assertEquals(
            "https://makerworld.com.cn",
            MakerWorldOriginPolicy.trustedOriginOf("https://makerworld.com.cn/zh"),
        )
    }

    @Test
    fun makerWorldOriginPolicyRejectsUntrustedSchemesAndLookalikes() {
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("http://makerworld.com/en"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("https://evilmakerworld.com/en"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("https://makerworld.com.evil.example/en"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("https://makerworld.com@evil.example/en"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("https://makerworld.com:8443/en"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("javascript:alert(1)"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf("file:///etc/hosts"))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf(""))
        assertNull(MakerWorldOriginPolicy.trustedOriginOf(null))
    }

    @Test
    fun makerWorldFileLinksComeFromItsOwnFileServerOnly() {
        val file = "https://makerworld.bblmw.com/makerworld/model/US1/design/2026-12-01_a.3mf?at=1&exp=2&key=a%2Bb"
        assertEquals(file, MakerWorldOriginPolicy.modelFileUrl(file))
        // The same file behind the "Open in Bambu Studio" button, as the page writes it on Windows and on a Mac.
        val wrapped = java.net.URLEncoder.encode("$file&name=Kit_Card.3mf", "UTF-8")
        assertEquals(file, MakerWorldOriginPolicy.modelFileUrl("bambustudio://open?file=$wrapped"))
        assertEquals(file, MakerWorldOriginPolicy.modelFileUrl("bambustudioopen://$wrapped"))

        assertNull(MakerWorldOriginPolicy.modelFileUrl("https://makerworld.com/en/models/1097021"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("https://makerworld.bblmw.com/makerworld/model/US1/cover.png"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("http://makerworld.bblmw.com/a.3mf"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("https://evilbblmw.com/a.3mf"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("https://bblmw.com.evil.example/a.3mf"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("https://bblmw.com@evil.example/a.3mf"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("bambustudio://open?file=https%3A%2F%2Fevil.example%2Fa.3mf"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl("bambustudio://open?file=%"))
        assertNull(MakerWorldOriginPolicy.modelFileUrl(""))
        assertNull(MakerWorldOriginPolicy.modelFileUrl(null))
    }

    @Test
    fun makerWorldOriginPolicyRedactsQueryStringsForLogs() {
        assertEquals(
            "https://bambulab.com/callback",
            MakerWorldOriginPolicy.redactedForLog("https://bambulab.com/callback?ticket=secret123#frag"),
        )
        assertTrue(MakerWorldOriginPolicy.isSafeExternalHttpUrl("https://accounts.google.com/o/oauth2/v2/auth"))
        assertFalse(MakerWorldOriginPolicy.isSafeExternalHttpUrl("javascript:alert(1)"))
        assertFalse(MakerWorldOriginPolicy.isSafeExternalHttpUrl("file:///sdcard/model.3mf"))
    }

    @Test
    fun internalIntentAuthValidatesNonceAndConfinesPaths() {
        assertTrue(InternalIntentAuth.isValidNonce(InternalIntentAuth.processNonce))
        assertFalse(InternalIntentAuth.isValidNonce(null))
        assertFalse(InternalIntentAuth.isValidNonce(""))
        assertFalse(InternalIntentAuth.isValidNonce("00000000000000000000000000000000"))

        val root = tempFolder.newFolder("app")
        val cacheDir = File(root, "cache").apply { mkdirs() }
        val filesDir = File(root, "files").apply { mkdirs() }
        val sharedPrefsDir = File(root, "shared_prefs").apply { mkdirs() }

        val validGcode = File(filesDir, "gcodes/job.gcode").apply {
            parentFile?.mkdirs()
            writeText("; gcode")
        }
        val validCache = File(cacheDir, "preview.3mf").apply { writeText("3mf") }
        val outsideFile = File(sharedPrefsDir, "elegoo_cloud.xml").apply { writeText("<map/>") }
        val traversalPath = File(cacheDir, "../shared_prefs/elegoo_cloud.xml").path

        assertEquals(
            validGcode.canonicalPath,
            InternalIntentAuth.sanitizeAppPath(validGcode.path, cacheDir, filesDir),
        )
        assertEquals(
            validCache.canonicalPath,
            InternalIntentAuth.sanitizeAppPath(validCache.path, cacheDir, filesDir),
        )
        assertNull(InternalIntentAuth.sanitizeAppPath(outsideFile.path, cacheDir, filesDir))
        assertNull(InternalIntentAuth.sanitizeAppPath(traversalPath, cacheDir, filesDir))
        assertNull(InternalIntentAuth.sanitizeAppPath("/sdcard/Download/evil.3mf", cacheDir, filesDir))
        assertNull(InternalIntentAuth.sanitizeAppPath(cacheDir.path, cacheDir, filesDir))
    }
}
