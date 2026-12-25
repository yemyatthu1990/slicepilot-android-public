package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Test

class CloudOnlineStatusTest {
    private val report = """{"deviceCode":"SN1","reportValue":"{\"extruder\":{\"temperature\":41}}"}"""

    /** What the app hears about the printer being online. */
    private fun heard(
        payload: String,
        retained: Boolean = false,
    ): List<Pair<String, Boolean>> =
        runBlocking {
            val mqtt = MqttManager()
            val heard = mutableListOf<Pair<String, Boolean>>()
            val job = launch(Dispatchers.Unconfined) { mqtt.onlineUpdates.collect { heard += it } }
            mqtt.handle("app/v1/user/device/data", payload, retained)
            yield()
            job.cancel()
            heard
        }

    @Test
    fun `on and off messages count`() {
        assertEquals(listOf("SN1" to true), heard("""{"deviceCode":"SN1","onlineStatus":1}"""))
        assertEquals(listOf("SN1" to false), heard("""{"deviceCode":"SN1","onlineStatus":0}"""))
        assertEquals(listOf("SN1" to true), heard("""{"deviceCode":"SN1","onlineStatus":"1"}"""))
    }

    @Test
    fun `a message without a value does not take the printer offline`() {
        assertEquals(emptyList<Any>(), heard("""{"deviceCode":"SN1"}"""))
        assertEquals(emptyList<Any>(), heard("""{"deviceCode":"SN1","onlineStatus":null}"""))
        assertEquals(emptyList<Any>(), heard("""{"deviceCode":"SN1","onlineStatus":""}"""))
    }

    @Test
    fun `a printer that reports is online, an old report proves nothing`() {
        assertEquals(listOf("SN1" to true), heard(report))
        assertEquals(emptyList<Any>(), heard(report, retained = true))
    }

    @Test
    fun `an offline message that carries the last report still means offline`() {
        assertEquals(listOf("SN1" to false), heard(report.dropLast(1) + ""","onlineStatus":0}"""))
    }
}
