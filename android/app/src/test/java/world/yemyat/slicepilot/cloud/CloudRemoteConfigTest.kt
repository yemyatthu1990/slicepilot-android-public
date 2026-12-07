package world.yemyat.slicepilot.cloud

import org.junit.Assert.assertEquals
import org.junit.Test

class CloudRemoteConfigTest {
    @Test
    fun `resolveClientId uses valid remote override or falls back to build default`() {
        assertEquals("Nexprint", CloudRemoteConfig.resolveClientId(" Nexprint ", "account"))
        assertEquals("account", CloudRemoteConfig.resolveClientId(null, "account"))
        assertEquals("account", CloudRemoteConfig.resolveClientId("", "account"))
        assertEquals("account", CloudRemoteConfig.resolveClientId("bad/id", "account"))
    }

    @Test
    fun `resolveMqttPrefix accepts valid prefixes and rejects unsafe overrides`() {
        assertEquals("elegooslicer_android_", CloudRemoteConfig.resolveMqttPrefix(null))
        assertEquals("elegooslicer_android_", CloudRemoteConfig.resolveMqttPrefix("   "))
        assertEquals("elegooslicer_linux_", CloudRemoteConfig.resolveMqttPrefix(" elegooslicer_linux_ "))
        assertEquals("elegooslicer_android_", CloudRemoteConfig.resolveMqttPrefix("bad prefix!"))
    }

    @Test
    fun `buildCloudMqttClientId applies remote prefix override`() {
        assertEquals(
            "elegooslicer_linux_998877",
            ElegooCloudClient.buildCloudMqttClientId(" 998877 ", prefix = "elegooslicer_linux_"),
        )
        assertEquals(
            "elegooslicer_android_998877",
            ElegooCloudClient.buildCloudMqttClientId("998877", prefix = ""),
        )
    }

    @Test
    fun `buildAgoraTokenPath supports default, override, and none`() {
        assertEquals(
            "/api/v1/device-management-server/device/list/agora-token?source=slicer",
            ElegooCloudClient.buildAgoraTokenPath("/api/v1/device-management-server", source = ""),
        )
        assertEquals(
            "/api/v1/device-management-server/device/list/agora-token?source=app",
            ElegooCloudClient.buildAgoraTokenPath("/api/v1/device-management-server", source = "app"),
        )
        assertEquals(
            "/api/v1/device-management-server/device/list/agora-token",
            ElegooCloudClient.buildAgoraTokenPath("/api/v1/device-management-server", source = "none"),
        )
        assertEquals(
            "/api/v1/device-management-server/device/list/agora-token?source=slicer",
            ElegooCloudClient.buildAgoraTokenPath("/api/v1/device-management-server", source = "bad/source"),
        )
    }
}
