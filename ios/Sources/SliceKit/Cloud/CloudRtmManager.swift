//
//  CloudRtmManager.swift
//
//  Swift port of `AgoraLifecycle.kt` and `CloudPrintManager.kt` RTM transport:
//  - Serializes Agora native create/destroy calls (`AgoraRtcEngineKit` and `AgoraRtmClientKit`)
//    onto one FIFO background queue so they never race on shared `aosl.framework`.
//  - Handles Elegoo Cloud RTM login, channel subscriptions (`userId` + `userId + serial`),
//    `publishRaw` (method 1054 camera start/heartbeat/stop), and `control` (pause 1021,
//    stop 1022, resume 1023, temperature 1028, light 1029, fan 1030).
//

import AgoraRtmKit
import Foundation

/// Explicit `@unchecked Sendable` wrapper for ObjC SDK handles (`AgoraRtmClientKit`,
/// `AgoraRtcEngineKit`, `UIView`) whose lifetimes are serialized across queues.
public struct AgoraSendableBox<T>: @unchecked Sendable {
    public let value: T
    public init(_ value: T) { self.value = value }
}

/// Serializes all Agora RTC & RTM native engine create/destroy calls onto one background queue
/// (`AgoraLifecycle.kt`), preventing races on shared `aosl.framework` MPQ state.
public enum AgoraLifecycle {
    public static let queue = DispatchQueue(
        label: "world.yemyat.slicepilot.agora-lifecycle",
        qos: .userInitiated
    )

    public static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public static func post(_ work: @escaping @Sendable () -> Void) {
        queue.async {
            work()
        }
    }
}

public enum CloudRtmError: LocalizedError, Equatable, Sendable {
    case message(String)
    /// The printer's answer to a command it didn't accept.
    case refused(code: Int, String)
    /// Logging in again can help. The command may have reached the printer when only the answer is missing.
    case connection(String, mayHaveArrived: Bool = false)

    public var errorDescription: String? {
        switch self {
        case .message(let text), .refused(_, let text), .connection(let text, _): return text
        }
    }

    var isConnection: Bool {
        if case .connection = self { return true }
        return false
    }

    var isBusy: Bool {
        if case .refused(1009, _) = self { return true }
        return false
    }

    var mayHaveArrived: Bool {
        if case .connection(_, true) = self { return true }
        return false
    }
}

private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        let cont = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(returning: value)
    }
}

/// Lets one in at a time, in the order they came.
private final class Turnstile: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        await withCheckedContinuation { cont in
            let free = lock.withLock { () -> Bool in
                if taken {
                    waiting.append(cont)
                    return false
                }
                taken = true
                return true
            }
            if free { cont.resume() }
        }
    }

    func leave() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard waiting.isEmpty else { return waiting.removeFirst() }
            taken = false
            return nil
        }
        next?.resume()
    }
}

private final class RtmDelegateProxy: NSObject, AgoraRtmClientDelegate, @unchecked Sendable {
    var onMessage: ((String) -> Void)?

    func rtmKit(_ rtmKit: AgoraRtmClientKit, didReceiveMessageEvent event: AgoraRtmMessageEvent) {
        if let text = event.message.stringData, !text.isEmpty {
            onMessage?(text)
        } else if let raw = event.message.rawData, let text = String(data: raw, encoding: .utf8), !text.isEmpty {
            onMessage?(text)
        }
    }
}

/// Manages Agora RTM v2 messaging for Elegoo Cloud printers (camera handshake + printer controls).
public final class CloudRtmManager: @unchecked Sendable {
    private let cloud: ElegooCloudClient
    private let stateLock = NSLock()

    // Serializes login/reconnect transitions so concurrent calls don't tear down RTM mid-login.
    private var loginInFlight: Task<Void, Error>?
    private var downloads: [String: PrinterDownload] = [:]
    private let printTurn = Turnstile()

    private var client: AgoraRtmClientKit?
    private var currentRtmUser: String?
    private var currentRtmToken: String?
    private var subscribedChannels: Set<String> = []
    private var cachedCred: AgoraCredential?
    private var cachedCredAt: Date = .distantPast
    private var requestCounter: Int = 1000
    /// The answers hold the `result` of the printer, as JSON.
    private var pendingReplies: [Int: ResumeOnce<Result<Data, CloudRtmError>>] = [:]
    /// The last `askOnce` got no answer, so the next one logs in again.
    private var connectionLost = false

    private let delegateProxy = RtmDelegateProxy()
    private static let credTTL: TimeInterval = 5 * 60

    public init(cloud: ElegooCloudClient) {
        self.cloud = cloud
        delegateProxy.onMessage = { [weak self] content in
            self?.handleIncomingMessage(content)
        }
    }

    /// Pre-connects RTM with `cred` before starting Agora RTC so `publishRaw(action="start")`
    /// does not recreate RTM over shared `aosl.framework` while RTC is initializing.
    public func ensureConnected(cred: AgoraCredential) async {
        stateLock.withLock {
            cachedCred = cred
            cachedCredAt = Date()
        }
        do {
            try await ensureLoggedIn(cred: cred, forceReconnect: false)
        } catch {
            print("CloudRtm: pre-connect failed: \(error.localizedDescription)")
        }
    }

    /// Sends an FDM command envelope (`{id, method: 1054, params: payload}`) over RTM USER channel
    /// (`CloudPrintManager.kt:242 publishRaw`) — used for cloud camera `start`, `heartbeat`, `stop`.
    public func publishRaw(serial: String, payloadJSON: String) async -> Result<Void, CloudRtmError> {
        guard let payloadObj = try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8)) else {
            return .failure(.message("Invalid RTM payload JSON"))
        }
        for attempt in 0...1 {
            let forceRefresh = attempt > 0
            do {
                let cred = try await getCredential(forceRefresh: forceRefresh)
                try await ensureLoggedIn(cred: cred, forceReconnect: forceRefresh)
                guard let kit = currentClient() else {
                    throw CloudRtmError.message("RTM not connected")
                }
                let channel = cred.userId + serial
                await subscribeChannel(kit: kit, channel: channel)

                let reqId = nextRequestId()
                let envelope: [String: Any] = [
                    "id": reqId,
                    "method": 1054,
                    "params": payloadObj,
                ]
                let data = try JSONSerialization.data(withJSONObject: envelope)
                let text = String(data: data, encoding: .utf8) ?? "{}"
                let err = await publishUserText(kit: kit, channel: channel, message: text, timeoutSec: 10)
                if err == nil {
                    return .success(())
                }
                if attempt == 0 {
                    print("CloudRtm: publishRaw failed (\(err ?? "")), reconnecting RTM")
                    clearCachedCredential()
                    continue
                }
                return .failure(.message(err ?? "publish failed"))
            } catch {
                if attempt == 0 {
                    clearCachedCredential()
                    continue
                }
                return .failure(.message(error.localizedDescription))
            }
        }
        return .failure(.message("publish failed"))
    }

    /// Sends a cloud printer control command (pause 1021 / stop 1022 / resume 1023 /
    /// temperature 1028 / case light 1029 / fan 1030) and awaits the printer's RTM reply.
    public func control(
        serial: String,
        method: Int,
        paramsJSON: String = "{}",
        timeoutSec: Double = 15
    ) async -> Result<Void, CloudRtmError> {
        let first = await sendOnce(serial: serial, method: method, paramsJSON: paramsJSON, timeoutSec: timeoutSec)
        guard case .failure(let err) = first, err.isConnection else { return first.map { _ in } }
        print("CloudRtm: control(\(method)) transport error (\(err.localizedDescription)), reconnecting")
        return await sendOnce(serial: serial, method: method, paramsJSON: paramsJSON, timeoutSec: timeoutSec, reconnect: true)
            .map { _ in }
    }

    /// Sends a command and waits for the printer's answer. `reconnect` logs in again first.
    private func sendOnce(
        serial: String,
        method: Int,
        paramsJSON: String,
        timeoutSec: Double,
        reconnect: Bool = false
    ) async -> Result<Data, CloudRtmError> {
        let params = (try? JSONSerialization.jsonObject(with: Data(paramsJSON.utf8))) ?? [:]
        do {
            let (kit, cred) = try await connect(again: reconnect)
            let channel = cred.userId + serial
            await subscribeChannel(kit: kit, channel: channel)
            return await sendAndAwaitReply(kit: kit, channel: channel, method: method, params: params, timeoutSec: timeoutSec)
        } catch {
            return .failure(.connection(error.localizedDescription))
        }
    }

    private func connect(again: Bool) async throws -> (AgoraRtmClientKit, AgoraCredential) {
        do {
            let cred = try await getCredential(forceRefresh: again)
            try await ensureLoggedIn(cred: cred, forceReconnect: again)
            guard let kit = currentClient() else { throw CloudRtmError.message("RTM not connected") }
            return (kit, cred)
        } catch {
            clearCachedCredential()
            throw error
        }
    }

    /// Skips a part of the running print through its file, see `StockPartSkip`. `shown` is its last known status.
    public func skipPart(_ name: String, serial: String, shown: PrintStatus) async -> PartSkipResult {
        // Asked from the printer itself: what the cloud reports can be too old to answer a question in time.
        let known = SkipStatus(shown)
        let skipper = PartSkipper(
            status: { known.now },
            refresh: { [self] in known.update(await askOnce(serial: serial, method: 1002)) },
            setNozzle: { [self] in _ = await askOnce(serial: serial, method: 1028, paramsJSON: "{\"extruder\":\($0)}") }
        )
        return await skipper.skip(name, plan: StockPartSkip.sentPlan(for: shown)?.plan, start: shown)
    }

    /// The status while a part is skipped; `now` is nil when the printer didn't answer.
    private final class SkipStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var last: PrintStatus
        private var answered = true

        init(_ status: PrintStatus) { last = status }

        var now: PrintStatus? { lock.withLock { answered ? last : nil } }

        func update(_ answer: Data?) {
            let json = answer.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            lock.withLock {
                answered = json != nil
                if let json { last = LanStatusMerger.mergeCC2Status(base: last, json: json) }
            }
        }
    }

    /// Sends a command once, without the second try of `control`. Nil when the printer refused it or didn't answer.
    private func askOnce(serial: String, method: Int, paramsJSON: String = "{}") async -> Data? {
        let lost = stateLock.withLock { connectionLost }
        let sentAt = Date()
        let answer = await sendOnce(serial: serial, method: method, paramsJSON: paramsJSON, timeoutSec: 6, reconnect: lost)
        let ms = Int(Date().timeIntervalSince(sentAt) * 1000)
        switch answer {
        case .success(let result):
            print("CloudRtm: ask \(method) \(paramsJSON) answered after \(ms) ms")
            stateLock.withLock { connectionLost = false }
            return result
        case .failure(let error):
            print("CloudRtm: ask \(method) \(paramsJSON) failed after \(ms) ms: \(error.localizedDescription)")
            stateLock.withLock { connectionLost = error.isConnection }
            return nil
        }
    }

    public func release() {
        clearCachedCredential()
        AgoraLifecycle.post { [weak self] in
            guard let self else { return }
            let existing: AgoraRtmClientKit? = self.stateLock.withLock {
                let prev = self.client
                self.client = nil
                self.currentRtmUser = nil
                self.currentRtmToken = nil
                self.subscribedChannels.removeAll()
                return prev
            }
            guard let existing else { return }
            let sem = DispatchSemaphore(value: 0)
            existing.logout { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + .seconds(2))
            _ = existing.destroy()
        }
    }

    /// Dispatches a real Elegoo Cloud print job via Agora RTM:
    /// `method: 1057` (push OSS download link) -> await `method: 6006` (`PrinterDownload`)
    /// -> `method: 1020` (start print with `bedlevel_force` and `slot_map`).
    /// Mirrors Android `CloudPrintManager.print`.
    public func sendPrintJob(
        serial: String,
        filename: String,
        accessUrl: String,
        md5Hex: String,
        bedLeveling: Bool,
        slots: [PrintSlot],
        partSkip: StockPartSkip.Plan? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        onStatus?(String(localized: "Preparing printer download…"))
        // An earlier print can have left a file of the same name on the printer.
        let oldCopy = await cloud.printerFileCreateTime(serial: serial, filename: filename)
        let download = PrinterDownload(
            taskId: serial,
            send: { [self] method, paramsJSON, timeoutSec in
                switch await sendOnce(serial: serial, method: method, paramsJSON: paramsJSON, timeoutSec: timeoutSec) {
                case .success: return nil
                case .failure(let error): return error
                }
            },
            reconnect: { [self] in
                do {
                    _ = try await connect(again: true)
                    return nil
                } catch {
                    return .connection(error.localizedDescription)
                }
            },
            machineStatus: { [self] in
                let answer = await askOnce(serial: serial, method: 1002)
                    .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                return ModelBrowserHTTP.intValue((answer?["machine_status"] as? [String: Any])?["status"])
            },
            fileArrived: { [cloud] in
                guard let oldCopy,
                      let copy = await cloud.printerFileCreateTime(serial: serial, filename: filename)
                else { return false }
                return copy != 0 && copy != oldCopy
            },
            onProgress: { percent in
                if let percent {
                    onStatus?(String(localized: "Printer downloading… \(percent)%"))
                } else {
                    onStatus?(String(localized: "Printer downloading G-code…"))
                }
            }
        )
        // A cancelled print still calls its download off, which must not hit this one.
        await printTurn.enter()
        defer { printTurn.leave() }
        stateLock.withLock { downloads[serial] = download }
        defer {
            stateLock.withLock {
                if downloads[serial] === download { downloads[serial] = nil }
            }
        }
        try Task.checkCancellation()
        switch try await download.run(filename: filename, url: accessUrl, md5: md5Hex) {
        case .done:
            break
        case .refused(let error):
            throw error
        case .busy(let machineStatus):
            FirebaseTelemetry.logEvent("cloud_printer_busy", parameters: ["state": String(machineStatus ?? -1), "platform": "ios"])
            throw CloudRtmError.message(Self.busyMessage(machineStatus))
        case .failed(let status, let message):
            throw CloudRtmError.message(
                message ?? String(localized: "Printer failed to download G-code (status \(status)).")
            )
        case .timedOut:
            throw CloudRtmError.message(String(localized: "Timed out waiting for printer to download G-code."))
        }

        try Task.checkCancellation()
        StockPartSkip.sent(filename, plan: partSkip)
        onStatus?(String(localized: "Starting print…"))
        let slotArr: [[String: Any]] = slots.map { slot in
            [
                "t": slot.t,
                "canvas_id": slot.canvasId,
                "tray_id": slot.trayId,
            ]
        }
        let configObj: [String: Any] = [
            "delay_video": false,
            "printer_check": bedLeveling,
            "print_layout": "A",
            "bedlevel_force": bedLeveling,
            "slot_map": slotArr,
        ]
        let startParams: [String: Any] = [
            "storage_media": "local",
            "filename": filename,
            "config": configObj,
        ]
        guard let stData = try? JSONSerialization.data(withJSONObject: startParams),
              let stJSON = String(data: stData, encoding: .utf8)
        else {
            throw CloudRtmError.message("Failed to encode cloud start print request.")
        }
        if let error = try await download.startPrint(paramsJSON: stJSON) { throw error }
    }

    /// What to do about a printer that isn't idle, from its `machine_status.status`.
    private static func busyMessage(_ machineStatus: Int?) -> String {
        switch machineStatus {
        case PrinterDownload.downloading:
            return String(localized: "The printer is stuck on an earlier download. Turn it off and on again, then send the print once more.")
        case PrinterDownload.makingVideo:
            return String(localized: "The printer is still making a time-lapse video. Try again in a few minutes.")
        case PrinterDownload.askingToResume:
            return String(localized: "The printer asks on its screen whether to continue an interrupted print. Answer there, then send this print again.")
        default:
            return String(localized: "Printer is busy — wait for the current operation to finish.")
        }
    }

    // MARK: - Internal helpers

    private func handleIncomingMessage(_ content: String) {
        guard let data = content.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }

        // Handle printer file-download progress / completion pushes (`method: 6006`).
        if ModelBrowserHTTP.intValue(json["method"]) == 6006,
           let params = (json["params"] as? [String: Any]) ?? (json["result"] as? [String: Any])
        {
            let taskId = ModelBrowserHTTP.stringValue(params["taskID"])
                ?? ModelBrowserHTTP.stringValue(json["serial"])
            let download = stateLock.withLock { taskId.map { downloads[$0] } ?? downloads.values.first }
            download?.onMessage(
                status: ModelBrowserHTTP.intValue(params["status"]),
                percent: ModelBrowserHTTP.intValue(params["progress"]) ?? ModelBrowserHTTP.intValue(params["percent"]),
                error: ModelBrowserHTTP.stringValue(params["error_msg"])
            )
            return
        }

        guard let id = ModelBrowserHTTP.intValue(json["id"]), id >= 0 else { return }

        let waiter = stateLock.withLock { pendingReplies.removeValue(forKey: id) }
        guard let waiter else { return }

        let result = json["result"] as? [String: Any]
        let code: Int
        if let result {
            if let ec = ModelBrowserHTTP.intValue(result["error_code"]) {
                code = ec
            } else if let c = ModelBrowserHTTP.intValue(result["code"]) {
                code = c
            } else {
                code = 0
            }
        } else {
            code = -1
        }
        if code == 0 {
            waiter.resume(.success(result.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()))
        } else {
            let friendly: String? = {
                switch code {
                case 1003: return String(localized: "Printer rejected parameters (error 1003).")
                case 1009: return String(localized: "Printer is busy — wait for the current operation to finish.")
                case 1010: return String(localized: "Printer cannot accept that command in its current state.")
                default: return nil
                }
            }()
            let errMsg = friendly
                ?? ModelBrowserHTTP.stringValue(result?["error_msg"])
                ?? ModelBrowserHTTP.stringValue(json["message"])
                ?? String(localized: "printer error code \(code)")
            waiter.resume(.failure(.refused(code: code, errMsg)))
        }
    }

    private func getCredential(forceRefresh: Bool) async throws -> AgoraCredential {
        let cached: AgoraCredential? = stateLock.withLock {
            if !forceRefresh, let c = cachedCred, Date().timeIntervalSince(cachedCredAt) < Self.credTTL {
                return c
            }
            return nil
        }
        if let cached { return cached }

        let cred = try await cloud.getAgoraCredential()
        stateLock.withLock {
            cachedCred = cred
            cachedCredAt = Date()
        }
        return cred
    }

    private func ensureLoggedIn(cred: AgoraCredential, forceReconnect: Bool) async throws {
        let appId = BuildSecrets.shared.agoraAppId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appId.isEmpty else {
            throw CloudRtmError.message(String(localized: "Agora App ID is not configured in this build."))
        }

        // Atomically join an existing login transition or install a new one under `stateLock`
        // so concurrent callers never race to tear down/recreate AgoraRtmClientKit.
        while true {
            let (existingTask, createdTask): (Task<Void, Error>?, Task<Void, Error>?) = stateLock.withLock {
                if let pending = loginInFlight {
                    return (pending, nil)
                }
                let t = Task<Void, Error> { [self] in
                    let (existing, existingUser, existingToken) = self.stateLock.withLock {
                        (self.client, self.currentRtmUser, self.currentRtmToken)
                    }

                    if !forceReconnect, let existing, existingUser == cred.rtmUserId {
                        // Already logged in with this exact token — avoid redundant renewToken()
                        // or tearing down AgoraRtmClientKit while AgoraRtcEngineKit shares aosl.
                        if existingToken == cred.rtmToken {
                            return
                        }
                        let renewErr = await self.awaitRtmOp(timeoutSec: 10) { completion in
                            existing.renewToken(cred.rtmToken, completion: completion)
                        }
                        if renewErr == nil {
                            self.stateLock.withLock { self.currentRtmToken = cred.rtmToken }
                            return
                        }
                        print("CloudRtm: renewToken failed (\(renewErr ?? "")), re-logging in place")
                    }

                    // Same user: prefer in-place logout + login on the existing client so we never
                    // destroy AgoraRtmClientKit while RTC may be active on shared aosl.framework.
                    if let existing, existingUser == cred.rtmUserId {
                        _ = await self.awaitRtmOp(timeoutSec: 5) { completion in
                            existing.logout(completion)
                        }
                        self.stateLock.withLock {
                            self.subscribedChannels.removeAll()
                            self.currentRtmToken = nil
                        }
                        let reloginErr = await self.awaitRtmOp(timeoutSec: 15) { completion in
                            existing.login(cred.rtmToken, completion: completion)
                        }
                        if reloginErr == nil {
                            self.stateLock.withLock { self.currentRtmToken = cred.rtmToken }
                            await self.subscribeChannel(kit: existing, channel: cred.userId)
                            return
                        }
                        print("CloudRtm: in-place re-login failed (\(reloginErr ?? "")), recreating client")
                    } else if let existing {
                        _ = await self.awaitRtmOp(timeoutSec: 5) { completion in
                            existing.logout(completion)
                        }
                    }

                    let existingBox = AgoraSendableBox(existing)
                    let delegate = self.delegateProxy
                    let newKitBox: AgoraSendableBox<AgoraRtmClientKit> = try await AgoraLifecycle.run { [self] in
                        if let prev = existingBox.value {
                            _ = prev.destroy()
                        }
                        self.stateLock.withLock {
                            self.client = nil
                            self.currentRtmUser = nil
                            self.currentRtmToken = nil
                            self.subscribedChannels.removeAll()
                        }

                        let config = AgoraRtmClientConfig(appId: appId, userId: cred.rtmUserId)
                        let kit = try AgoraRtmClientKit(config, delegate: delegate)
                        return AgoraSendableBox(kit)
                    }
                    let newKit = newKitBox.value

                    let loginErr = await self.awaitRtmOp(timeoutSec: 15) { completion in
                        newKit.login(cred.rtmToken, completion: completion)
                    }
                    if let loginErr {
                        AgoraLifecycle.post { _ = newKitBox.value.destroy() }
                        throw CloudRtmError.message(String(localized: "RTM login failed: \(loginErr)"))
                    }

                    self.stateLock.withLock {
                        self.client = newKit
                        self.currentRtmUser = cred.rtmUserId
                        self.currentRtmToken = cred.rtmToken
                    }

                    await self.subscribeChannel(kit: newKit, channel: cred.userId)
                }
                loginInFlight = t
                return (nil, t)
            }

            if let existingTask {
                _ = try? await existingTask.value
                continue
            }
            if let createdTask {
                defer { stateLock.withLock { loginInFlight = nil } }
                try await createdTask.value
                return
            }
        }
    }

    private func subscribeChannel(kit: AgoraRtmClientKit, channel: String) async {
        let already = stateLock.withLock { subscribedChannels.contains(channel) }
        if already { return }

        let opts = AgoraRtmSubscribeOptions()
        opts.features = .message
        let err = await awaitRtmOp(timeoutSec: 10) { completion in
            kit.subscribe(channelName: channel, option: opts, completion: completion)
        }
        if let err {
            print("CloudRtm: subscribe \(channel) failed: \(err)")
        } else {
            stateLock.withLock {
                _ = subscribedChannels.insert(channel)
            }
        }
    }

    private func sendAndAwaitReply(
        kit: AgoraRtmClientKit,
        channel: String,
        method: Int,
        params: Any,
        timeoutSec: Double
    ) async -> Result<Data, CloudRtmError> {
        let reqId = nextRequestId()
        let envelope: [String: Any] = [
            "id": reqId,
            "method": method,
            "params": params,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              let text = String(data: data, encoding: .utf8)
        else {
            return .failure(.message("Failed to encode RTM command"))
        }

        return await withCheckedContinuation { cont in
            let box = ResumeOnce<Result<Data, CloudRtmError>>(cont)
            stateLock.withLock { pendingReplies[reqId] = box }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
                _ = self?.stateLock.withLock { self?.pendingReplies.removeValue(forKey: reqId) }
                box.resume(.failure(.connection("printer response timed out", mayHaveArrived: true)))
            }

            let opts = AgoraRtmPublishOptions()
            opts.customType = "PlainText"
            opts.channelType = .user
            kit.publish(channelName: channel, message: text, option: opts) { [weak self] _, errorInfo in
                if let err = Self.formatError(errorInfo) {
                    _ = self?.stateLock.withLock { self?.pendingReplies.removeValue(forKey: reqId) }
                    box.resume(.failure(Self.publishError(err)))
                }
            }
        }
    }

    private func publishUserText(
        kit: AgoraRtmClientKit,
        channel: String,
        message: String,
        timeoutSec: Double
    ) async -> String? {
        let opts = AgoraRtmPublishOptions()
        opts.customType = "PlainText"
        opts.channelType = .user
        return await awaitRtmOp(timeoutSec: timeoutSec) { completion in
            kit.publish(channelName: channel, message: message, option: opts, completion: completion)
        }
    }

    private func awaitRtmOp(
        timeoutSec: Double,
        _ invoke: @escaping (@escaping @Sendable (AgoraRtmCommonResponse?, AgoraRtmErrorInfo?) -> Void) -> Void
    ) async -> String? {
        await withCheckedContinuation { cont in
            let box = ResumeOnce<String?>(cont)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec) {
                box.resume("timed out")
            }
            invoke { _, errorInfo in
                box.resume(Self.formatError(errorInfo))
            }
        }
    }

    private static func formatError(_ errorInfo: AgoraRtmErrorInfo?) -> String? {
        guard let errorInfo, errorInfo.errorCode != .ok else { return nil }
        if errorInfo.errorCode == .channelReceiverOffline {
            return String(localized: "Printer is offline — power it on and wait for it to reconnect.")
        }
        let reason = errorInfo.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if reason.isEmpty {
            return "RTM error \(errorInfo.errorCode.rawValue)"
        }
        return "\(reason) (\(errorInfo.errorCode.rawValue))"
    }

    private func currentClient() -> AgoraRtmClientKit? {
        stateLock.withLock { client }
    }

    private func nextRequestId() -> Int {
        stateLock.withLock {
            requestCounter += 1
            return requestCounter
        }
    }

    private func clearCachedCredential() {
        stateLock.withLock {
            cachedCred = nil
            cachedCredAt = .distantPast
        }
    }

    private static func publishError(_ msg: String) -> CloudRtmError {
        let m = msg.lowercased()
        let timedOut = m.contains("timed out") || m.contains("timeout")
        let connection = timedOut
            || m.contains("not connected")
            || m.contains("not logged in")
            || m.contains("token")
            || m.contains("publish")
            || m.contains("connection")
        return connection ? .connection(msg, mayHaveArrived: timedOut) : .message(msg)
    }
}
