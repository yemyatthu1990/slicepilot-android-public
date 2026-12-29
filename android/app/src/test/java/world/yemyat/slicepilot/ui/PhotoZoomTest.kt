package world.yemyat.slicepilot.ui

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PhotoZoomTest {
    private val phone = Size(1080f, 2400f)
    private val middle = Offset(540f, 1200f)

    private fun landscape() = PhotoZoom().apply { fit(Size(1600f, 1200f), phone) }

    /** The spot of the photo, in its own px at scale 1, that lies under [at]. */
    private fun PhotoZoom.under(at: Offset) = (at - middle - offset) / scale

    @Test
    fun startsWithAllOfThePhoto() {
        val zoom = landscape()
        assertEquals(1f, zoom.scale, 0f)
        assertEquals(1080f, zoom.drawnEdge, 0.1f)
        assertFalse(zoom.zoomed)
    }

    @Test
    fun whatIsUnderTheFingersStaysThere() {
        // As tall as the screen, so that there is room both ways.
        val zoom = PhotoZoom().apply { fit(Size(540f, 1200f), phone) }
        val fingers = Offset(800f, 900f)
        val spot = zoom.under(fingers)
        for (step in listOf(1.3f, 1.4f, 1.5f)) zoom.transform(step, Offset.Zero, fingers)
        assertEquals(2.73f, zoom.scale, 0.001f)
        assertEquals(spot.x, zoom.under(fingers).x, 0.1f)
        assertEquals(spot.y, zoom.under(fingers).y, 0.1f)
        // Moving both fingers takes it along.
        zoom.transform(1f, Offset(-40f, 25f), fingers)
        assertEquals(spot.x, zoom.under(fingers + Offset(-40f, 25f)).x, 0.1f)
        assertEquals(spot.y, zoom.under(fingers + Offset(-40f, 25f)).y, 0.1f)
    }

    @Test
    fun zoomStaysBetweenAllOfItAndFiveTimes() {
        val zoom = landscape()
        zoom.transform(0.2f, Offset.Zero, middle)
        assertEquals(1f, zoom.scale, 0f)
        zoom.transform(40f, Offset.Zero, middle)
        assertEquals(5f, zoom.scale, 0f)
    }

    @Test
    fun edgesStayAtTheEdges() {
        val zoom = landscape()
        zoom.transform(2f, Offset(9000f, 9000f), middle)
        // 2160 x 1620 on 1080 x 2400: half the difference sideways, and none up or down.
        assertEquals(540f, zoom.offset.x, 0.1f)
        assertEquals(0f, zoom.offset.y, 0.1f)
        zoom.transform(1f, Offset(-9000f, 0f), middle)
        assertEquals(-540f, zoom.offset.x, 0.1f)
        zoom.transform(0.1f, Offset.Zero, middle)
        assertEquals(0f, zoom.offset.getDistance(), 0f)
    }

    @Test
    fun oneFingerPagesUntilThePhotoHasMoreToShow() {
        val zoom = landscape()
        assertFalse("all of it shows: that is a swipe to the next", zoom.takes(Offset(-30f, 0f)))
        assertFalse("or a pull down to close", zoom.takes(Offset(0f, 30f)))
        zoom.transform(2f, Offset.Zero, middle)
        assertTrue(zoom.takes(Offset(-30f, 5f)))
        assertTrue(zoom.takes(Offset(30f, 5f)))
        assertTrue("zoomed in, down doesn't close it", zoom.takes(Offset(5f, 30f)))
        zoom.transform(1f, Offset(-9000f, 0f), middle)
        assertFalse("at its right edge: on to the next photo", zoom.takes(Offset(-30f, 5f)))
        assertTrue(zoom.takes(Offset(30f, 5f)))
    }

    @Test
    fun turningThePhoneKeepsTheZoomWithinTheEdges() {
        val zoom = landscape()
        zoom.transform(3f, Offset(9000f, 0f), middle)
        assertEquals(1080f, zoom.offset.x, 0.1f)
        zoom.fit(Size(1600f, 1200f), Size(2400f, 1080f))
        assertEquals(3f, zoom.scale, 0f)
        // Now 1440 x 1080, three times that is 4320 wide.
        assertEquals(960f, zoom.offset.x, 0.1f)
        zoom.reset()
        assertEquals(1440f, zoom.drawnEdge, 0.1f)
        assertEquals(Offset.Zero, zoom.offset)
    }

    @Test
    fun nothingHappensBeforeThePhotoIsThere() {
        val zoom = PhotoZoom()
        zoom.transform(3f, Offset(50f, 50f), middle)
        assertEquals(1f, zoom.scale, 0f)
        zoom.fit(Size.Zero, phone)
        zoom.fit(Size(100f, 100f), Size.Zero)
        zoom.transform(3f, Offset(50f, 50f), middle)
        assertEquals(1f, zoom.scale, 0f)
        assertEquals(PHOTO_PAGE, photoSizeFor(zoom.drawnEdge))
    }

    @Test
    fun sharperCopiesOnlyForWhatIsDrawnBigger() {
        assertEquals(PHOTO_PAGE, photoSizeFor(1080f))
        assertEquals("portrait on a 1440 px phone", PHOTO_PAGE, photoSizeFor(1920f))
        assertEquals("landscape on a tablet", PHOTO_WIDE, photoSizeFor(2133f))
        assertEquals("zoomed in", PHOTO_DETAIL, photoSizeFor(2700f))
        assertEquals(PHOTO_DETAIL, photoSizeFor(9000f))
    }
}
