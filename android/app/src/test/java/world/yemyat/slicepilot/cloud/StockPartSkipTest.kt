package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import world.yemyat.slicepilot.model.GcodePreviewParser
import java.io.File
import kotlin.math.abs
import kotlin.random.Random

class StockPartSkipTest {
    @get:Rule val dir = TemporaryFolder()

    private fun sliced(
        parts: Int = 2,
        layers: Int = 12,
        temp: Int = 220,
        first: Int = 225,
        sequence: String = "by layer",
        extra: String = "",
    ): File =
        dir.newFile().apply {
            writeText(
                buildString {
                    repeat(parts) { appendLine("EXCLUDE_OBJECT_DEFINE NAME=Part_id_${it}_copy_0 CENTER=${10 + 20 * it},35 POLYGON=[[${5 + 20 * it},30],[${15 + 20 * it},30],[${15 + 20 * it},40]]") }
                    appendLine("M109 S$first")
                    appendLine("M6211 A1 L200 T0 Q$first R$first S$first")
                    appendLine("T0")
                    appendLine("G28")
                    appendLine("M83")
                    for (l in 1..layers) {
                        appendLine(";LAYER_CHANGE")
                        appendLine("G1 E-.8 F1800")
                        appendLine(";LAYER:$l")
                        appendLine("SET_PRINT_STATS_INFO TOTAL_LAYER=$layers CURRENT_LAYER=$l")
                        if (l == 2) appendLine("M104 S$temp ; set nozzle temperature")
                        if (l == 2) appendLine("M106 S127.5")
                        appendLine("M106 P2 S178")
                        repeat(parts) {
                            appendLine("EXCLUDE_OBJECT_START NAME=Part_id_${it}_copy_0")
                            appendLine("G1 X${5 + 20 * it} Y30 F30000")
                            appendLine("G1 Z${"%.1f".format(java.util.Locale.ROOT, l * 0.2)}")
                            appendLine("G1 E.8 F1800")
                            appendLine("G1 X${15 + 20 * it} Y30 E.4 F6000")
                            appendLine("G1 X${15 + 20 * it} Y40 E.4")
                            appendLine("EXCLUDE_OBJECT_END NAME=Part_id_${it}_copy_0")
                        }
                    }
                    append(extra)
                    appendLine("M104 S0")
                    appendLine("; printer_model = Elegoo Centauri Carbon 2")
                    appendLine("; print_sequence = $sequence")
                    appendLine("; spiral_mode = 0")
                },
            )
        }

    /**
     * Runs a file by the rules of firmware 02.02.00.03, in made-up time: how it leaves out lines, what
     * its conditions compare, that a skipped part's moves are dropped, and a nozzle that heats and cools.
     */
    private class Printer(
        private val lines: List<String>,
        private val app: (Printer) -> Unit = {},
        private val heatPerSecond: Double = 4.0,
        private val coolPerSecond: Double = 1.2,
    ) {
        var now = 0.0
        var temp = 25.0
        var target = 0
        var layer = 0
        var ignoring = false
        var number = 0
        var part: String? = null
        val skipped = mutableListOf<String>()
        val pos = doubleArrayOf(0.0, 0.0, 0.0)
        var fan = "0"
        var hottest = 0.0
        var asked = 0
        var lowest = Double.MAX_VALUE
        var away = 0.0

        /** Part and layer of each printed line. */
        val printed = mutableListOf<Pair<String, Int>>()
        val problems = mutableListOf<String>()
        private var saved: DoubleArray? = null

        /** A command from the app is dropped too while the file leaves out lines. */
        fun setTemperature(t: Int) {
            if (!ignoring) target = t
        }

        private fun pass(seconds: Double) {
            var left = seconds
            while (left > 0) {
                val step = minOf(left, 0.25)
                left -= step
                now += step
                temp = if (temp < target) minOf(target.toDouble(), temp + heatPerSecond * step) else maxOf(target.toDouble(), temp - coolPerSecond * (if (fan == "255") 2 else 1) * step)
                if (layer >= 3) hottest = maxOf(hottest, temp)
                app(this)
            }
        }

        fun run() {
            for (raw in lines) {
                val line = raw.substringBefore(';').trim()
                if (line.isEmpty()) continue
                val word = line.substringBefore(' ')
                if (ignoring && word != "SET_CONDITION_END") continue

                fun value(key: String) = Regex("""(?:^| )$key=?([^ ]+)""").find(line)?.groupValues?.get(1)

                fun number(key: String) = value(key)?.toDouble()
                when (word) {
                    "SET_CONDITION_END" -> ignoring = false
                    "SET_CONDITION" ->
                        when (value("A")) {
                            "NOZZLE_TEMP" -> if (temp >= value("B")!!.toInt()) ignoring = true
                            "PRINT_CALIBRATE" -> if (number != value("B")!!.toInt()) ignoring = true
                            else -> problems += line
                        }
                    "BED_MESH_CALIBRATE_SET" -> number = value("EXECUTE_CALIBRATE_FROM_SLICER")!!.toInt()
                    "M104" -> target = number("S")!!.toInt()
                    "M109" -> {
                        target = number("S")!!.toInt()
                        while (abs(temp - target) > 1) pass(1.0)
                    }
                    "M106" -> if (value("P") == null) fan = value("S")!!
                    "G4" -> pass(number("P")!! / 1000)
                    "SET_PRINT_STATS_INFO" -> layer = value("CURRENT_LAYER")!!.toInt()
                    "EXCLUDE_OBJECT_START" -> part = value("NAME")!!.uppercase()
                    "EXCLUDE_OBJECT_END" -> part = null
                    "EXCLUDE_OBJECT" -> skipped += value("NAME")!!.uppercase()
                    "SAVE_GCODE_STATE" -> {
                        saved = pos.copyOf()
                        asked++
                    }
                    "RESTORE_GCODE_STATE" -> {
                        if (pos.indices.any { abs(pos[it] - saved!![it]) > 0.002 }) problems += "back at ${pos.toList()} instead of ${saved!!.toList()}"
                        saved!!.copyInto(pos)
                    }
                    "G1" -> {
                        if (part != null && part in skipped) continue
                        val from = pos.copyOf()
                        "XYZ".forEachIndexed { i, c -> number(c.toString())?.let { pos[i] = it } }
                        // On the way to the bin and back the nozzle has to be well above the print.
                        if (saved != null && (number == 98 || number == 11)) {
                            if ((from[0] != pos[0] || from[1] != pos[1]) && minOf(from[2], pos[2]) < layer * 0.2 + 4) problems += "low travel: $line at ${pos[2]}"
                        }
                        val e = number("E") ?: 0.0
                        if (e > 0 && temp < 200) problems += "cold: $line at $temp"
                        if (part != null && e > 0 && (from[0] != pos[0] || from[1] != pos[1])) printed += part!! to layer
                        if (part != null) pass(1.5) else pass(0.2)
                    }
                }
            }
        }
    }

    /** The app: looks at the printer every [every] seconds and its commands arrive [late] seconds after that. */
    private class App(
        private val plan: StockPartSkip.Plan,
        want: Int,
        private val from: Double,
        private val every: Double = 1.5,
        private val late: () -> Double = { 0.5 },
        private val lost: () -> Boolean = { false },
    ) {
        private val talk = StockPartSkip.Talk(plan, want)
        private var next = from
        private var heatedAt = -100.0
        private val onTheWay = mutableListOf<Double>()
        var result: StockPartSkip.Talk.Step? = null

        private fun heat(p: Printer) {
            heatedAt = p.now
            if (!lost()) onTheWay += p.now + late()
        }

        fun look(p: Printer) {
            onTheWay.filter { it <= p.now }.forEach {
                onTheWay.remove(it)
                p.setTemperature(plan.hot)
            }
            if (p.now < next || p.layer < 1 || result != null) return
            if (heatedAt < 0) return heat(p)
            next = p.now + every
            when (val step = talk.on(p.target)) {
                StockPartSkip.Talk.Step.HEAT -> heat(p)
                StockPartSkip.Talk.Step.SKIPPED, StockPartSkip.Talk.Step.MISSED -> result = step
                StockPartSkip.Talk.Step.NOTHING -> if (!talk.talking && p.target != plan.hot && p.now - heatedAt > 8) heat(p)
            }
        }
    }

    private fun name(i: Int) = "PART_ID_${i}_COPY_0"

    @Test fun `prints the file as before when nobody asks`() {
        val file = sliced(parts = 3)
        val before = Printer(file.readLines()).apply { run() }
        assertNotNull(StockPartSkip.addTo(file))
        val after = Printer(file.readLines()).apply { run() }
        assertEquals(before.printed, after.printed)
        assertEquals(before.now, after.now, 0.001)
        assertEquals(0, after.asked)
        assertEquals(emptyList<String>(), after.problems)
        assertEquals(before.pos.toList(), after.pos.toList())
    }

    @Test fun `only adds its own block to the file`() {
        val file = sliced(parts = 2)
        val before = file.readLines()
        StockPartSkip.addTo(file)
        var inside = false
        val kept =
            file.readLines().drop(1).filter {
                if (it == StockPartSkip.BEGIN) inside = true
                val keep = !inside
                if (it == StockPartSkip.END) inside = false
                keep
            }
        assertEquals(before, kept)
    }

    @Test fun `skips exactly the wanted part, for every number of parts`() {
        for (parts in 2..StockPartSkip.MAX_PARTS) {
            val file = sliced(parts, layers = 20)
            val plan = StockPartSkip.addTo(file)!!
            for (want in 0 until parts) {
                val app = App(plan, want, from = 150.0)
                val p = Printer(file.readLines(), app::look).apply { run() }
                val case = "$parts parts, part $want"
                assertEquals(case, listOf(name(want)), p.skipped)
                assertEquals(case, StockPartSkip.Talk.Step.SKIPPED, app.result)
                assertEquals(case, 1, p.asked)
                assertEquals(case, emptyList<String>(), p.problems)
                assertEquals(case, 220, plan.temp)
                assertEquals(case, "127.5", p.fan)
                assertTrue(case, p.hottest <= 235.0)
                // The other parts are complete, the skipped one ends at one layer and doesn't come back.
                for (i in 0 until parts) {
                    val layers = p.printed.filter { it.first == name(i) }.map { it.second }.distinct()
                    if (i != want) assertEquals(case, (1..20).toList(), layers) else assertTrue(case, layers == (1..layers.last()).toList() && layers.last() < 20)
                }
            }
        }
    }

    @Test fun `skips the wanted part with a nozzle that heats and cools slowly`() {
        val file = sliced(parts = 4, layers = 20)
        val plan = StockPartSkip.addTo(file)!!
        for (want in 0 until 4) {
            val app = App(plan, want, from = 150.0)
            val p = Printer(file.readLines(), app::look, heatPerSecond = 1.5, coolPerSecond = 0.25).apply { run() }
            assertEquals(listOf(name(want)), p.skipped)
            assertEquals(StockPartSkip.Talk.Step.SKIPPED, app.result)
            assertEquals(emptyList<String>(), p.problems)
        }
    }

    @Test fun `never skips another part, however late or lost the commands are`() {
        val random = Random(7)
        val files = (2..StockPartSkip.MAX_PARTS).associateWith { n -> sliced(n, layers = 24).let { StockPartSkip.addTo(it)!! to it.readLines() } }
        var skipped = 0
        repeat(3000) {
            val parts = random.nextInt(2, StockPartSkip.MAX_PARTS + 1)
            val (plan, lines) = files.getValue(parts)
            val want = random.nextInt(parts)
            val slow = random.nextDouble(0.1, 40.0)
            val lost = random.nextDouble(0.0, 0.5)
            val app = App(plan, want, random.nextDouble(20.0, 400.0), random.nextDouble(0.5, 12.0), { random.nextDouble(0.0, slow) }, { random.nextDouble() < lost })
            val p = Printer(lines, app::look, random.nextDouble(1.0, 8.0), random.nextDouble(0.3, 3.0)).apply { run() }
            assertTrue("wanted $want, skipped ${p.skipped}", p.skipped.isEmpty() || p.skipped == listOf(name(want)))
            if (app.result == StockPartSkip.Talk.Step.SKIPPED) assertEquals(listOf(name(want)), p.skipped)
            assertEquals(emptyList<String>(), p.problems)
            if (p.skipped.isNotEmpty()) skipped++
        }
        println("skipped in $skipped of 3000 disturbed prints")
        assertTrue(skipped > 300)
    }

    @Test fun `someone who only makes the nozzle hotter gets every part`() {
        val file = sliced(parts = 3)
        StockPartSkip.addTo(file)
        var done = false
        val p =
            Printer(file.readLines(), { if (it.layer == 4 && !done) { done = true; it.setTemperature(245) } }).apply { run() }
        assertEquals(1, p.asked)
        assertEquals(emptyList<String>(), p.skipped)
        assertEquals(3 * 12 * 2, p.printed.size)
        assertEquals(emptyList<String>(), p.problems)
    }

    @Test fun `each part and step has its own temperature`() {
        val plan = StockPartSkip.Plan(List(StockPartSkip.MAX_PARTS) { PrintObject(name(it)) }, 220, 10)
        val all = plan.parts.indices.flatMap { listOf(plan.slot(it), plan.sure(it)) } + listOf(plan.temp, plan.cooling, plan.understood, plan.done, plan.hot)
        assertEquals(all.size, all.toSet().size)
        assertTrue(plan.parts.indices.all { plan.slot(it) <= plan.threshold - 5 })
    }

    @Test fun `leaves files alone that it can't ask in`() {
        val files =
            listOf(
                sliced(parts = 1),
                sliced(parts = StockPartSkip.MAX_PARTS + 1),
                sliced(sequence = "by object"),
                sliced(temp = 310),
                sliced(extra = "M104 S240\nSET_PRINT_STATS_INFO TOTAL_LAYER=13 CURRENT_LAYER=13\n"),
                sliced(extra = "M6211 A1 L200 T1 Q220 R220 S220\nT1\nSET_PRINT_STATS_INFO TOTAL_LAYER=13 CURRENT_LAYER=13\n"),
                sliced(layers = 2),
            )
        for (file in files) {
            val before = file.readText()
            assertNull(StockPartSkip.addTo(file))
            assertEquals(before, file.readText())
            assertNull(StockPartSkip.read(file))
        }
        assertEquals(0, dir.root.listFiles()!!.count { it.name.endsWith(".skip.tmp") })
    }

    @Test fun `finds the plan again in the file and in its saved form`() {
        val file = sliced(parts = 3)
        val plan = StockPartSkip.addTo(file)!!
        assertEquals(plan, StockPartSkip.read(file))
        assertEquals(plan, StockPartSkip.Plan.fromJson(JSONObject(plan.toJson().toString())))
        assertEquals(10f to 35f, plan.parts[0].center)
        assertEquals(3, plan.parts[0].polygon.size)
        assertNull("not twice", StockPartSkip.addTo(file))
    }

    @Test fun `keeps part names in other alphabets`() {
        val file = sliced(parts = 2)
        file.writeText(file.readText().replace("Part_id_0", "Größe_你好_id_0").replace("Part_id_1", "Крышка_вес_id_1"))
        val names = listOf("GRößE_你好_ID_0_COPY_0", "Крышка_вес_ID_1_COPY_0")
        assertEquals(names, StockPartSkip.addTo(file)!!.parts.map { it.name })
        assertEquals(names, StockPartSkip.read(file)!!.parts.map { it.name })
        assertEquals(names.toSet(), file.readLines().filter { it.startsWith("EXCLUDE_OBJECT NAME=") }.map { it.removePrefix("EXCLUDE_OBJECT NAME=") }.toSet())
    }

    @Test fun `the preview shows the same print`() {
        val file = sliced(parts = 3)
        val before = GcodePreviewParser.parse(file)
        StockPartSkip.addTo(file)
        val after = GcodePreviewParser.parse(file)
        assertEquals(before.sourceLayerCount, after.sourceLayerCount)
        assertEquals(listOf(before.minX, before.minY, before.maxX, before.maxY, before.maxZ), listOf(after.minX, after.minY, after.maxX, after.maxY, after.maxZ))
        assertFalse(before.layers.isEmpty())
    }

    /** What the app sends while the printer reports the nozzle targets [seen], one per look; null = no answer. */
    private fun sentWhile(vararg seen: Int?): Pair<LanPrintMonitor.SkipResult, List<Int>> =
        runBlocking {
            val plan = StockPartSkip.Plan(listOf("A", "B").map { PrintObject(it, null, emptyList()) }, 220, 12)
            var now: PrintStatus? = PrintStatus(state = PrintJobState.PRINTING, filename = "a.gcode", currentLayer = 4, totalLayer = 12, nozzleTarget = 220f)
            val answers = seen.iterator()
            val sent = mutableListOf<Int>()
            val skipper =
                PartSkipper(
                    status = { now },
                    refresh = {
                        now =
                            if (answers.hasNext()) {
                                answers.next()?.let { PrintStatus(state = PrintJobState.PRINTING, filename = "a.gcode", currentLayer = 4, nozzleTarget = it.toFloat()) }
                            } else {
                                PrintStatus(state = PrintJobState.COMPLETED, filename = "a.gcode")
                            }
                    },
                    setNozzle = { sent += it },
                    checkEveryMs = 1,
                )
            skipper.skip(plan, "B") to sent
        }

    @Test
    fun `answers each question once, also when some looks get no answer`() {
        val done = LanPrintMonitor.SkipResult.SKIPPED to listOf(235, 235, 235)
        // hot, cooling, "A?", "B?", cooling, "B, sure?", skipped
        assertEquals(done, sentWhile(220, 235, 212, 214, 215, 235, 195, 200, 235, 190))
        assertEquals(done, sentWhile(null, 220, null, 235, 212, null, 215, null, 235, 195, 200, 200, null, 190))
        // The answer got lost: not again until the next question.
        assertEquals(LanPrintMonitor.SkipResult.NOT_CONFIRMED to listOf(235, 235), sentWhile(220, 235, 215, 215, 215, 190))
    }

    /** Whether the app still waits to skip a part after the printer has reported each of [then]. */
    private fun stillWaiting(vararg then: Triple<String, String, Int>): Boolean =
        runBlocking {
            val monitor = LanPrintMonitor().apply { skipCheckEveryMs = 20 }

            fun report(
                state: String,
                file: String,
                layer: Int,
            ) = monitor.handlePayload("""{"method":6000,"result":{"print_status":{"state":"$state","filename":"$file","current_layer":$layer,"total_layer":12},"extruder":{"temperature":220,"target":220}}}""")
            try {
                monitor.start("127.0.0.1", "SN1", "")
                report("printing", "a.gcode", 4)
                val plan = StockPartSkip.Plan(listOf("A", "B").map { PrintObject(it, null, emptyList()) }, 220, 12)
                val skip = async(Dispatchers.Default) { monitor.skipThroughFile(plan, "B") }
                delay(150)
                for ((state, file, layer) in then) {
                    report(state, file, layer)
                    delay(100)
                }
                skip.isActive.also { skip.cancel() }
            } finally {
                monitor.shutdown()
            }
        }

    @Test
    fun `gives up when the print is over, so the next one keeps all its parts`() {
        assertTrue(stillWaiting(Triple("printing", "a.gcode", 5)))
        assertTrue(stillWaiting(Triple("paused", "a.gcode", 5), Triple("printing", "a.gcode", 5)))
        assertFalse(stillWaiting(Triple("cancelled", "a.gcode", 5), Triple("printing", "a.gcode", 1)))
        assertFalse(stillWaiting(Triple("complete", "a.gcode", 12)))
        assertFalse(stillWaiting(Triple("printing", "b.gcode", 4)))
        assertFalse(stillWaiting(Triple("printing", "a.gcode", 0), Triple("printing", "a.gcode", 1)))
    }
}
