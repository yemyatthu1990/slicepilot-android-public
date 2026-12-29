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
}
