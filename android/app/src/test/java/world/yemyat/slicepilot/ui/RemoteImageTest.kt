package world.yemyat.slicepilot.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** The addresses the sites answer with a smaller copy; checked against each of them on 2026-12-29. */
class RemoteImageTest {
    @Test
    fun printablesHasItsCopiesInFixedBoxes() {
        val photo = "https://media.printables.com/media/prints/3161/images/20206_70fde6a0/benchy.v2.jpg"
        val copies = "https://media.printables.com/media/prints/3161/images/20206_70fde6a0/thumbs/inside"
        assertEquals("$copies/320x240/jpg/benchy.v2.webp", sizedUrl(photo, 192))
        assertEquals("$copies/640x480/jpg/benchy.v2.webp", sizedUrl(photo, PHOTO_TILE))
        assertEquals("$copies/1600x1200/jpg/benchy.v2.webp", sizedUrl(photo, 720))
        assertEquals("$copies/1920x1440/jpg/benchy.v2.webp", sizedUrl(photo, PHOTO_PAGE))
        assertEquals("$copies/1920x1440/jpg/benchy.v2.webp", sizedUrl(photo, PHOTO_WIDE))
        assertEquals("zoomed in, only the original will do", photo, sizedUrl(photo, PHOTO_DETAIL))
    }

    @Test
    fun printablesCommentPhotosToo() {
        assertEquals(
            "https://media.printables.com/media/comment_images/5d/48c1bc/thumbs/inside/640x480/PNG/img_1645.webp",
            sizedUrl("https://media.printables.com/media/comment_images/5d/48c1bc/img_1645.PNG", PHOTO_TILE),
        )
    }

    @Test
    fun printablesProfilePicturesToo() {
        // One of them is 8 MB.
        assertEquals(
            "https://media.printables.com/media/auth/avatars/02/thumbs/inside/320x240/jpg/0209a549.webp",
            sizedUrl("https://media.printables.com/media/auth/avatars/02/0209a549.jpg", 96),
        )
        assertEquals(
            "https://media.printables.com/media/auth/thumbs/inside/320x240/png/01002f8a.webp",
            sizedUrl("https://media.printables.com/media/auth/01002f8a.png", 96),
        )
        val copy = "https://media.printables.com/media/auth/avatars/1f/thumbs/cover/320x320/jpg/me.webp"
        assertEquals(copy, sizedUrl(copy, 96))
    }

    @Test
    fun makerworldAndNexprintResizeToABox() {
        val mw = "https://makerworld.bblmw.com/makerworld/model/1/design/3e9a.jpeg"
        assertEquals("$mw?x-oss-process=image/resize,m_lfit,w_1600,h_1600", sizedUrl(mw, PHOTO_PAGE))
        assertEquals("$mw?v=2&x-oss-process=image/resize,m_lfit,w_512,h_512", sizedUrl("$mw?v=2", PHOTO_TILE))
        val sized = "$mw?x-oss-process=image/resize,w_200"
        assertEquals(sized, sizedUrl(sized, PHOTO_PAGE))
        val nex = "https://np.nexprint.com/images/20040/2da1.png"
        assertEquals("$nex?x-oss-process=image/resize,m_lfit,w_3072,h_3072/format,webp", sizedUrl(nex, PHOTO_DETAIL))
        val gif = "https://np.nexprint.com/images/20040/2da1.GIF"
        assertEquals("$gif?x-oss-process=image/resize,m_lfit,w_512,h_512/format,jpg", sizedUrl(gif, PHOTO_TILE))
    }

    @Test
    fun thingiverseLosesItsWhiteBars() {
        val source = "https://resize.thingiverse.com/?url=https://cdn.thingiverse.com/assets/ee/dc/3DBenchy.JPG"
        assertEquals(
            "$source&w=1600&h=1600&fit=inside&cbg=white&n=1&we&output=webp",
            sizedUrl("$source&w=1024&h=1024&fit=contain&cbg=white&n=-1", PHOTO_PAGE),
        )
    }

    @Test
    fun printpalTakesAnyWidth() {
        assertEquals(
            "https://cdn.printpal.io/cdn-cgi/image/width=512/models/width=9.png",
            sizedUrl("https://cdn.printpal.io/cdn-cgi/image/width=1280/models/width=9.png", PHOTO_TILE),
        )
    }

    @Test
    fun otherAddressesStayAsTheyAre() {
        for (url in listOf(
            "https://images.cults3d.com/abc=/516x516/filters:no_upscale()/https://fbi.cults3d.com/u/1.jpg",
            "https://cdn.thingiverse.com/site/img/default/avatar.jpg",
            "https://media.printables.com/media/prints/3161/images/20206/noending",
        )) {
            for (size in listOf(96, PHOTO_TILE, PHOTO_DETAIL)) assertEquals(url, sizedUrl(url, size))
        }
    }
}
