package world.yemyat.slicepilot.cloud

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LanPrintManagerTest {

    private val mgr = LanPrintManager()

    @Test
    fun testParseCanvasStatusResponse() {
        val payload = """
        {
            "id": 2005,
            "result": {
                "active_canvas_id": 0,
                "active_tray_id": 1,
                "canvas_list": [
                    {
                        "canvas_id": 0,
                        "tray_list": [
                            {
                                "tray_id": 0,
                                "filament_type": "PLA",
                                "filament_name": "Elegoo PLA White",
                                "filament_color": "#FFFFFF",
                                "status": 1
                            },
                            {
                                "tray_id": 1,
                                "filament_type": "PETG",
                                "filament_name": "Elegoo PETG Red",
                                "filament_color": "E53935",
                                "status": 1
                            }
                        ]
                    }
                ]
            }
        }
        """.trimIndent()

        val info = mgr.parseLanFilamentMessage(payload)
        assertNotNull(info)
        assertTrue(info!!.present)
        assertEquals(2, info.trays.size)
        assertEquals("PETG", info.name) // active tray
        assertEquals("#E53935", info.colorHex)
        assertEquals("PLA", info.trays[0].type)
        assertEquals("#FFFFFF", info.trays[0].colorHex)
        assertEquals("PETG", info.trays[1].type)
        assertEquals("#E53935", info.trays[1].colorHex)
    }

    @Test
    fun testParseMonoFilamentStatusResponse() {
        val payload = """
        {
            "id": 1002,
            "result": {
                "mono_filament_info": {
                    "filament_type": "PLA-CF",
                    "filament_name": "Elegoo PLA-CF Black",
                    "filament_color": "212121"
                }
            }
        }
        """.trimIndent()

        val info = mgr.parseLanFilamentMessage(payload)
        assertNotNull(info)
        assertTrue(info!!.present)
        assertEquals("PLA-CF", info.name)
        assertEquals("#212121", info.colorHex)
        assertEquals(1, info.trays.size)
        assertEquals("PLA-CF", info.trays[0].type)
        assertEquals("#212121", info.trays[0].colorHex)
    }

    @Test
    fun testParseFlatFilamentKeys() {
        val payload = """
        {
            "filament_type": "ABS",
            "filament_color": "#1E88E5"
        }
        """.trimIndent()

        val info = mgr.parseLanFilamentMessage(payload)
        assertNotNull(info)
        assertTrue(info!!.present)
        assertEquals("ABS", info.name)
        assertEquals("#1E88E5", info.colorHex)
    }

    private val twoSlots = listOf(PrintSlot(t = 0, canvasId = 0, trayId = 0), PrintSlot(t = 1, canvasId = 0, trayId = 2))

    private fun canvasReply(list: String) =
        JSONObject("""{"id":3000,"method":2005,"result":{"canvas_info":{"active_canvas_id":0,"active_tray_id":-1,"canvas_list":$list},"error_code":0}}""")

    @Test
    fun withoutACanvasAPrintStartsWithoutSlots() {
        // The answer of firmware 02.02.00.03 without a Canvas: four empty places, not connected.
        val tray = """{"filament_color":"","filament_name":"","filament_type":"","status":0,"tray_id":0}"""
        val reply = canvasReply("""[{"canvas_id":0,"connected":0,"tray_list":[$tray,$tray,$tray,$tray]}]""")
        assertEquals(emptyList<PrintSlot>(), LanPrintManager.slotsForStart(twoSlots) { reply })
    }

    @Test
    fun slotsStayUnlessThePrinterSaysThereIsNoCanvas() {
        val replies =
            listOf(
                canvasReply("""[{"canvas_id":0,"connected":1,"tray_list":[]}]"""),
                canvasReply("""[{"canvas_id":0,"connected":0},{"canvas_id":1,"connected":1}]"""),
                canvasReply("""[{"canvas_id":0,"tray_list":[]}]"""),
                canvasReply("[]"),
                JSONObject("""{"id":3000,"method":2005,"result":{"error_code":1001}}"""),
                null,
            )
        for (reply in replies) assertEquals("$reply", twoSlots, LanPrintManager.slotsForStart(twoSlots) { reply })
    }

    @Test
    fun aPrintWithoutSlotsAsksNothing() {
        assertEquals(emptyList<PrintSlot>(), LanPrintManager.slotsForStart(emptyList()) { error("asked") })
    }

    @Test
    fun anAddressBelongsToAnotherNetworkOutsideItsPrefix() {
        fun same(a: String, b: String, prefix: Int) = LanPrintManager.isSameNetwork(a, b, prefix)
        assertTrue(same("192.168.1.20", "192.168.1.77", 24))
        assertFalse(same("192.168.1.20", "192.168.2.20", 24))
        assertTrue("one network of 512 addresses", same("192.168.0.20", "192.168.1.77", 23))
        assertFalse(same("10.0.0.5", "192.168.1.5", 8))
        assertFalse(same("printer.local", "192.168.1.5", 24))
        assertFalse(same("192.168.1.5", "fe80::1%wlan0", 64))
    }
}
