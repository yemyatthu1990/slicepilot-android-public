//
//  MoonrakerLiveFeed.swift
//
//  Live reports of a Klipper printer (the listening half of Android's `LanPrintMonitorMoonraker.kt`).
//

import Foundation

/// Everything the printer has said about the watched objects, put together from its updates.
struct MoonrakerReport: @unchecked Sendable {
    /// Grows with every change.
    let version: Int
    /// Klipper objects by name, in the form `/printer/objects/query` answers with.
    let objects: [String: Any]
    let filament: FilamentInfo?
}

/// Subscribes to a Klipper printer over Moonraker's WebSocket and keeps its latest report.
///
/// It only listens: commands stay the plain requests of `LanPrinterClient`. `report` is nil whenever the
/// connection is not known to work, and the caller asks the printer itself until it is back.
final class MoonrakerLiveFeed: @unchecked Sendable {
    /// Moonraker sends something every second, so this much silence means that the connection is dead.
    private static let silenceLimit: Duration = .seconds(10)
    private static let reconnectSeconds: [Double] = [2, 4, 8, 12]
    private static let listRequest = 1
    private static let subscribeRequest = 2

    private let request: URLRequest?
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    // Guarded by `lock`. The rest belongs to `socket`: what an older connection still delivers is ignored.
    private var socket: URLSessionWebSocketTask?
    private var retryWanted = false
    private var subscribed = false
    private var lastHeard = ContinuousClock.now
    private var version = 0
    private var objects: [String: Any] = [:]
    private var available: [String] = []
    private var filament: FilamentInfo?

    init(printer: ConnectedPrinter) {
        request = LanPrinterClient.moonrakerSocketRequest(printer: printer)
    }

    /// What the printer says now; nil while there is no working connection.
    var report: MoonrakerReport? {
        lock.withLock {
            guard subscribed, ContinuousClock.now - lastHeard < Self.silenceLimit else { return nil }
            return MoonrakerReport(version: version, objects: objects, filament: filament)
        }
    }

    func start() {
        guard let request, task == nil else { return }
        task = Task.detached(priority: .utility) { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let worked = await self?.runConnection(request) else { return }
                failures = worked ? 0 : failures + 1
                await self?.waitToRetry(seconds: Self.reconnectSeconds[min(failures, Self.reconnectSeconds.count - 1)])
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// The printer answers again: do not sit out the wait of an outage.
    func retryNow() {
        lock.withLock { retryWanted = true }
    }

    private func waitToRetry(seconds: Double) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !Task.isCancelled, ContinuousClock.now < end, !lock.withLock({ retryWanted }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        lock.withLock { retryWanted = false }
    }

    /// One connection from opening to its end. Returns whether the printer ever reported over it.
    private func runConnection(_ request: URLRequest) async -> Bool {
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        // A plate with many parts can have a list of outlines above the default limit of 1 MB.
        socket.maximumMessageSize = 16 * 1024 * 1024
        let before = lock.withLock {
            self.socket = socket
            forgetReportLocked()
            lastHeard = .now
            return version
        }
        socket.resume()
        // Never waited for: on a dead connection a read can stay open even after the socket is cancelled.
        let reader = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled, let message = try? await socket.receive() {
                switch message {
                case .string(let text): self?.handle(Data(text.utf8), socket)
                case .data(let data): self?.handle(data, socket)
                @unknown default: break
                }
            }
            self?.ended(socket)
        }
        await keepAlive(socket)
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        return lock.withLock {
            self.socket = nil
            forgetReportLocked()
            return version != before
        }
    }

    private func ended(_ old: URLSessionWebSocketTask) {
        lock.withLock {
            if socket === old { socket = nil }
        }
    }

    /// Asks for the reports until they come. Returns when the connection has ended or the printer has gone silent.
    private func keepAlive(_ socket: URLSessionWebSocketTask) async {
        var tick = 0
        while !Task.isCancelled {
            let (open, waiting, silence) = lock.withLock {
                (self.socket === socket, !subscribed, ContinuousClock.now - lastHeard)
            }
            if !open || silence >= Self.silenceLimit { return }
            // Klipper may still be starting: Moonraker answers with an error until it is ready.
            if waiting, tick % 8 == 0 {
                send(["method": "printer.objects.list", "id": Self.listRequest], socket)
            }
            if tick % 8 == 4 {
                socket.sendPing { [weak self] error in
                    if error == nil { self?.heard(socket) }
                }
            }
            tick += 1
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func handle(_ data: Data, _ socket: URLSessionWebSocketTask) {
        guard heard(socket), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        switch json["method"] as? String {
        case "notify_status_update":
            if let changed = (json["params"] as? [Any])?.first as? [String: Any] { lock.withLock { mergeLocked(changed) } }
            return
        case "notify_klippy_ready":
            send(["method": "printer.objects.list", "id": Self.listRequest], socket)
            return
        case "notify_klippy_shutdown", "notify_klippy_disconnected":
            // The subscription ends with Klipper; `keepAlive` asks for a new one.
            lock.withLock { forgetReportLocked() }
            return
        case .some:
            return
        case nil:
            break
        }
        guard let result = json["result"] as? [String: Any] else { return }
        switch json["id"] as? Int {
        case Self.listRequest:
            guard let names = result["objects"] as? [String] else { return }
            lock.withLock {
                available = names
                forgetReportLocked()
            }
            send([
                "method": "printer.objects.subscribe",
                "params": ["objects": LanPrinterClient.moonrakerWatchedObjects(available: names)],
                "id": Self.subscribeRequest,
            ], socket)
        case Self.subscribeRequest:
            guard let status = result["status"] as? [String: Any] else { return }
            lock.withLock {
                // An update that overtook this answer is the newer one.
                let early = objects
                objects = status
                mergeLocked(early)
                subscribed = true
            }
        default:
            break
        }
    }

    /// Updates only carry the fields that changed.
    private func mergeLocked(_ changed: [String: Any]) {
        for (name, value) in changed {
            guard let fields = value as? [String: Any] else { continue }
            let known = objects[name] as? [String: Any] ?? [:]
            objects[name] = known.merging(fields) { _, new in new }
        }
        version += 1
        filament = LanPrinterClient.parseMoonrakerFilament(status: objects, available: available)
    }

    /// Notes a sign of life; false when the connection is not the current one any more.
    @discardableResult
    private func heard(_ from: URLSessionWebSocketTask) -> Bool {
        lock.withLock {
            guard socket === from else { return false }
            lastHeard = .now
            return true
        }
    }

    private func forgetReportLocked() {
        subscribed = false
        objects = [:]
        filament = nil
    }

    private func send(_ message: [String: Any], _ socket: URLSessionWebSocketTask) {
        var full = message
        full["jsonrpc"] = "2.0"
        guard let data = try? JSONSerialization.data(withJSONObject: full),
              let text = String(data: data, encoding: .utf8)
        else { return }
        socket.send(.string(text)) { _ in }
    }
}
