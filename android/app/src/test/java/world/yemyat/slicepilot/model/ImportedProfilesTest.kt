package world.yemyat.slicepilot.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.model.ImportedProfiles.Item
import world.yemyat.slicepilot.model.ImportedProfiles.Kind
import world.yemyat.slicepilot.model.ImportedProfiles.Reason

class ImportedProfilesTest {
    @Test
    fun printersComeFirstAndBringTheirBed() {
        val imported =
            ImportedProfiles.parse(
                """{"printer":["My i7"],"process":["fast"],"filament":["PLA b","PLA A"],"machines":[
                  {"name":"My i7","instantiation":"true","printable_area":["0x0","255x0","255x250","0x250"],
                   "printable_height":"240","nozzle_diameter":["0.6"]}]}""",
            )
        assertEquals(
            listOf(
                Item(Kind.PRINTER, "My i7"),
                Item(Kind.FILAMENT, "PLA A"),
                Item(Kind.FILAMENT, "PLA b"),
                Item(Kind.PROCESS, "fast"),
            ),
            imported.items,
        )
        val machine = imported.machines.getValue("my i7")
        assertEquals(Triple(255f, 250f, 240f), machine.volume)
        assertEquals("0.6", machine.nozzle)
    }

    @Test
    fun makersFilamentComesFirstElsePla() {
        val names = listOf("Generic ABS @System", "Generic PLA @System", "Hyper PLA @SPARKX i7-all")
        assertEquals("Hyper PLA @SPARKX i7-all", BundledProfileCatalog.withDefaultFirst("Hyper PLA @SPARKX i7-all", names).first())
        assertEquals(listOf(names[1], names[0], names[2]), BundledProfileCatalog.withDefaultFirst("Gone", names))
        assertEquals(names.take(1), BundledProfileCatalog.withDefaultFirst(null, names.take(1)))
        val own = names + "My PLA"
        assertEquals(listOf(own[1], own[3], own[0], own[2]), BundledProfileCatalog.withDefaultFirst(null, own, setOf("My PLA")))
        assertEquals(listOf("My PLA", names[0]), BundledProfileCatalog.withDefaultFirst(null, listOf(names[0], "My PLA"), setOf("My PLA")))
    }

    @Test
    fun resultNamesWhatWasLeftOutAndWhy() {
        val result =
            ImportedProfiles.parseResult(
                """{"imported":[{"type":"printer","name":"A"},{"type":"spaceship","name":"B"}],"skipped":[
                  {"name":"C","reason":"missing_parent","detail":"P"},{"name":"D","reason":"builtin","detail":""},
                  {"name":"E","reason":"something new","detail":""}]}""",
            )
        assertEquals(listOf(Item(Kind.PRINTER, "A")), result.imported)
        assertEquals(listOf(Reason.MISSING_PARENT, Reason.BUILT_IN, Reason.UNREADABLE), result.skipped.map { it.reason })
        assertEquals("P", result.skipped.first().parent)
    }

    @Test
    fun anAnswerThatIsNoJsonIsEmpty() {
        assertTrue(ImportedProfiles.parse("").items.isEmpty())
        assertTrue(ImportedProfiles.parseResult("{}").imported.isEmpty())
    }
}
