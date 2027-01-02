//
//  PrinterDownload.swift
//
//  Swift port of `PrinterDownload.kt`.
//

import Foundation

/// The last steps of a cloud print. The printer fetches the G-code itself: 1057 asks for it, 6006
/// messages say how far it got, 1058 calls it off. Then 1020 starts the print.
///
/// A big file on a slow connection takes many minutes, so only silence ends the wait. The "completed"
/// message can get lost: when the printer goes quiet, `fileArrived` asks the cloud whether the file is
/// there. ELEGOO's elegoo-link does both.
///
/// When the connection fails, 1057 and 1020 are sent once more over a new one. The printer may have got
/// the first one all the same, with only its answer lost.
///
/// The printer takes a file only while idle. An older download keeps it busy too: one from another app, or
/// from before this app was closed. So a refused request is sent again after calling that one off. If it has
/// stalled, the printer holds on to it for up to an hour (firmware 02.02.00.03).
final class PrinterDownload: @unchecked Sendable {
    enum Outcome: Equatable {
        case done
        case refused(CloudRtmError)
        /// Refused because the printer isn't idle: `machineStatus` is what it is doing.
        case busy(machineStatus: Int?)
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
    private let send: @Sendable (_ method: Int, _ paramsJSON: String, _ timeoutSec: Double) async -> CloudRtmError?
    private let reconnect: @Sendable () async -> CloudRtmError?
    private let machineStatus: @Sendable () async -> Int?
    private let fileArrived: @Sendable () async -> Bool
    private let onProgress: @Sendable (Int?) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let clock: @Sendable () -> ContinuousClock.Instant

    private let lock = NSLock()
    private var state = State()

    /// - Parameters:
    ///   - send: Sends a command and waits for the printer's answer: nil when it accepted, else the error.
    ///   - reconnect: Connects again: nil when that worked, else what to report.
    ///   - machineStatus: What the printer is doing (`machine_status.status`), nil when it doesn't say.
    ///   - onProgress: Gets the percent downloaded, nil as long as the printer hasn't said.
    init(
        taskId: String,
        send: @escaping @Sendable (_ method: Int, _ paramsJSON: String, _ timeoutSec: Double) async -> CloudRtmError?,
        reconnect: @escaping @Sendable () async -> CloudRtmError?,
        machineStatus: @escaping @Sendable () async -> Int?,
        fileArrived: @escaping @Sendable () async -> Bool,
        onProgress: @escaping @Sendable (Int?) -> Void,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.taskId = taskId
        self.send = send
        self.reconnect = reconnect
        self.machineStatus = machineStatus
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

    /// Throws only `CancellationError`.
    func run(filename: String, url: String, md5: String) async throws -> Outcome {
        let params = ["filename": filename, "url": url, "md5": md5, "taskID": taskId]
        let startedAt = clock()
        do {
            var error = try await request(params)
            if error?.isBusy == true, !Task.isCancelled {
                let doing = try await endOldDownload()
                if let doing, doing != Self.idle { return .busy(machineStatus: doing) }
                // The app can have been suspended since.
                if clock() - startedAt < Self.stale { error = try await request(params) }
                if error?.isBusy == true { return .busy(machineStatus: await machineStatus()) }
            }
            if let error { return .refused(error) }
            // `send` doesn't stop for a cancel, so one during it only shows up here.
            try Task.checkCancellation()
            onProgress(nil)
            return try await wait()
        } catch {
            // Otherwise the printer goes on fetching a file nobody will start. In a task of its own,
            // because this one is cancelled.
            await Task { try? await callOff() }.value
            throw error
        }
    }

    private func request(_ params: [String: String]) async throws -> CloudRtmError? {
        try await sendWithRetry(1057, Self.json(params), within: Self.stale) { _ in
            // Still fetching for the first request, the printer would refuse the second as busy.
            try await callOff()
            forgetMessages()
        }
    }

    /// Returns what the printer is doing afterwards. Busy with anything else, it refuses 1058 and goes on.
    private func endOldDownload() async throws -> Int? {
        try await callOff()
        var doing = await machineStatus()
        for _ in 0..<Self.endTries where doing == Self.downloading {
            try await sleep(.seconds(1))
            doing = await machineStatus()
        }
        forgetMessages()
        return doing
    }

    /// Nil when the print started, else the error.
    func startPrint(paramsJSON: String) async throws -> CloudRtmError? {
        var mayHaveArrived = false
        let error = try await sendWithRetry(1020, paramsJSON, within: Self.startAgain) { mayHaveArrived = $0.mayHaveArrived }
        // Then the printer is busy with this very print: only its first answer got lost.
        return mayHaveArrived && error?.isBusy == true ? nil : error
    }

    /// Waits a second, as elegoo-link does: "cancelled" can come late and would end the next download.
    private func callOff() async throws {
        _ = await send(1058, Self.json(["taskID": taskId]), 5)
        try await sleep(.seconds(1))
    }

    private func forgetMessages() {
        lock.withLock { state = State() }
    }

    private func sendWithRetry(
        _ method: Int,
        _ paramsJSON: String,
        within: Duration,
        beforeRetry: (CloudRtmError) async throws -> Void
    ) async throws -> CloudRtmError? {
        let sentAt = clock()
        guard let error = await send(method, paramsJSON, 20) else { return nil }
        guard error.isConnection else { return error }
        let failure = await reconnect()
        // A cancel can be why that failed.
        try Task.checkCancellation()
        if let failure { return failure }
        try await beforeRetry(error)
        // The app can have been suspended since.
        guard clock() - sentAt < within else { return error }
        let second = await send(method, paramsJSON, 20)
        try Task.checkCancellation()
        return second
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

    private static func json(_ params: [String: String]) -> String {
        (try? JSONEncoder().encode(params)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// `machine_status.status` of a Centauri Carbon 2.
    static let idle = 1
    static let downloading = 11
    static let makingVideo = 12
    /// Asks on its screen whether to go on with a print that a power cut ended.
    static let askingToResume = 15

    private static let endTries = 4

    private static let inProgress = 0
    private static let completed = 1
    private static let failed = 3  // 2 is cancelled

    private static let pollMs = 500
    private static let lookAfterMs = 60_000
    private static let lookEveryMs = 10_000
    private static let giveUpMs = 180_000
    private static let suspended = Duration.seconds(5)
    private static let stale = Duration.seconds(600)
    /// Any later, the print could be over already and a second one would start on top of it.
    private static let startAgain = Duration.seconds(120)
}
