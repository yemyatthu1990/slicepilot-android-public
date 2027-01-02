package world.yemyat.slicepilot.repo

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ModelBrowserHttpTest {
    private fun sizes(vararg names: String) =
        JSONArray(
            names.map {
                val (type, size) = it.split(" ")
                JSONObject().put("type", type).put("size", size).put("url", "https://t/$type-$size")
            },
        )

    @Test
    fun thingiversePhotosAreTheLargestRender() {
        val all =
            sizes("thumb large", "preview featured", "preview card", "preview large", "display large", "display medium", "display small")
        assertEquals("https://t/display-large", pickImageSize(all))
        assertEquals("https://t/preview-large", pickImageSize(sizes("thumb large", "preview card", "preview large")))
        assertNull(pickImageSize(JSONArray()))
        assertNull(pickImageSize(null))
    }

    @Test
    fun makerWorldPageOpensWithTheFilesPrintProfile() {
        assertEquals(
            "https://makerworld.com/en/models/1097021#profileId-1161413",
            MakerworldApi.pageUrl("1097021", "makerworld://instance/1161413"),
        )
        // The older kind of reference has no such number: the page then starts with its first profile.
        assertEquals("https://makerworld.com/en/models/1097021", MakerworldApi.pageUrl("1097021", "makerworld://profile/2/US1"))
    }
}
