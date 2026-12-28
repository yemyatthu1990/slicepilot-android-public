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
//  confirm. How the firmware (02.02.00.03) reads the commands is explained in the Kotlin file. Both apps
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
    /// one part or too many, several filaments, changing temperatures, or parts printed one after the
    /// other (the nozzle would drive through the finished ones on its way to the bin).
    @discardableResult
    public static func addTo(_ file: URL) -> Plan? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), let plan = inspect(data) else { return nil }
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
            try data.withUnsafeBytes { bytes in
                try eachLine(bytes) { line in
                    at.read(line)
                    buffer.append(contentsOf: line)
                    buffer.append(0x0A)
                    if let layer = layer(of: line), layer >= firstLayer, layer % every == 0, at.canAsk {
                        buffer.append(contentsOf: question(plan, at).utf8)
                        questions += 1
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

    private static func inspect(_ data: Data) -> Plan? {
        let config = data.suffix(256 * 1024)
        func says(_ setting: String) -> Bool { config.range(of: Data("\n; \(setting)".utf8)) != nil }
        guard says("printer_model = Elegoo Centauri Carbon 2"), says("print_sequence = by layer"), !says("spiral_mode = 1")
        else { return nil }
        var parts: [PrintObject] = []
        var at = Walk()
        var temp: Int?
        var layers = 0
        var fits = true
        data.withUnsafeBytes { bytes in
            eachLine(bytes) { line in
                at.read(line)
                if starts(line, header) { fits = false }
                if starts(line, "EXCLUDE_OBJECT_DEFINE "), let part = part(of: line) { parts.append(part) }
                if let layer = layer(of: line) {
                    layers = max(layers, layer)
                    if layer == firstLayer {
                        temp = at.temp
                        at.toolChanged = false
                    }
                }
                if layers >= firstLayer, at.toolChanged || (at.temp != temp && at.temp != 0) { fits = false }
                return fits
            }
        }
        guard fits, let temp, (2...maxParts).contains(parts.count), Set(parts.map(\.name)).count == parts.count,
              temp >= 170, temp + 15 <= maxHot
        else { return nil }
        return Plan(parts: parts, temp: temp, layers: layers)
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

    /// The printer turns a-z in the names into capitals and leaves other letters alone, so the app does too.
    private static func part(of line: Line) -> PrintObject? {
        var name: String?
        var center: PrintObject.Point2D?
        var polygon: [PrintObject.Point2D] = []
        for word in text(line).split(separator: " ") {
            if word.hasPrefix("NAME=") {
                name = String(decoding: word.utf8.dropFirst(5).map { (0x61...0x7A).contains($0) ? $0 - 32 : $0 }, as: UTF8.self)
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
        var toolChanged = false
        private var inPart = false
        var canAsk: Bool { !inPart && !x.isNaN && !y.isNaN && !z.isNaN }

        mutating func read(_ line: Line) {
            guard let first = line.first else { return }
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
                } else if starts(line, "M6211") {
                    toolChanged = true
                }
            case UInt8(ascii: "T"):
                if let second = line.dropFirst().first, (0x30...0x39).contains(second) { toolChanged = true }
            case UInt8(ascii: "E"):
                if starts(line, "EXCLUDE_OBJECT_START ") { inPart = true } else if starts(line, "EXCLUDE_OBJECT_END ") { inPart = false }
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

    /// What the file keeps in the printer's number.
    private enum State {
        static let idle = 0
        static let heard = 11
        static let asking = 12
        static let picked = 50
        static let confirming = 60
        static let confirmed = 70
        static let finish = 98
    }

    private static func question(_ plan: Plan, _ at: Walk) -> String {
        var out = ""
        func line(_ text: String) {
            out += text
            out += "\n"
        }
        func remember(_ state: Int) { line("BED_MESH_CALIBRATE_SET EXECUTE_CALIBRATE_FROM_SLICER=\(state)") }
        func ifColder(_ than: Int) { line("SET_CONDITION A=NOZZLE_TEMP B=\(than)") }
        // Conditions don't nest: one end closes them all.
        func inState(_ state: Int, _ body: () -> Void) {
            line("SET_CONDITION A=PRINT_CALIBRATE B=\(state)")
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
                remember(State.finish)
            }
        }
        inState(State.finish) {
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
            remember(State.idle)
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
