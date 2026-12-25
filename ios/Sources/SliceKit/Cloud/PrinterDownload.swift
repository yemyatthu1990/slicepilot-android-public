//
//  PrinterDownload.swift
//
//  Swift port of `PrinterDownload.kt`.
//

import Foundation

/// The step of a cloud print in which the printer fetches the G-code itself: 1057 asks for it, 6006
/// messages say how far it got, 1058 calls it off.
///
/// A big file on a slow connection takes many minutes, so only silence ends the wait. The "completed"
/// message can get lost: when the printer goes quiet, `fileArrived` asks the cloud whether the file is
/// there. ELEGOO's elegoo-link does both.
final class PrinterDownload: @unchecked Sendable {
    enum Outcome: Equatable {
        case done
        case failed(status: Int, message: String?)
        case timedOut
    }

    private struct State {
        var messages = 0
        var status = PrinterDownload.inProgress
        var percent: Int?
        var error: String?
    }

    private let taskId: String
    private let send: @Sendable (_ method: Int, _ params: [String: String]) async -> Result<Void, CloudRtmError>
    private let fileArrived: @Sendable () async -> Bool
    private let onProgress: @Sendable (Int?) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let clock: @Sendable () -> ContinuousClock.Instant

    private let lock = NSLock()
    private var state = State()

    /// `onProgress` gets the percent downloaded, nil as long as the printer hasn't said.
    init(
        taskId: String,
        send: @escaping @Sendable (_ method: Int, _ params: [String: String]) async -> Result<Void, CloudRtmError>,
        fileArrived: @escaping @Sendable () async -> Bool,
        onProgress: @escaping @Sendable (Int?) -> Void,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.taskId = taskId
        self.send = send
        self.fileArrived = fileArrived
        self.onProgress = onProgress
        self.sleep = sleep
        self.clock = clock
    }

    /// Takes the content of a 6006 message. The first final status stands.
    func onMessage(status: Int?, percent: Int?, error: String?) {
        lock.withLock {
            guard state.status == Self.inProgress else { return }
            state.messages += 1
            if let status, (Self.completed...Self.failed).contains(status) { state.status = status }
            if let percent, percent >= 0 { state.percent = min(100, percent) }
            state.error = error
        }
    }

    /// Throws the printer's refusal, or `CancellationError`.
    func run(filename: String, url: String, md5: String) async throws -> Outcome {
        try await send(1057, ["filename": filename, "url": url, "md5": md5, "taskID": taskId]).get()
        do {
            // `send` doesn't stop for a cancel, so one during it only shows up here.
            try Task.checkCancellation()
            onProgress(nil)
            return try await wait()
        } catch {
            // Otherwise the printer goes on fetching a file nobody will start. In a task of its own,
            // because this one is cancelled.
            Task { [send, taskId] in _ = await send(1058, ["taskID": taskId]) }
            throw error
        }
    }

    private func wait() async throws -> Outcome {
        var seen = 0
        var quietMs = 0
        var heardAt = clock()

        // Back after a long spell in the background, a print starting by itself would be a surprise.
        func arrived() -> Outcome { clock() - heardAt < Self.stale ? .done : .timedOut }

        while true {
            let now = lock.withLock { state }
            if now.status == Self.completed { return arrived() }
            if now.status != Self.inProgress { return .failed(status: now.status, message: now.error) }
            if now.messages != seen {
                seen = now.messages
                quietMs = 0
                heardAt = clock()
                onProgress(now.percent)
            } else if quietMs >= Self.giveUpMs {
                return .timedOut
            }
            let lookAfterMs = now.percent == 100 ? Self.lookEveryMs : Self.lookAfterMs
            if quietMs >= lookAfterMs, quietMs % Self.lookEveryMs == 0, await fileArrived() { return arrived() }

            let sleptAt = clock()
            try await sleep(.milliseconds(Self.pollMs))
            quietMs += Self.pollMs
            // Suspended in the background, the app may have missed messages: look for the file right away.
            if clock() - sleptAt >= Self.suspended { quietMs = max(quietMs, Self.lookAfterMs) }
        }
    }

    private static let inProgress = 0
    private static let completed = 1
    private static let failed = 3  // 2 is cancelled

    private static let pollMs = 500
    private static let lookAfterMs = 60_000
    private static let lookEveryMs = 10_000
    private static let giveUpMs = 180_000
    private static let suspended = Duration.seconds(5)
    private static let stale = Duration.seconds(600)
}
