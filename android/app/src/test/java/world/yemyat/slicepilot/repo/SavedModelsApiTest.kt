package world.yemyat.slicepilot.repo

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SavedModelsApiTest {
    @Test
    fun makerworldParseDesignListHandlesHitsAndWrappedDesigns() {
        val hitsJson =
            """
            {
              "total": 2,
              "hits": [
                {
                  "id": 40146,
                  "title": "Benchy Bambu Pla Basic",
                  "cover": "https://makerworld.bblmw.com/benchy.jpg",
                  "downloadCount": 545451,
                  "designCreator": {"uid": 123, "name": "Bambu Lab"},
                  "customizedByMakerLab": true
                },
                {
                  "design": {
                    "id": 99999,
                    "title": "Nested Gridfinity",
                    "coverUrl": "https://makerworld.bblmw.com/grid.jpg",
                    "downloadCount": 120,
                    "designCreator": {"uid": 456, "name": "Maker"}
                  }
                }
              ]
            }
            """.trimIndent()

        val parsed = MakerworldApi.parseDesignList(hitsJson)
        assertEquals(2, parsed.size)
        assertEquals("40146", parsed[0].id)
        assertEquals("Benchy Bambu Pla Basic", parsed[0].name)
        assertEquals("Bambu Lab", parsed[0].author)
        assertEquals("https://makerworld.bblmw.com/benchy.jpg", parsed[0].thumbnailUrl)
        assertEquals(545451, parsed[0].downloads)
        assertTrue(parsed[0].customizable)
        assertEquals("99999", parsed[1].id)
        assertEquals("Nested Gridfinity", parsed[1].name)
        assertEquals("https://makerworld.bblmw.com/grid.jpg", parsed[1].thumbnailUrl)
    }

    @Test
    fun makerworldParseCollectionIdsHandlesCollectionsAndSkipsDesigns() {
        val collectionsJson =
            """
            {
              "collections": [
                {"id": 1001, "name": "To Print"},
                {"collectionId": 2002, "name": "Gifts"},
                {"id": 40146, "title": "Benchy", "designCreator": {"name": "Bambu"}, "downloadCount": 10}
              ]
            }
            """.trimIndent()
        assertEquals(listOf("1001", "2002"), MakerworldApi.parseCollectionIds(collectionsJson))

        val rawArray = """[{"id": 555, "name": "Favorites"}, 777]"""
        assertEquals(listOf("555", "777"), MakerworldApi.parseCollectionIds(rawArray))
    }

    @Test
    fun printablesParsePrintItemReadsObjectAndMediaPath() {
        val item =
            JSONObject(
                """
                {
                  "id": "51301",
                  "name": "Charger Cable Organizer",
                  "downloadCount": 60234,
                  "user": {"publicUsername": "DFV Tech"},
                  "image": {"filePath": "media/prints/51301/images/cable.jpeg"}
                }
                """.trimIndent(),
            )
        val parsed = PrintablesApi.parsePrintItem(item)!!
        assertEquals(ModelSource.PRINTABLES.id, parsed.source)
        assertEquals("51301", parsed.id)
        assertEquals("Charger Cable Organizer", parsed.name)
        assertEquals("DFV Tech", parsed.author)
        assertEquals("https://media.printables.com/media/prints/51301/images/cable.jpeg", parsed.thumbnailUrl)
        assertEquals(60234, parsed.downloads)
    }

    @Test
    fun printablesParsePrintItemReturnsNullWithoutId() {
        assertNull(PrintablesApi.parsePrintItem(JSONObject("""{"name": "No ID"}""")))
    }

    @Test
    fun nexprintParseModelArrayAndCollectionIds() {
        val models =
            JSONArray(
                """
                [
                  {
                    "id": "2058187005241810944",
                    "modelName": "Gridfinity Socket Holder",
                    "authorName": "hes",
                    "coverImgUrl": "https://np.nexprint.com/images/socket.png",
                    "statistics": {"staticsModelDownloadCount": 42}
                  },
                  {
                    "modelBaseInfo": {
                      "id": "987654",
                      "modelName": "Wrapped Model",
                      "author": {"nickname": "alice"},
                      "coverImgUrl": "https://np.nexprint.com/images/wrapped.png"
                    }
                  }
                ]
                """.trimIndent(),
            )
        val parsed = NexprintApi.parseModelArray(models)
        assertEquals(2, parsed.size)
        assertEquals("2058187005241810944", parsed[0].id)
        assertEquals("Gridfinity Socket Holder", parsed[0].name)
        assertEquals("hes", parsed[0].author)
        assertEquals(42, parsed[0].downloads)
        assertEquals("987654", parsed[1].id)
        assertEquals("alice", parsed[1].author)

        val colData =
            JSONObject(
                """
                {
                  "list": [
                    {"id": "101", "collectionName": "Tools"},
                    {"id": "202", "collectionName": "Toys"},
                    {"id": "101", "collectionName": "Tools"}
                  ]
                }
                """.trimIndent(),
            )
        assertEquals(listOf("101", "202"), NexprintApi.parseCollectionIds(colData))
    }
}
