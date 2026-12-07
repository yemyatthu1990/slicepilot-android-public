package world.yemyat.slicepilot.cloud

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class ElegooCloudMqttClientIdTest {
    @Test
    fun `buildCloudMqttClientId uses android slicer namespace distinct from mobile app and desktop`() {
        val id = ElegooCloudClient.buildCloudMqttClientId(" 998877 ")
        assertEquals("elegooslicer_android_998877", id)
        assertFalse(id.startsWith("elegooapp"))
        assertFalse(id.startsWith("elegooslicer_win_"))
        assertFalse(id.startsWith("elegooslicer_mac_"))
        assertFalse(id.startsWith("elegooslicer_linux_"))
    }
}
