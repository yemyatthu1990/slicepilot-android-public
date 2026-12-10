package world.yemyat.slicepilot.update

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WhatsNewCatalogTest {
    @Test
    fun freshInstallReturnsNull() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 69,
                currentVersionName = "1.15.0-android",
                previousVersionCode = -1,
                previousVersionName = null,
                isUpgradedFromUntrackedVersion = false,
            )
        assertNull(result)
    }

    @Test
    fun upgradeFromUntrackedOldVersionShowsRecentHighlights() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 69,
                currentVersionName = "1.15.0-android",
                previousVersionCode = -1,
                previousVersionName = null,
                isUpgradedFromUntrackedVersion = true,
            )
        assertNotNull(result)
        assertEquals("1.15.0", result!!.currentVersionName)
        assertNull(result.previousVersionName)
        assertTrue(result.isRecentHighlightsFallback)
        assertEquals(7, result.entries.size)
        assertEquals(69, result.entries.first().versionCode)
        assertEquals(60, result.entries.last().versionCode)
    }

    @Test
    fun upgradeFrom1170To1180ShowsSliceWithoutPrinter() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 75,
                currentVersionName = "1.18.0-android",
                previousVersionCode = 74,
                previousVersionName = "1.17.0-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals(listOf(75), result!!.entries.map { it.versionCode })
        assertEquals(WhatsNewIcon.SLICE_WITHOUT_PRINTER, result.entries.single().icon)
    }

    @Test
    fun upgradeFrom1160To1180ShowsBothNewReleases() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 75,
                currentVersionName = "1.18.0-android",
                previousVersionCode = 73,
                previousVersionName = "1.16.0-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals(listOf(75, 74), result!!.entries.map { it.versionCode })
    }

    @Test
    fun upgradeFrom1160To1170ShowsCurvedText() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 74,
                currentVersionName = "1.17.0-android",
                previousVersionCode = 73,
                previousVersionName = "1.16.0-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals(listOf(74), result!!.entries.map { it.versionCode })
        assertEquals(WhatsNewIcon.TEXT_ENGRAVE, result.entries.single().icon)
    }

    @Test
    fun upgradeFrom1153To1160ShowsThePrintablesSignIn() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 73,
                currentVersionName = "1.16.0-android",
                previousVersionCode = 72,
                previousVersionName = "1.15.3-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals(listOf(73), result!!.entries.map { it.versionCode })
        assertEquals(WhatsNewIcon.PRINTABLES_SIGN_IN, result.entries.single().icon)
    }

    @Test
    fun upgradeFromTrackedPreviousVersionShowsOnlyDelta() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 69,
                currentVersionName = "1.15.0-android",
                previousVersionCode = 68,
                previousVersionName = "1.14.2-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals("1.15.0", result!!.currentVersionName)
        assertEquals("1.14.2", result.previousVersionName)
        assertFalse(result.isRecentHighlightsFallback)
        assertEquals(listOf(69), result.entries.map { it.versionCode })
    }

    @Test
    fun multiVersionJumpIncludesAllIntermediateFeatures() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 69,
                currentVersionName = "1.15.0-android",
                previousVersionCode = 62,
                previousVersionName = "1.12.2-android",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNotNull(result)
        assertEquals(listOf(69, 66, 66, 63, 63), result!!.entries.map { it.versionCode })
    }

    @Test
    fun sameOrOlderVersionShowsNothing() {
        val result =
            WhatsNewCatalog.resolve(
                currentVersionCode = 69,
                currentVersionName = "1.15.0-android",
                previousVersionCode = 69,
                previousVersionName = "1.15.0",
                isUpgradedFromUntrackedVersion = false,
            )
        assertNull(result)
    }
}
