package world.yemyat.slicepilot.cloud

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import kotlin.math.ceil
import kotlin.math.sqrt

/**
 * Skips a part on a Centauri Carbon 2 with stock firmware. The printer takes no skip command from
 * outside, but its G-code has one, and G-code can test the nozzle temperature. So the file gets a
 * question at its layer changes that only runs while the nozzle is hotter than the print ever needs:
 *
 *  1. The app raises the nozzle target to [Plan.hot].
 *  2. At the next question the printer parks at the waste bin, cools down, and names the parts one
 *     after the other through its nozzle target ([Plan.slot]).
 *  3. The app raises the target again when it sees its part. The printer cools down, names the part
 *     it understood ([Plan.sure]), and skips it only when the app raises the target once more.
 *  4. It shows [Plan.done], heats up, purges, and goes back to where it was.
 *
 * Without an answer nothing is skipped, and a late answer can only pick a part that the app then
 * doesn't confirm.
 *
 * Several filaments work as long as they print at the same temperature. A filament that only the
 * skipped part used isn't loaded again, see [Colours].
 *
 * Read from firmware 02.02.00.03: SET_CONDITION A=NOZZLE_TEMP B=n runs what follows only while the
 * nozzle is colder than n, SET_CONDITION_END ends every open condition, and the number behind
 * EXECUTE_CALIBRATE_FROM_SLICER is only used when a print starts, so the file can keep its place in it.
 * A=WIPE_TOWER leaves out the prime tower and the filament change in it when there is no Canvas.
 * M6211 does nothing when its filament is loaded already. A skipped part drops every move up to its
 * EXCLUDE_OBJECT_END, also those of a filament change, so a part ends before the change here.
 */
object StockPartSkip {
    const val MAX_PARTS = 10
    const val BEGIN = ";PART_SKIP_BEGIN"
    const val END = ";PART_SKIP_END"
    private const val HEADER = ";PART_SKIP v1 "
    private const val FIRST_LAYER = 3

    /** Before this layer the file still heats up and sets its temperatures, so the app waits. */
    const val HEAT_FROM_LAYER = FIRST_LAYER - 1
    private const val MAX_HOT = 320
    private const val PARK_Y = 264

    data class Plan(
        val parts: List<PrintObject>,
        /** Nozzle temperature of the print. */
        val temp: Int,
        val layers: Int,
    ) {
        /** The app's "yes": what it sets the nozzle target to. */
        val hot get() = temp + 15

        /** The nozzle temperature that counts as "yes". */
        val threshold get() = temp + 10
        val cooling get() = temp - 8

        /** The target while the printer asks for part [i]; never [temp] itself. */
        fun slot(i: Int) = if (i < 6) temp - 6 + i else temp - 5 + i

        val understood get() = temp - 25

        /** The target while the printer asks "part [i], sure?". */
        fun sure(i: Int) = temp - 21 + i

        val done get() = temp - 30

        fun toJson(): JSONObject =
            JSONObject().put("temp", temp).put("layers", layers).put(
                "parts",
                JSONArray(
                    parts.map { p ->
                        JSONObject()
                            .put("name", p.name)
                            .put("center", p.center?.let { JSONArray(listOf(it.first, it.second)) })
                            .put("polygon", JSONArray(p.polygon.map { JSONArray(listOf(it.first, it.second)) }))
                    },
                ),
            )

        companion object {
            fun fromJson(json: JSONObject): Plan {
                fun point(a: JSONArray) = a.getDouble(0).toFloat() to a.getDouble(1).toFloat()
                val parts = json.getJSONArray("parts")
                return Plan(
                    parts =
                        (0 until parts.length()).map { i ->
                            val p = parts.getJSONObject(i)
                            val outline = p.getJSONArray("polygon")
                            PrintObject(p.getString("name"), p.optJSONArray("center")?.let(::point), (0 until outline.length()).map { point(outline.getJSONArray(it)) })
                        },
                    temp = json.getInt("temp"),
                    layers = json.getInt("layers"),
                )
            }
        }
    }

    /**
     * Adds the questions to a sliced [file]. Returns null and leaves the file alone when it can't be
     * asked: one part or too many, changing temperatures, or parts printed one after the other (the
     * nozzle would drive through the finished ones on its way to the bin).
     */
    fun addTo(file: File): Plan? {
        val (plan, colours) = inspect(file) ?: return null
        val tmp = File(file.parentFile, file.name + ".skip.tmp")
        return try {
            val every = 1 + (plan.parts.size - 1) / 4
            var questions = 0
            tmp.outputStream().writer(Charsets.ISO_8859_1).buffered(1 shl 16).use { out ->
                out.write("$HEADER${plan.temp} ${plan.layers}\n")
                val at = Walk()
                var layers = 0
                var change: String? = null
                val held = mutableListOf<String>()
                eachLine(file) { line ->
                    if (!at.follow(line, out)) return@eachLine
                    if (layers >= FIRST_LAYER && colours.gone.size > 1) {
                        if (line.startsWith(CHANGE)) {
                            change = line
                            return@eachLine
                        }
                        change?.let {
                            if (toolOf(line) == null) {
                                held += line
                                return@eachLine
                            }
                            colours.writeChange(out, it, line, at.inTower)
                            change = null
                            held.forEach { late -> out.append(late).append('\n') }
                            held.clear()
                            return@eachLine
                        }
                        if (line.startsWith("M104 S0") && layers == plan.layers) remember(out, IDLE)
                    }
                    out.write(line)
                    out.write("\n")
                    val layer = layerOf(line) ?: return@eachLine
                    if (layer == FIRST_LAYER && colours.gone.size > 1) remember(out, IDLE)
                    layers = maxOf(layers, layer)
                    if (layer >= FIRST_LAYER && layer % every == 0 && at.canAsk) {
                        writeQuestion(out, plan, at, colours, 0)
                        // The next part has to wait longer, or the file would grow with every filament.
                        if (colours.askAgain.isNotEmpty()) writeQuestion(out, plan, at, colours, colours.askAgain[questions % colours.askAgain.size])
                        questions++
                    }
                }
            }
            if (questions == 0 || !tmp.renameTo(file)) null else plan
        } catch (_: Exception) {
            null
        } finally {
            tmp.delete()
        }
    }

    /**
     * Ends each part ahead of the filament changes in a sliced [file], for a Centauri Carbon 2 that skips
     * parts by itself (community firmware): the slicer leaves most changes inside a part, and a skipped
     * part would take them along. Returns whether the file had such a change.
     */
    fun endPartsBeforeChanges(file: File): Boolean {
        val tmp = File(file.parentFile, file.name + ".ends.tmp")
        return try {
            val config = tail(file)
            if (!config.contains("\n; printer_model = Elegoo Centauri Carbon 2") || !config.contains("\n; exclude_object = 1")) return false
            var found = false
            val look = Walk()
            eachLine(file) { line ->
                if (look.endsPartAt(line)) found = true
                look.read(line)
            }
            if (!found) return false
            tmp.outputStream().writer(Charsets.ISO_8859_1).buffered(1 shl 16).use { out ->
                val at = Walk()
                eachLine(file) { line -> if (at.follow(line, out)) out.append(line).append('\n') }
            }
            tmp.renameTo(file)
        } catch (_: Exception) {
            false
        } finally {
            tmp.delete()
        }
    }

    /** The plan of a file that [addTo] has prepared. */
    fun read(file: File): Plan? =
        try {
            file.bufferedReader(Charsets.ISO_8859_1).useLines { lines ->
                var head: List<String>? = null
                val parts = mutableListOf<PrintObject>()
                for (line in lines) {
                    if (head == null) head = line.takeIf { it.startsWith(HEADER) }?.removePrefix(HEADER)?.split(' ') ?: return@useLines null
                    if (line.startsWith("EXCLUDE_OBJECT_DEFINE ")) partOf(line)?.let(parts::add)
                    if (line.startsWith("EXCLUDE_OBJECT_START ") || line.startsWith(BEGIN)) break
                }
                head?.let { Plan(parts, it[0].toInt(), it[1].toInt()) }?.takeIf { it.parts.size in 2..MAX_PARTS }
            }
        } catch (_: Exception) {
            null
        }

    private fun inspect(file: File): Pair<Plan, Colours>? {
        val config = tail(file)
        if (!config.contains("\n; printer_model = Elegoo Centauri Carbon 2")) return null
        if (!config.contains("\n; print_sequence = by layer")) return null
        if (config.contains("\n; spiral_mode = 1")) return null
        val parts = mutableListOf<PrintObject>()
        val users = mutableMapOf<Int, MutableSet<String?>>()
        val changes = mutableListOf<Change>()
        val at = Walk()
        var temp: Int? = null
        var layers = 0
        var loaded = 0
        var change: String? = null
        var fits = true
        eachLine(file) { line ->
            if (!fits) return@eachLine
            at.read(line)
            if (line.startsWith(HEADER)) fits = false
            if (line.startsWith("EXCLUDE_OBJECT_DEFINE ")) partOf(line)?.let(parts::add)
            val layer = layerOf(line)
            if (layer != null) {
                layers = maxOf(layers, layer)
                if (layer == FIRST_LAYER) {
                    temp = at.temp
                    loaded = at.tool
                }
            }
            if (layers < FIRST_LAYER) return@eachLine
            if (at.temp != temp && at.temp != 0) fits = false
            // The Canvas changes the filament in M6211, and the T after it only names the new one. The
            // slicer can put a fan command between them.
            val last = change
            val tool = toolOf(line)
            when {
                line.startsWith(CHANGE) -> if (last == null) change = line else fits = false
                tool != null -> {
                    if (last == null || Regex(" T(\\d+) ").find(last)?.groupValues?.get(1)?.toInt() != tool) fits = false else changes += Change(changes.lastOrNull()?.to ?: loaded, tool, flushOf(last))
                    change = null
                }
                last != null && !line.startsWith("M106 ") && !line.startsWith("M107") && !line.startsWith("M73 ") && !line.startsWith(";") && line.isNotEmpty() -> fits = false
            }
            if (at.prints(line)) users.getOrPut(at.tool) { mutableSetOf() } += at.part
        }
        val t = temp ?: return null
        val names = parts.map { it.name }
        if (!fits || change != null || parts.size !in 2..MAX_PARTS || names.toSet().size != names.size) return null
        if (t < 170 || t + 15 > MAX_HOT) return null
        return Plan(parts, t, layers) to Colours(names, users, changes, loaded, flushTable(config))
    }

    /** A filament change in the file, and how much it flushes. */
    private class Change(
        val from: Int,
        val to: Int,
        val flush: Double,
    )

    /**
     * Which filament changes the print still needs after a part was skipped. The printer can only
     * remember one number, so its hundreds say which parts with a filament of their own are gone.
     */
    private class Colours(
        names: List<String>,
        users: Map<Int, Set<String?>>,
        private val changes: List<Change>,
        loaded: Int,
        private val table: List<List<Double>>,
    ) {
        /** The parts that are the only ones to use a filament, by place in the plan. */
        private val owners: Map<Int, Set<Int>> =
            if (changes.isEmpty()) {
                emptyMap()
            } else {
                users.entries
                    .mapNotNull { (tool, by) -> by.singleOrNull()?.let { names.indexOf(shown(it)) to tool } }
                    .filter { it.first >= 0 }
                    .groupBy({ it.first }, { it.second })
                    .mapValues { it.value.toSet() }
                    .toSortedMap()
                    .entries
                    .take(MAX_OWNERS)
                    .associate { it.key to it.value }
            }

        /** What can be gone: nothing first, then every mix of [owners] that leaves a part to print. */
        val gone: List<Set<Int>> =
            (0 until (1 shl owners.size))
                .map { bits -> owners.keys.filterIndexed { i, _ -> bits shr i and 1 == 1 }.toSet() }
                .filter { it.size < names.size }

        /** The entries of [gone], apart from the first, that leave something to skip: the last part never is. */
        val askAgain: List<Int> = gone.indices.drop(1).filter { names.size - gone[it].size > 1 }

        /** The entry of [gone] once [part] is gone as well. */
        fun without(
            state: Int,
            part: Int,
        ): Int = if (part in owners) gone.indexOf(gone[state] + part) else state

        /** For each entry of [gone] the filaments that can be in the nozzle now, more than one right after a skip. */
        private val inNozzle = MutableList(gone.size) { if (it == 0) setOf(loaded) else emptySet() }
        private var next = 0

        /** The question for [state] comes here, and can take any of the parts away. */
        fun asked(state: Int) = owners.keys.forEach { part -> without(state, part).let { if (it > state) inNozzle[it] += inNozzle[state] } }

        /** Writes the change [m6211] with its [tool] line, for each state the filament it needs and enough flushing. */
        fun writeChange(
            out: Appendable,
            m6211: String,
            tool: String,
            inTower: Boolean,
        ) {
            val change = changes[next++]
            gone.forEachIndexed { state, parts ->
                if (parts.any { change.to in owners.getValue(it) }) return@forEachIndexed
                val flush = inNozzle[state].filter { it != change.to }.maxOfOrNull { if (it == change.from) change.flush else flush(it, change.to) } ?: change.flush
                if (inNozzle[state].isNotEmpty()) inNozzle[state] = setOf(change.to)
                out.append("SET_CONDITION A=PRINT_CALIBRATE B=${state * STATES}\n")
                out.append(if (flush == change.flush) m6211 else m6211.replace(FLUSH, " L$flush")).append('\n')
                out.append(tool).append("\nSET_CONDITION_END\n")
                if (inTower) out.append(TOWER).append('\n')
            }
        }

        private fun flush(
            from: Int,
            to: Int,
        ) = table.getOrNull(from)?.getOrNull(to) ?: changes.maxOf { it.flush }
    }

    private const val CHANGE = "M6211 "
    private const val MAX_OWNERS = 4
    private val FLUSH = Regex(""" L([\d.]+)""")

    /** What the slicer flushes from one filament to another, in mm like the L of M6211: rows are the old one. */
    private fun flushTable(config: String): List<List<Double>> {
        fun setting(name: String) = config.substringAfter("\n; $name = ", "").substringBefore('\n').split(',').mapNotNull { it.trim().toDoubleOrNull() }
        val volumes = setting("flush_volumes_matrix")
        val size = sqrt(volumes.size.toDouble()).toInt()
        if (size < 2 || size * size != volumes.size) return emptyList()
        val perMm = Math.PI * 1.75 * 1.75 / 4
        val times = setting("flush_multiplier").firstOrNull() ?: 1.0
        return volumes.map { ceil(it * times / perMm * 100) / 100 }.chunked(size)
    }

    private fun flushOf(m6211: String) = FLUSH.find(m6211)?.groupValues?.get(1)?.toDoubleOrNull() ?: 0.0

    private fun toolOf(line: String): Int? = if (line.startsWith("T")) line.substring(1).substringBefore(';').trim().toIntOrNull() else null

    private inline fun eachLine(
        file: File,
        action: (String) -> Unit,
    ) = file.bufferedReader(Charsets.ISO_8859_1).useLines { lines -> for (line in lines) action(line) }

    private fun tail(file: File): String =
        RandomAccessFile(file, "r").use { f ->
            val bytes = ByteArray(minOf(f.length(), 256L * 1024).toInt())
            f.seek(f.length() - bytes.size)
            f.readFully(bytes)
            String(bytes, Charsets.ISO_8859_1)
        }

    private const val LAYER_TAG = " CURRENT_LAYER="

    private fun layerOf(line: String): Int? =
        if (line.startsWith("SET_PRINT_STATS_INFO ") && LAYER_TAG in line) line.substringAfter(LAYER_TAG).trim().toIntOrNull() else null

    private val DEFINE = Regex("""NAME=(\S+)(?: CENTER=([\d.\-]+),([\d.\-]+))?(?: POLYGON=(\S+))?""")
    private val POINT = Regex("""\[([\d.\-]+),([\d.\-]+)]""")

    /** The printer turns a-z in the names into capitals and leaves other letters alone, so the app does too. */
    private fun shown(name: String) = String(name.map { if (it in 'a'..'z') it - 32 else it }.toCharArray()).recode(Charsets.ISO_8859_1, Charsets.UTF_8)

    private fun partOf(line: String): PrintObject? {
        val m = DEFINE.find(line) ?: return null
        val (name, x, y, outline) = m.destructured
        return PrintObject(
            shown(name),
            if (x.isEmpty()) null else x.toFloat() to y.toFloat(),
            POINT.findAll(outline).map { it.groupValues[1].toFloat() to it.groupValues[2].toFloat() }.toList(),
        )
    }

    /** The file is read and written as single bytes, but its names are UTF-8. */
    private fun String.recode(
        from: java.nio.charset.Charset,
        to: java.nio.charset.Charset,
    ) = String(toByteArray(from), to)

    /** Where the print is and how it is set, as far as a question has to put it back. */
    private class Walk {
        var x = Double.NaN
        var y = Double.NaN
        var z = Double.NaN
        var temp = 0
        var fan = "0"
        var tool = 0

        /** The part that is being printed, as the file spells it. */
        var part: String? = null
        var inTower = false
            private set
        val canAsk get() = part == null && !x.isNaN() && !y.isNaN() && !z.isNaN()

        /** Whether [line] begins the prime tower or a filament change, which a skipped part must not take along. */
        fun endsPartAt(line: String) = part != null && (line.startsWith(TOWER) || line.startsWith(";==========CC2_CHANGE_FILAMENT") || line.startsWith(CHANGE))

        /** Reads [line], and ends the part in [out] when it must end here. False for the part's own end, which then comes too late. */
        fun follow(
            line: String,
            out: Appendable,
        ): Boolean {
            if (endsPartAt(line)) out.append("EXCLUDE_OBJECT_END NAME=$part\n")
            val late = part == null && line.startsWith("EXCLUDE_OBJECT_END ")
            read(line)
            return !late
        }

        /** Whether [line] lays down filament that belongs to the print itself. */
        fun prints(line: String) = !inTower && line.startsWith("G1 ") && (axis(line, 'E') ?: 0.0) > 0 && (axis(line, 'X') != null || axis(line, 'Y') != null)

        fun read(line: String) {
            if (line.isEmpty()) return
            if (endsPartAt(line)) part = null
            when (line[0]) {
                'G' ->
                    if (line.length > 3 && line[1] in '0'..'3' && line[2] == ' ') {
                        axis(line, 'X')?.let { x = it }
                        axis(line, 'Y')?.let { y = it }
                        axis(line, 'Z')?.let { z = it }
                    }
                'M' ->
                    when {
                        line.startsWith("M104 S") || line.startsWith("M109 S") -> axis(line, 'S')?.let { temp = it.toInt() }
                        line.startsWith("M106 S") && " P" !in line.substringBefore(';') -> fan = line.substring(6).trim().takeWhile { it.isDigit() || it == '.' }
                        line.startsWith("M107") -> fan = "0"
                        line.startsWith(CHANGE) -> axis(line, 'S')?.let { temp = it.toInt() }
                    }
                'T' -> toolOf(line)?.let { tool = it }
                'S' ->
                    when {
                        line.startsWith(TOWER) -> inTower = true
                        line.startsWith("SET_CONDITION_END") -> inTower = false
                    }
                'E' ->
                    when {
                        line.startsWith("EXCLUDE_OBJECT_START ") -> part = line.substringAfter("NAME=").trim()
                        line.startsWith("EXCLUDE_OBJECT_END ") -> part = null
                    }
            }
        }

        private fun axis(
            line: String,
            letter: Char,
        ): Double? {
            var i = 2
            while (i < line.length) {
                val c = line[i]
                if (c == ';') return null
                if (c == letter && line[i - 1] == ' ') {
                    var end = i + 1
                    while (end < line.length && line[end] != ' ' && line[end] != ';') end++
                    return line.substring(i + 1, end).toDoubleOrNull()
                }
                i++
            }
            return null
        }
    }

    private const val TOWER = "SET_CONDITION A=WIPE_TOWER"

    // What the file keeps in the printer's number: one of these, plus STATES for each step in Colours.gone.
    private const val STATES = 100
    private const val IDLE = 0
    private const val HEARD = 11
    private const val ASKING = 12
    private const val PICKED = 50
    private const val CONFIRMING = 60
    private const val CONFIRMED = 70
    private const val FINISH = 98

    private fun remember(
        out: Appendable,
        number: Int,
    ) {
        out.append("BED_MESH_CALIBRATE_SET EXECUTE_CALIBRATE_FROM_SLICER=$number\n")
    }

    /** The question for a print that has lost the parts of [gone] in [colours]. */
    private fun writeQuestion(
        out: Appendable,
        plan: Plan,
        at: Walk,
        colours: Colours,
        gone: Int,
    ) {
        val base = gone * STATES
        colours.asked(gone)

        fun line(text: String) {
            out.append(text).append('\n')
        }

        fun remember(state: Int) = remember(out, base + state)

        fun ifColder(than: Int) = line("SET_CONDITION A=NOZZLE_TEMP B=$than")

        // Conditions don't nest: one end closes them all.
        fun inState(
            state: Int,
            body: () -> Unit,
        ) {
            line("SET_CONDITION A=PRINT_CALIBRATE B=${base + state}")
            body()
            line("SET_CONDITION_END")
        }

        // In short steps, because the printer may take the app's command only between two lines.
        fun waitSeconds(seconds: Int) =
            repeat(seconds / 2) {
                line("G4 P2000")
                line("M400")
            }

        fun num(v: Double) = String.format(java.util.Locale.ROOT, "%.3f", v)
        val cooled = plan.threshold - 3
        val above = minOf(at.z + 5, 257.0)

        line(BEGIN)
        if (colours.gone.size > 1) line("SET_CONDITION A=PRINT_CALIBRATE B=$base")
        remember(HEARD)
        ifColder(plan.threshold)
        remember(IDLE)
        line("SET_CONDITION_END")
        inState(HEARD) {
            line("SAVE_GCODE_STATE NAME=PART_SKIP")
            line("M83")
            line("G1 E-1 F1800")
            line("G90")
            line("G1 Z${num(above)} F600")
            line("G1 X52.5 Y245 F12000")
            line("G1 Y$PARK_Y F3000")
            line("M400")
            line("M104 S${plan.cooling}")
            line("M106 S255")
        }
        repeat(15) {
            inState(HEARD) {
                waitSeconds(2)
                ifColder(cooled)
                remember(ASKING)
            }
        }
        inState(HEARD) { remember(FINISH) }
        plan.parts.indices.forEach { i ->
            inState(ASKING) {
                line("M106 S0")
                line("M104 S${plan.slot(i)}")
                waitSeconds(16)
                remember(PICKED + i)
                ifColder(plan.threshold)
                remember(ASKING)
            }
        }
        inState(ASKING) { remember(FINISH) }
        plan.parts.forEachIndexed { i, part ->
            inState(PICKED + i) {
                line("M106 S255")
                line("M104 S${plan.understood}")
            }
            repeat(8) {
                inState(PICKED + i) {
                    waitSeconds(4)
                    ifColder(cooled)
                    remember(CONFIRMING + i)
                }
            }
            inState(PICKED + i) { remember(FINISH) }
            inState(CONFIRMING + i) {
                line("M106 S0")
                line("M104 S${plan.sure(i)}")
                waitSeconds(22)
                remember(CONFIRMED + i)
                ifColder(plan.threshold)
                remember(FINISH)
            }
            inState(CONFIRMED + i) {
                line("EXCLUDE_OBJECT NAME=${part.name.recode(Charsets.UTF_8, Charsets.ISO_8859_1)}")
                line("M104 S${plan.done}")
                waitSeconds(8)
                remember(FINISH + (colours.without(gone, i) - gone) * STATES)
            }
        }
        // Where the skip leaves the print, which can be without one of the filaments.
        (listOf(gone) + plan.parts.indices.map { colours.without(gone, it) }).distinct().forEach { then ->
            val state = (then - gone) * STATES
            inState(FINISH + state) {
                line("M106 S0")
                line("M109 S${plan.temp}")
                line("G1 E10 F300")
                line("G1 E-1 F1800")
                line("M400")
                repeat(2) {
                    line("G1 X80 F7200")
                    line("G1 X64 F7200")
                }
                line("G1 Y245 F6000")
                line("G1 X${num(at.x)} Y${num(at.y)} F12000")
                line("G1 Z${num(at.z)} F600")
                line("M106 S${at.fan}")
                line("G1 E1 F1800")
                line("RESTORE_GCODE_STATE NAME=PART_SKIP MOVE=1 MOVE_SPEED=50")
                remember(IDLE + state)
            }
        }
        line(END)
    }

    /** The app's side of the question for part [want]: what to do about each nozzle target it sees. */
    class Talk(
        private val plan: Plan,
        private val want: Int,
    ) {
        enum class Step { NOTHING, HEAT, SKIPPED, MISSED }

        private var asked = false
        private var answered = false
        private var confirmed = false

        /** Whether the printer has heard the app and is asking. */
        val talking get() = asked

        fun on(target: Int): Step =
            when {
                target == plan.hot -> Step.NOTHING
                target == plan.done && confirmed -> Step.SKIPPED
                target == plan.slot(want) && !answered -> {
                    asked = true
                    answered = true
                    Step.HEAT
                }
                target == plan.sure(want) && !confirmed -> {
                    asked = true
                    confirmed = true
                    Step.HEAT
                }
                target == plan.temp -> if (asked) Step.MISSED else Step.NOTHING
                target in plan.done..plan.slot(MAX_PARTS - 1) -> {
                    asked = true
                    Step.NOTHING
                }
                else -> Step.NOTHING
            }
    }

    // --- the plans of the files that were sent to a printer, by file name

    private const val PREFS = "stock_part_skip"
    private const val KEEP = 20

    @Volatile private var prefs: SharedPreferences? = null

    fun open(context: Context) {
        if (prefs == null) prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    }

    private fun key(fileName: String) = fileName.substringAfterLast('/')

    /** Called when [fileName] is sent; without a plan it replaces a file of the same name that had one. */
    fun sent(
        fileName: String,
        plan: Plan?,
    ) {
        val p = prefs ?: return
        val edit = p.edit().remove(key(fileName))
        if (plan != null) {
            val old = p.all.entries.sortedBy { (_, v) -> runCatching { JSONObject(v as String).getLong("at") }.getOrDefault(0L) }
            old.take((old.size - KEEP + 1).coerceAtLeast(0)).forEach { edit.remove(it.key) }
            edit.putString(key(fileName), plan.toJson().put("at", System.currentTimeMillis()).toString())
        }
        edit.apply()
    }

    fun planOf(fileName: String): Plan? = stored(fileName)?.let { runCatching { Plan.fromJson(it) }.getOrNull() }

    /** The plan of the print that [status] is about. */
    fun planFor(status: PrintStatus): Plan? = planOf(status.filename)?.takeIf { status.totalLayer == 0 || status.totalLayer == it.layers }

    /** The [status] of a cloud print, with the parts: the printer itself doesn't report them. */
    fun withParts(status: PrintStatus): PrintStatus {
        val plan = if (status.state.isInProgress) planFor(status) else null
        // The same file can be printed again, with all its parts.
        val begins = status.currentLayer <= 1
        if (plan != null && status.currentLayer == 1 && skippedIn(status.filename).isNotEmpty()) setSkipped(status.filename, emptySet())
        return status.copy(
            objects = plan?.parts.orEmpty(),
            excludedObjects = if (plan == null || begins) emptySet() else skippedIn(status.filename),
            currentObject = null,
        )
    }

    fun skippedIn(fileName: String): Set<String> =
        stored(fileName)?.optJSONArray("skipped")?.let { a -> (0 until a.length()).map { a.getString(it) }.toSet() } ?: emptySet()

    fun setSkipped(
        fileName: String,
        names: Set<String>,
    ) {
        val json = stored(fileName) ?: return
        prefs?.edit()?.putString(key(fileName), json.put("skipped", JSONArray(names.toList())).toString())?.apply()
    }

    private fun stored(fileName: String): JSONObject? =
        prefs?.takeIf { fileName.isNotBlank() }?.getString(key(fileName), null)?.let { runCatching { JSONObject(it) }.getOrNull() }
}
