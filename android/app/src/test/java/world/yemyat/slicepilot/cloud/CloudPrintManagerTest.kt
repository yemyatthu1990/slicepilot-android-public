package world.yemyat.slicepilot.cloud

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.cloud.CloudPrintManager.Companion.RtmSessionAction

class CloudPrintManagerTest {
    @Test
    fun `cold start creates new RTM client`() {
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = false,
                currentUser = null,
                currentToken = null,
                targetUser = "u1",
                targetToken = "tok1",
                forceReconnect = false,
            )
        assertEquals(RtmSessionAction.RECREATE_CLIENT, action)
    }

    @Test
    fun `same user and identical cached token reuses session without renewToken`() {
        // Covers startCloudCamera: ensureConnected(cred) -> cloudRtc.start() -> publishRaw("start")
        // and 30 s heartbeats within the 5-minute credential cache window.
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = true,
                currentUser = "u1",
                currentToken = "tok1",
                targetUser = "u1",
                targetToken = "tok1",
                forceReconnect = false,
            )
        assertEquals(RtmSessionAction.REUSE, action)
    }

    @Test
    fun `same user with rotated token renews token in place`() {
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = true,
                currentUser = "u1",
                currentToken = "tok1",
                targetUser = "u1",
                targetToken = "tok2",
                forceReconnect = false,
            )
        assertEquals(RtmSessionAction.RENEW_TOKEN, action)
    }

    @Test
    fun `same user with forceReconnect re-logs in on same client without RtmClient release`() {
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = true,
                currentUser = "u1",
                currentToken = "tok1",
                targetUser = "u1",
                targetToken = "tok2",
                forceReconnect = true,
            )
        assertEquals(RtmSessionAction.RELOGIN_SAME_CLIENT, action)
    }

    @Test
    fun `different RTM user recreates client`() {
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = true,
                currentUser = "u1",
                currentToken = "tok1",
                targetUser = "u2",
                targetToken = "tok2",
                forceReconnect = false,
            )
        assertEquals(RtmSessionAction.RECREATE_CLIENT, action)
    }

    @Test
    fun `same user with cleared token attempts renew before falling back to relogin`() {
        val action =
            CloudPrintManager.decideRtmSessionAction(
                hasClient = true,
                currentUser = "u1",
                currentToken = null,
                targetUser = "u1",
                targetToken = "tok1",
                forceReconnect = false,
            )
        assertEquals(RtmSessionAction.RENEW_TOKEN, action)
    }

    @Test
    fun `only a failed connection is worth another try`() {
        for (error in listOf(
            "printer response timed out",
            "publish timed out",
            "RTM not connected",
            "RTM ERROR: publish failed, error code: NOT_CONNECTED, reason: Perform operation failed due to RTM service is not connected.",
        )) {
            assertTrue(error, CloudPrintManager.isRtmTransportError(error))
        }
        val offline = "RTM ERROR: publish failed, error code: CHANNEL_RECEIVER_OFFLINE, reason: user now is offline"
        for (error in listOf(
            CloudPrintManager.friendlyErrorCode(1009),
            CloudPrintManager.friendlyErrorCode(1010),
            CloudPrintManager.friendlyErrorCode(1012),
            offline,
            CloudPrintManager.friendlyRtmError(offline),
        )) {
            assertFalse(error, CloudPrintManager.isRtmTransportError(error))
        }
    }
}
