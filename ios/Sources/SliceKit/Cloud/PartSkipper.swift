//
//  PartSkipper.swift
//
//  Port of `PartSkipper.kt`: the app's side of `StockPartSkip` while a print runs, the same over Wi-Fi
//  and the ELEGOO cloud.
//

import Foundation

public enum PartSkipResult: Sendable { case skipped, refused, notConfirmed }

struct PartSkipper: Sendable {
    /// What the printer reported last, nil without a connection.
    let status: @Sendable () -> PrintStatus?
    /// Asks the printer for more.
    let refresh: @Sendable () async -> Void
    /// Sends the nozzle target, only once: a repeated command could arrive at a later question.
    let setNozzle: @Sendable (Int) async -> Void

    /// Takes until the next question in the file, plus one to four minutes.
    func skip(_ name: String, plan: StockPartSkip.Plan?, start: PrintStatus) async -> PartSkipResult {
        guard let plan, let want = plan.parts.firstIndex(where: { $0.name == name }), start.state == .printing,
              start.totalLayer == 0 || start.currentLayer < start.totalLayer
        else { return .refused }
        let job = start.filename
        var layer = 0
        var talk = StockPartSkip.Talk(plan: plan, want: want)
        var missed = 0
        var heatedAt: Date?

        func running() -> Bool {
            guard let now = status() else { return false }
            return now.filename == job && now.state.isInProgress && now.state != .connecting
        }
        // The next print may well be the same file: its parts are not this one's.
        func ended() -> Bool {
            guard let now = status() else { return false }
            return now.state.isTerminal || now.state == .stopping || now.state == .idle
                || (!now.filename.isEmpty && now.filename != job) || (now.currentLayer > 0 && now.currentLayer < layer)
        }
        func heat() async {
            await setNozzle(plan.hot)
            heatedAt = Date()
        }

        // A connection that comes back within the wait carries on; a print that ends doesn't.
        var gone = 0
        while gone < 40, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1500))
            await refresh()
            // Not cooled after the print: setting a target would heat a printer that nobody is using.
            if ended() { return .notConfirmed }
            guard running(), let now = status() else {
                gone += 1
                continue
            }
            gone = 0
            layer = max(layer, now.currentLayer)
            guard now.state == .printing, now.currentLayer >= StockPartSkip.heatFromLayer else { continue }
            let target = now.nozzleTarget.wholeNumber
            switch talk.on(target) {
            case .heat: await heat()
            case .skipped:
                StockPartSkip.setSkipped(job, (StockPartSkip.sentPlan(job)?.skipped ?? []).union([name]))
                return .skipped
            case .missed:
                missed += 1
                if missed == 3 { return .notConfirmed }
                talk = StockPartSkip.Talk(plan: plan, want: want)
                await heat()
            case .nothing:
                // Not sent yet, the command got lost, or the file has set its own temperature since.
                if !talk.talking, target != plan.hot, heatedAt.map({ Date().timeIntervalSince($0) > 8 }) ?? true { await heat() }
            }
        }
        if heatedAt != nil, !talk.talking, running() { await setNozzle(plan.temp) }
        return .notConfirmed
    }
}
