//
//  StockPartSkip.swift
//
//  Port of `StockPartSkip.kt`: skips a part on a Centauri Carbon 2 with stock firmware. The printer takes
//  no skip command from outside, but its G-code has one, and G-code can test the nozzle temperature. So
//  the file gets a question at its layer changes that only runs while the nozzle is hotter than the print
//  ever needs:
//
//   1. The app raises the nozzle target to `Plan.hot`.
//   2. At the next question the printer parks at the waste bin, cools down, and names the parts one after
//      the other through its nozzle target (`Plan.slot`).
//   3. The app raises the target again when it sees its part. The printer cools down, names the part it
//      understood (`Plan.sure`), and skips it only when the app raises the target once more.
//   4. It shows `Plan.done`, heats up, purges, and goes back to where it was.
//
//  Without an answer nothing is skipped, and a late answer can only pick a part that the app then doesn't
//  confirm. Several filaments work as long as they print at the same temperature, and a filament that only
//  the skipped part used isn't loaded again (`Colours`). How the firmware (02.02.00.03) reads the commands is explained in the Kotlin file. Both apps
//  have to write the same blocks.
//

import Foundation

public enum StockPartSkip {
    static let maxParts = 10
    static let begin = ";PART_SKIP_BEGIN"
    static let end = ";PART_SKIP_END"
    private static let header = ";PART_SKIP v1 "
    private static let firstLayer = 3

    /// Before this layer the file still heats up and sets its temperatures, so the app waits.
    static let heatFromLayer = firstLayer - 1
    private static let maxHot = 320
    private static let parkY = 264

    public struct Plan: Equatable, Sendable {
        let parts: [PrintObject]
        /// Nozzle temperature of the print.
        let temp: Int
        let layers: Int

        /// The app's "yes": what it sets the nozzle target to.
        var hot: Int { temp + 15 }
        /// The nozzle temperature that counts as "yes".
        var threshold: Int { temp + 10 }
        var cooling: Int { temp - 8 }
        /// The target while the printer asks for part `i`; never `temp` itself.
        func slot(_ i: Int) -> Int { i < 6 ? temp - 6 + i : temp - 5 + i }
        var understood: Int { temp - 25 }
        /// The target while the printer asks "part `i`, sure?".
        func sure(_ i: Int) -> Int { temp - 21 + i }
        var done: Int { temp - 30 }
    }

    // MARK: The file

    /// Adds the questions to a sliced file. Returns nil and leaves the file alone when it can't be asked:
    /// one part or too many, changing temperatures, or parts printed one after the other (the nozzle would
    /// drive through the finished ones on its way to the bin).
    @discardableResult
    public static func addTo(_ file: URL) -> Plan? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), var (plan, colours) = inspect(data) else { return nil }
        let tmp = file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".skip.tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let every = 1 + (plan.parts.count - 1) / 4
        var questions = 0
        do {
            try Data().write(to: tmp)
            let out = try FileHandle(forWritingTo: tmp)
            defer { try? out.close() }
            var buffer = Data("\(header)\(plan.temp) \(plan.layers)\n".utf8)
            var at = Walk()
            var layers = 0
            var change: Line?
            var held: [Line] = []
            func add(_ line: Line) {
                buffer.append(contentsOf: line)
                buffer.append(0x0A)
            }
            try data.withUnsafeBytes { bytes in
                try eachLine(bytes) { line in
                    guard at.follow(line, &buffer) else { return true }
                    if layers >= firstLayer, colours.gone.count > 1 {
                        if starts(line, changeCommand) {
                            change = line
                            return true
                        }
                        if let m6211 = change {
                            guard tool(of: line) != nil else {
                                held.append(line)
                                return true
                            }
                            buffer.append(contentsOf: colours.change(text(m6211), text(line), inTower: at.inTower).utf8)
                            change = nil
                            held.forEach(add)
                            held.removeAll()
                            return true
                        }
                        if layers == plan.layers, starts(line, "M104 S0") { buffer.append(contentsOf: remember(State.idle).utf8) }
                    }
                    add(line)
                    if let layer = layer(of: line) {
                        if layer == firstLayer, colours.gone.count > 1 { buffer.append(contentsOf: remember(State.idle).utf8) }
                        layers = max(layers, layer)
                        if layer >= firstLayer, layer % every == 0, at.canAsk {
                            buffer.append(contentsOf: question(plan, at, &colours, 0).utf8)
                            // The next part has to wait longer, or the file would grow with every filament.
                            if !colours.askAgain.isEmpty {
                                buffer.append(contentsOf: question(plan, at, &colours, colours.askAgain[questions % colours.askAgain.count]).utf8)
                            }
                            questions += 1
                        }
                    }
                    if buffer.count > 1 << 20 {
                        try out.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                    return true
                }
            }
            try out.write(contentsOf: buffer)
        } catch {
            return nil
        }
        return questions > 0 && rename(tmp.path, file.path) == 0 ? plan : nil
    }

    /// Ends each part ahead of the filament changes in a sliced file, for a Centauri Carbon 2 that skips
    /// parts by itself (community firmware): the slicer leaves most changes inside a part, and a skipped
    /// part would take them along. Returns whether the file had such a change.
    @discardableResult
    public static func endPartsBeforeChanges(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        let config = data.suffix(256 * 1024)
        func says(_ setting: String) -> Bool { config.range(of: Data("\n; \(setting)".utf8)) != nil }
        guard says("printer_model = Elegoo Centauri Carbon 2"), says("exclude_object = 1") else { return false }
        let found = data.withUnsafeBytes { bytes in
            var found = false
            var at = Walk()
            eachLine(bytes) { line in
                found = at.endsPart(at: line)
                at.read(line)
                return !found
            }
            return found
        }
        guard found else { return false }
        let tmp = file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".ends.tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try Data().write(to: tmp)
            let out = try FileHandle(forWritingTo: tmp)
            defer { try? out.close() }
            var buffer = Data()
            var at = Walk()
            try data.withUnsafeBytes { bytes in
                try eachLine(bytes) { line in
                    if at.follow(line, &buffer) {
                        buffer.append(contentsOf: line)
                        buffer.append(0x0A)
                    }
                    if buffer.count > 1 << 20 {
                        try out.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                    return true
                }
            }
            try out.write(contentsOf: buffer)
        } catch {
            return false
        }
        return rename(tmp.path, file.path) == 0
    }

    /// The plan of a file that `addTo` has prepared.
    static func read(_ file: URL) -> Plan? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return data.withUnsafeBytes { bytes in
            var head: [Int]?
            var parts: [PrintObject] = []
            eachLine(bytes) { line in
                if head == nil {
                    guard starts(line, header) else { return false }
                    head = text(line).dropFirst(header.count).split(separator: " ").compactMap { Int($0) }
                }
                if starts(line, "EXCLUDE_OBJECT_DEFINE "), let part = part(of: line) { parts.append(part) }
                return !starts(line, "EXCLUDE_OBJECT_START ") && !starts(line, begin)
            }
            guard let head, head.count == 2, (2...maxParts).contains(parts.count) else { return nil }
            return Plan(parts: parts, temp: head[0], layers: head[1])
        }
    }

    private static func inspect(_ data: Data) -> (Plan, Colours)? {
        let config = data.suffix(256 * 1024)
        func says(_ setting: String) -> Bool { config.range(of: Data("\n; \(setting)".utf8)) != nil }
        guard says("printer_model = Elegoo Centauri Carbon 2"), says("print_sequence = by layer"), !says("spiral_mode = 1")
        else { return nil }
        var parts: [PrintObject] = []
        var users: [Int: Set<String?>] = [:]
        var changes: [Change] = []
        var at = Walk()
        var temp: Int?
        var layers = 0
        var loaded = 0
        var change: String?
        var fits = true
        data.withUnsafeBytes { bytes in
            // What was counted last: most lines are in the same part and colour as the one before.
            var counted: (tool: Int, part: Line?)?
            eachLine(bytes) { line in
                at.read(line)
                if starts(line, header) { fits = false }
                if starts(line, "EXCLUDE_OBJECT_DEFINE "), let part = part(of: line) { parts.append(part) }
                if let layer = layer(of: line) {
                    layers = max(layers, layer)
                    if layer == firstLayer {
                        temp = at.temp
                        loaded = at.tool
                    }
                }
                guard layers >= firstLayer else { return fits }
                if at.temp != temp && at.temp != 0 { fits = false }
                // The Canvas changes the filament in M6211, and the T after it only names the new one. The
                // slicer can put a fan command between them.
                if starts(line, changeCommand) {
                    if change == nil { change = text(line) } else { fits = false }
                } else if let tool = tool(of: line) {
                    if let last = change, let named = last.split(separator: " ").first(where: { $0.hasPrefix("T") }), Int(named.dropFirst()) == tool {
                        changes.append(Change(from: changes.last?.to ?? loaded, to: tool, flush: flush(of: last)))
                    } else {
                        fits = false
                    }
                    change = nil
                } else if change != nil, !line.isEmpty, !["M106 ", "M107", "M73 ", ";"].contains(where: { starts(line, $0) }) {
                    fits = false
                }
                if at.prints(line) {
                    let known = counted.map { $0.tool == at.tool && ($0.part == nil ? at.part == nil : at.part.map($0.part!.elementsEqual) ?? false) } ?? false
                    if !known {
                        users[at.tool, default: []].insert(at.part.map(shown))
                        counted = (at.tool, at.part)
                    }
                }
                return fits
            }
        }
        guard fits, change == nil, let temp, (2...maxParts).contains(parts.count), Set(parts.map(\.name)).count == parts.count,
              temp >= 170, temp + 15 <= maxHot
        else { return nil }
        return (Plan(parts: parts, temp: temp, layers: layers),
                Colours(names: parts.map(\.name), users: users, changes: changes, loaded: loaded, table: flushTable(config)))
    }

    // MARK: Filaments

    /// A filament change in the file, and how much it flushes.
    private struct Change {
        let from: Int
        let to: Int
        let flush: Double
    }

    /// Which filament changes the print still needs after a part was skipped. The printer can only remember
    /// one number, so its hundreds say which parts with a filament of their own are gone.
    private struct Colours {
        /// The parts that are the only ones to use a filament, by place in the plan.
        private let owners: [Int: Set<Int>]
        /// What can be gone: nothing first, then every mix of `owners` that leaves a part to print.
        let gone: [Set<Int>]
        /// The entries of `gone`, apart from the first, that leave something to skip: the last part never is.
        let askAgain: [Int]
        private let changes: [Change]
        private let table: [[Double]]
        /// For each entry of `gone` the filaments that can be in the nozzle now, more than one right after a skip.
        private var inNozzle: [Set<Int>]
        private var next = 0

        init(names: [String], users: [Int: Set<String?>], changes: [Change], loaded: Int, table: [[Double]]) {
            var owners: [Int: Set<Int>] = [:]
            for (tool, by) in users where !changes.isEmpty && by.count == 1 {
                if let name = by.first ?? nil, let part = names.firstIndex(of: name) { owners[part, default: []].insert(tool) }
            }
            let kept = owners.keys.sorted().prefix(maxOwners)
            self.owners = owners.filter { kept.contains($0.key) }
            gone = (0..<(1 << kept.count))
                .map { bits in Set(kept.enumerated().filter { bits >> $0.offset & 1 == 1 }.map(\.element)) }
                .filter { $0.count < names.count }
            askAgain = gone.indices.dropFirst().filter { [gone] in names.count - gone[$0].count > 1 }
            self.changes = changes
            self.table = table
            inNozzle = gone.indices.map { $0 == 0 ? [loaded] : [] }
        }

        /// The entry of `gone` once `part` is gone as well.
        func without(_ state: Int, _ part: Int) -> Int {
            owners[part] == nil ? state : gone.firstIndex(of: gone[state].union([part])) ?? state
        }

        /// The question for `state` comes here, and can take any of the parts away.
        mutating func asked(_ state: Int) {
            for part in owners.keys {
                let then = without(state, part)
                if then > state { inNozzle[then].formUnion(inNozzle[state]) }
            }
        }

        /// The change `m6211` with its `tool` line, for each state the filament it needs and enough flushing.
        mutating func change(_ m6211: String, _ tool: String, inTower: Bool) -> String {
            let change = changes[next]
            next += 1
            var out = ""
            for (state, parts) in gone.enumerated() where !parts.contains(where: { owners[$0]!.contains(change.to) }) {
                let needed = inNozzle[state].filter { $0 != change.to }.map { $0 == change.from ? change.flush : flush($0, change.to) }.max() ?? change.flush
                if !inNozzle[state].isEmpty { inNozzle[state] = [change.to] }
                out += "SET_CONDITION A=PRINT_CALIBRATE B=\(state * states)\n"
                out += needed == change.flush ? m6211 : m6211.split(separator: " ", omittingEmptySubsequences: false)
                    .map { $0.hasPrefix("L") ? "L\(needed)" : String($0) }.joined(separator: " ")
                out += "\n\(tool)\nSET_CONDITION_END\n"
                if inTower { out += tower + "\n" }
            }
            return out
        }

        private func flush(_ from: Int, _ to: Int) -> Double {
            table.indices.contains(from) && table.indices.contains(to) ? table[from][to] : changes.map(\.flush).max() ?? 0
        }
    }

    private static let changeCommand = "M6211 "
    private static let maxOwners = 4

    /// What the slicer flushes from one filament to another, in mm like the L of M6211: rows are the old one.
    private static func flushTable(_ config: Data) -> [[Double]] {
        func setting(_ name: String) -> [Double] {
            guard let tag = config.range(of: Data("\n; \(name) = ".utf8)) else { return [] }
            return String(decoding: config[tag.upperBound...].prefix { $0 != 0x0A }, as: UTF8.self)
                .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        }
        let volumes = setting("flush_volumes_matrix")
        let size = Int(Double(volumes.count).squareRoot())
        guard size >= 2, size * size == volumes.count else { return [] }
        let perMm = Double.pi * 1.75 * 1.75 / 4
        let times = setting("flush_multiplier").first ?? 1
        let lengths = volumes.map { ($0 * times / perMm * 100).rounded(.up) / 100 }
        return stride(from: 0, to: lengths.count, by: size).map { Array(lengths[$0..<($0 + size)]) }
    }

    private static func flush(of m6211: String) -> Double {
        m6211.split(separator: " ").first { $0.hasPrefix("L") }.flatMap { Double($0.dropFirst()) } ?? 0
    }

    // MARK: Lines, as bytes: a file has millions of them

    private typealias Line = Slice<UnsafeRawBufferPointer>

    /// Until `action` returns false.
    private static func eachLine(_ bytes: UnsafeRawBufferPointer, _ action: (Line) throws -> Bool) rethrows {
        guard let base = bytes.baseAddress else { return }
        var start = 0
        while start < bytes.count {
            let end = memchr(base + start, 0x0A, bytes.count - start).map { base.distance(to: $0) } ?? bytes.count
            let hasReturn = end > start && bytes[end - 1] == 0x0D
            if try !action(bytes[start..<(hasReturn ? end - 1 : end)]) { return }
            start = end + 1
        }
    }

    private static func starts(_ line: Line, _ prefix: String) -> Bool { line.starts(with: prefix.utf8) }

    private static func text(_ line: Line) -> String { String(decoding: line, as: UTF8.self) }

    private static func layer(of line: Line) -> Int? {
        guard line.first == UInt8(ascii: "S"), starts(line, "SET_PRINT_STATS_INFO ") else { return nil }
        let line = text(line)
        guard let tag = line.range(of: " CURRENT_LAYER=") else { return nil }
        return Int(line[tag.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    private static func tool(of line: Line) -> Int? {
        guard line.first == UInt8(ascii: "T") else { return nil }
        return Int(text(line.dropFirst().prefix { $0 != UInt8(ascii: ";") }).trimmingCharacters(in: .whitespaces))
    }

    /// The printer turns a-z in the names into capitals and leaves other letters alone, so the app does too.
    private static func shown(_ name: some Sequence<UInt8>) -> String {
        String(decoding: name.map { (0x61...0x7A).contains($0) ? $0 - 32 : $0 }, as: UTF8.self)
    }

    private static func part(of line: Line) -> PrintObject? {
        var name: String?
        var center: PrintObject.Point2D?
        var polygon: [PrintObject.Point2D] = []
        for word in text(line).split(separator: " ") {
            if word.hasPrefix("NAME=") {
                name = shown(word.utf8.dropFirst(5))
            } else if word.hasPrefix("CENTER=") {
                center = point(word.dropFirst(7))
            } else if word.hasPrefix("POLYGON=") {
                polygon = word.dropFirst(8).split(separator: "[").compactMap { point($0.prefix { $0 != "]" }) }
            }
        }
        return name.map { PrintObject(name: $0, center: center, polygon: polygon) }
    }

    private static func point(_ text: Substring) -> PrintObject.Point2D? {
        let xy = text.split(separator: ",").compactMap { Float($0) }
        return xy.count == 2 ? PrintObject.Point2D(x: xy[0], y: xy[1]) : nil
    }

    /// Where the print is and how it is set, as far as a question has to put it back.
    private struct Walk {
        var x = Double.nan
        var y = Double.nan
        var z = Double.nan
        var temp = 0
        var fan = "0"
        var tool = 0
        /// The part that is being printed, as the file spells it.
        var part: Line?
        private(set) var inTower = false
        var canAsk: Bool { part == nil && !x.isNaN && !y.isNaN && !z.isNaN }

        /// Whether `line` begins the prime tower or a filament change, which a skipped part must not take along.
        func endsPart(at line: Line) -> Bool {
            part != nil && (starts(line, tower) || starts(line, ";==========CC2_CHANGE_FILAMENT") || starts(line, changeCommand))
        }

        /// Reads `line`, and ends the part in `out` when it must end here. False for the part's own end, which
        /// then comes too late.
        mutating func follow(_ line: Line, _ out: inout Data) -> Bool {
            if endsPart(at: line), let part {
                out.append(contentsOf: "EXCLUDE_OBJECT_END NAME=".utf8)
                out.append(contentsOf: part)
                out.append(0x0A)
            }
            let late = part == nil && starts(line, "EXCLUDE_OBJECT_END ")
            read(line)
            return !late
        }

        /// Whether `line` lays down filament that belongs to the print itself.
        func prints(_ line: Line) -> Bool {
            !inTower && starts(line, "G1 ") && (axis(line, UInt8(ascii: "E")) ?? 0) > 0
                && (axis(line, UInt8(ascii: "X")) != nil || axis(line, UInt8(ascii: "Y")) != nil)
        }

        mutating func read(_ line: Line) {
            guard let first = line.first else { return }
            if endsPart(at: line) { part = nil }
            switch first {
            case UInt8(ascii: "G"):
                let i = line.startIndex
                guard line.count > 3, (UInt8(ascii: "0")...UInt8(ascii: "3")).contains(line[i + 1]), line[i + 2] == 0x20 else { return }
                if let v = axis(line, UInt8(ascii: "X")) { x = v }
                if let v = axis(line, UInt8(ascii: "Y")) { y = v }
                if let v = axis(line, UInt8(ascii: "Z")) { z = v }
            case UInt8(ascii: "M"):
                if starts(line, "M104 S") || starts(line, "M109 S") {
                    if let v = axis(line, UInt8(ascii: "S")) { temp = Int(v) }
                } else if starts(line, "M106 S") {
                    let command = text(line).prefix { $0 != ";" }
                    if !command.contains(" P") { fan = String(command.dropFirst(6).prefix { $0.isASCII && $0.isNumber || $0 == "." }) }
                } else if starts(line, "M107") {
                    fan = "0"
                } else if starts(line, changeCommand), let v = axis(line, UInt8(ascii: "S")) {
                    temp = Int(v)
                }
            case UInt8(ascii: "T"):
                if let named = StockPartSkip.tool(of: line) { tool = named }
            case UInt8(ascii: "S"):
                if starts(line, tower) { inTower = true } else if starts(line, "SET_CONDITION_END") { inTower = false }
            case UInt8(ascii: "E"):
                if starts(line, "EXCLUDE_OBJECT_START ") {
                    part = line.dropFirst("EXCLUDE_OBJECT_START NAME=".utf8.count)
                } else if starts(line, "EXCLUDE_OBJECT_END ") {
                    part = nil
                }
            default: break
            }
        }

        private func axis(_ line: Line, _ letter: UInt8) -> Double? {
            var i = line.startIndex + 2
            while i < line.endIndex {
                if line[i] == UInt8(ascii: ";") { return nil }
                if line[i] == letter, line[i - 1] == 0x20 { return number(line[(i + 1)...]) }
                i += 1
            }
            return nil
        }

        /// G-code writes plain decimals. Digits up to 2^53 divided by a power of ten round like a parser does.
        private func number(_ digits: Line) -> Double? {
            var value = 0
            var scale = 1.0
            var count = 0
            var minus = false
            var point = false
            for (n, c) in digits.enumerated() {
                switch c {
                case 0x20, UInt8(ascii: ";"): return count > 0 ? (minus ? -1 : 1) * Double(value) / scale : nil
                case UInt8(ascii: "-") where n == 0: minus = true
                case UInt8(ascii: ".") where !point: point = true
                case 0x30...0x39 where count < 15:
                    value = value * 10 + Int(c - 0x30)
                    count += 1
                    if point { scale *= 10 }
                default: return nil
                }
            }
            return count > 0 ? (minus ? -1 : 1) * Double(value) / scale : nil
        }
    }

    // MARK: The question

    private static let tower = "SET_CONDITION A=WIPE_TOWER"

    /// What the file keeps in the printer's number: one of these, plus `states` for each step in `Colours.gone`.
    private static let states = 100
    private enum State {
        static let idle = 0
        static let heard = 11
        static let asking = 12
        static let picked = 50
        static let confirming = 60
        static let confirmed = 70
        static let finish = 98
    }

    private static func remember(_ number: Int) -> String {
        "BED_MESH_CALIBRATE_SET EXECUTE_CALIBRATE_FROM_SLICER=\(number)\n"
    }

    /// The question for a print that has lost the parts of `gone` in `colours`.
    private static func question(_ plan: Plan, _ at: Walk, _ colours: inout Colours, _ gone: Int) -> String {
        let base = gone * states
        colours.asked(gone)
        var out = ""
        func line(_ text: String) {
            out += text
            out += "\n"
        }
        func remember(_ state: Int) { out += StockPartSkip.remember(base + state) }
        func ifColder(_ than: Int) { line("SET_CONDITION A=NOZZLE_TEMP B=\(than)") }
        // Conditions don't nest: one end closes them all.
        func inState(_ state: Int, _ body: () -> Void) {
            line("SET_CONDITION A=PRINT_CALIBRATE B=\(base + state)")
            body()
            line("SET_CONDITION_END")
        }
        // In short steps, because the printer may take the app's command only between two lines.
        func waitSeconds(_ seconds: Int) {
            for _ in 0..<(seconds / 2) {
                line("G4 P2000")
                line("M400")
            }
        }
        func num(_ v: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), v) }
        let cooled = plan.threshold - 3
        let above = min(at.z + 5, 257)

        line(begin)
        if colours.gone.count > 1 { line("SET_CONDITION A=PRINT_CALIBRATE B=\(base)") }
        remember(State.heard)
        ifColder(plan.threshold)
        remember(State.idle)
        line("SET_CONDITION_END")
        inState(State.heard) {
            line("SAVE_GCODE_STATE NAME=PART_SKIP")
            line("M83")
            line("G1 E-1 F1800")
            line("G90")
            line("G1 Z\(num(above)) F600")
            line("G1 X52.5 Y245 F12000")
            line("G1 Y\(parkY) F3000")
            line("M400")
            line("M104 S\(plan.cooling)")
            line("M106 S255")
        }
        for _ in 0..<15 {
            inState(State.heard) {
                waitSeconds(2)
                ifColder(cooled)
                remember(State.asking)
            }
        }
        inState(State.heard) { remember(State.finish) }
        for i in plan.parts.indices {
            inState(State.asking) {
                line("M106 S0")
                line("M104 S\(plan.slot(i))")
                waitSeconds(16)
                remember(State.picked + i)
                ifColder(plan.threshold)
                remember(State.asking)
            }
        }
        inState(State.asking) { remember(State.finish) }
        for (i, part) in plan.parts.enumerated() {
            inState(State.picked + i) {
                line("M106 S255")
                line("M104 S\(plan.understood)")
            }
            for _ in 0..<8 {
                inState(State.picked + i) {
                    waitSeconds(4)
                    ifColder(cooled)
                    remember(State.confirming + i)
                }
            }
            inState(State.picked + i) { remember(State.finish) }
            inState(State.confirming + i) {
                line("M106 S0")
                line("M104 S\(plan.sure(i))")
                waitSeconds(22)
                remember(State.confirmed + i)
                ifColder(plan.threshold)
                remember(State.finish)
            }
            inState(State.confirmed + i) {
                line("EXCLUDE_OBJECT NAME=\(part.name)")
                line("M104 S\(plan.done)")
                waitSeconds(8)
                remember(State.finish + (colours.without(gone, i) - gone) * states)
            }
        }
        // Where the skip leaves the print, which can be without one of the filaments.
        var ends = [gone]
        for i in plan.parts.indices where !ends.contains(colours.without(gone, i)) { ends.append(colours.without(gone, i)) }
        for then in ends {
            let state = (then - gone) * states
            inState(State.finish + state) {
                line("M106 S0")
                line("M109 S\(plan.temp)")
                line("G1 E10 F300")
                line("G1 E-1 F1800")
                line("M400")
                for _ in 0..<2 {
                    line("G1 X80 F7200")
                    line("G1 X64 F7200")
                }
                line("G1 Y245 F6000")
                line("G1 X\(num(at.x)) Y\(num(at.y)) F12000")
                line("G1 Z\(num(at.z)) F600")
                line("M106 S\(at.fan)")
                line("G1 E1 F1800")
                line("RESTORE_GCODE_STATE NAME=PART_SKIP MOVE=1 MOVE_SPEED=50")
                remember(State.idle + state)
            }
        }
        line(end)
        return out
    }

    // MARK: The app's side

    /// The app's side of the question for part `want`: what to do about each nozzle target it sees.
    struct Talk {
        enum Step { case nothing, heat, skipped, missed }

        let plan: Plan
        let want: Int
        /// Whether the printer has heard the app and is asking.
        private(set) var talking = false
        private var answered = false
        private var confirmed = false

        init(plan: Plan, want: Int) {
            self.plan = plan
            self.want = want
        }

        mutating func on(_ target: Int) -> Step {
            if target == plan.hot { return .nothing }
            if target == plan.done, confirmed { return .skipped }
            if target == plan.slot(want), !answered {
                talking = true
                answered = true
                return .heat
            }
            if target == plan.sure(want), !confirmed {
                talking = true
                confirmed = true
                return .heat
            }
            if target == plan.temp { return talking ? .missed : .nothing }
            if (plan.done...plan.slot(maxParts - 1)).contains(target) { talking = true }
            return .nothing
        }
    }

    // MARK: The plans of the files that were sent to a printer, by file name

    private struct Sent: Codable {
        struct Part: Codable {
            var name: String
            var center: [Float]?
            var polygon: [[Float]]
        }

        var parts: [Part]
        var temp: Int
        var layers: Int
        var at: Date
        var skipped: [String] = []
    }

    private static let sentKey = "stock_part_skip"
    private static let keep = 20
    private static let lock = NSLock()

    private static func key(_ fileName: String) -> String { (fileName as NSString).lastPathComponent }

    private static func load() -> [String: Sent] {
        UserDefaults.standard.data(forKey: sentKey).flatMap { try? JSONDecoder().decode([String: Sent].self, from: $0) } ?? [:]
    }

    private static func save(_ all: [String: Sent]) {
        if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: sentKey) }
    }

    /// Called when `fileName` is sent; without a plan it replaces a file of the same name that had one.
    static func sent(_ fileName: String, plan: Plan?) {
        lock.withLock {
            var all = load()
            let had = all.removeValue(forKey: key(fileName)) != nil
            guard had || plan != nil else { return }
            if let plan {
                let old = all.sorted { $0.value.at < $1.value.at }
                for entry in old.prefix(max(0, old.count - keep + 1)) { all[entry.key] = nil }
                all[key(fileName)] = Sent(
                    parts: plan.parts.map { p in
                        Sent.Part(name: p.name, center: p.center.map { [$0.x, $0.y] }, polygon: p.polygon.map { [$0.x, $0.y] })
                    },
                    temp: plan.temp,
                    layers: plan.layers,
                    at: Date()
                )
            }
            save(all)
        }
    }

    /// The plan of a sent file, and the parts of it that were skipped.
    static func sentPlan(_ fileName: String) -> (plan: Plan, skipped: Set<String>)? {
        guard !fileName.isEmpty, let sent = lock.withLock({ load()[key(fileName)] }) else { return nil }
        func point(_ xy: [Float]) -> PrintObject.Point2D? { xy.count == 2 ? PrintObject.Point2D(x: xy[0], y: xy[1]) : nil }
        let parts = sent.parts.map { PrintObject(name: $0.name, center: $0.center.flatMap(point), polygon: $0.polygon.compactMap(point)) }
        return (Plan(parts: parts, temp: sent.temp, layers: sent.layers), Set(sent.skipped))
    }

    /// The same for the print that `status` is about.
    static func sentPlan(for status: PrintStatus) -> (plan: Plan, skipped: Set<String>)? {
        guard let sent = sentPlan(status.filename), status.totalLayer == 0 || status.totalLayer == sent.plan.layers else { return nil }
        return sent
    }

    /// The `status` of a cloud print, with the parts: the printer itself doesn't report them.
    static func withParts(_ status: PrintStatus) -> PrintStatus {
        let sent = status.state.isInProgress ? sentPlan(for: status) : nil
        // The same file can be printed again, with all its parts.
        if sent != nil, status.currentLayer == 1 { setSkipped(status.filename, []) }
        var next = status
        next.objects = sent?.plan.parts ?? []
        next.excludedObjects = status.currentLayer <= 1 ? [] : sent?.skipped ?? []
        next.currentObject = nil
        return next
    }

    static func setSkipped(_ fileName: String, _ names: Set<String>) {
        lock.withLock {
            var all = load()
            guard let old = all[key(fileName)], Set(old.skipped) != names else { return }
            all[key(fileName)]?.skipped = names.sorted()
            save(all)
        }
    }
}
