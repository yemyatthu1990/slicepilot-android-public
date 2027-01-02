//
//  LanMultiProtocolMonitors.swift
//
//  Native Swift implementations of six LAN printer protocols matching Android:
//  1. OctoPrint (HTTP REST + X-Api-Key)
//  2. PrusaLink (HTTP REST + HTTP Digest / X-Api-Key)
//  3. FlashForge LAN (HTTP POST :8898 + IFS slots)
//  4. Creality OS (WebSocket :9999 `wsslicer` + HTTP upload + CFS slots + object exclusion)
//  5. Bambu Lab LAN Developer Mode (MQTT/TLS :8883 + implicit FTPS :990 + TLS :6000 camera + AMS)
//  6. Anycubic LAN Mode lives in AnycubicLan.swift
//

import CommonCrypto
import Foundation
import Network

// MARK: - Shared Helpers

private enum MultiProtoUtil {
    static func md5Hex(_ data: Data, uppercase: Bool = false) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        let fmt = uppercase ? "%02X" : "%02x"
        return digest.map { String(format: fmt, $0) }.joined()
    }

    static func md5Hex(_ str: String, uppercase: Bool = false) -> String {
        md5Hex(Data(str.utf8), uppercase: uppercase)
    }

    static func baseURL(host: String, port: Int) -> String {
        (port == 80 || !(1...65535).contains(port)) ? "http://\(host)" : "http://\(host):\(port)"
    }

    static func normalizeHexColor(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 8 { return "#\(s.prefix(6))" }
        if s.count == 6 { return "#\(s)" }
        return nil
    }
}

// MARK: - 1. OctoPrint LAN Monitor & Client

public final class OctoPrintLanMonitor: LanLiveMonitor, @unchecked Sendable {
    private let ip: String
    private let port: Int
    private let apiKey: String

    private let lock = NSLock()
    private var running = false
    private var pollTask: Task<Void, Never>?
    private var currentStatus = PrintStatus(state: .connecting)
    private var streamURL: String?
    private var snapURL: String?

    public var onStatus: (@Sendable (PrintStatus) -> Void)?

    public var cameraNeedsArm: Bool { false }
    public var cameraWarmupMs: Int { 0 }
    public var cameraStreamURL: String {
        lock.withLock { streamURL } ?? "http://\(ip)/webcam/?action=stream"
    }
    public var cameraSnapshotURL: String? {
        lock.withLock { snapURL } ?? "http://\(ip)/webcam/?action=snapshot"
    }
    public var cameraApiKey: String { apiKey }

    public init(ip: String, port: Int = 80, apiKey: String = "") {
        self.ip = ip
        self.port = port
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func start() async -> Bool {
        shutdown()
        lock.withLock {
            running = true
            currentStatus = PrintStatus(state: .connecting)
        }
        onStatus?(PrintStatus(state: .connecting))
        let ok = await pollOnce()
        await fetchWebcamSettings()
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, self.lock.withLock({ self.running }) else { break }
                _ = await self.pollOnce()
            }
        }
        lock.withLock { pollTask = task }
        return ok
    }

    private func getJSON(_ path: String) async -> [String: Any]? {
        guard let url = URL(string: "\(MultiProtoUtil.baseURL(host: ip, port: port))\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6)
        if !apiKey.isEmpty { req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    private func postJSON(_ path: String, body: [String: Any]) {
        guard let url = URL(string: "\(MultiProtoUtil.baseURL(host: ip, port: port))\(path)"),
              let data = try? JSONSerialization.data(withJSONObject: body)
        else { return }
        let key = apiKey
        Task.detached(priority: .utility) {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !key.isEmpty { req.setValue(key, forHTTPHeaderField: "X-Api-Key") }
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    private func fetchWebcamSettings() async {
        guard let settings = await getJSON("/api/settings"),
              let webcam = settings["webcam"] as? [String: Any]
        else { return }
        let base = MultiProtoUtil.baseURL(host: ip, port: port)
        func resolve(_ raw: String?) -> String? {
            guard let r = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return nil }
            if r.lowercased().hasPrefix("http://") || r.lowercased().hasPrefix("https://") {
                return LanPrinterClient.rewriteLoopbackCameraHost(r, host: ip)
            }
            return "\(base)\(r.hasPrefix("/") ? r : "/\(r)")"
        }
        let s = resolve(webcam["streamUrl"] as? String)
        let p = resolve(webcam["snapshotUrl"] as? String)
        lock.withLock {
            if let s { streamURL = s }
            if let p { snapURL = p }
        }
    }

    private func pollOnce() async -> Bool {
        async let jobTask = getJSON("/api/job")
        async let printerTask = getJSON("/api/printer?exclude=sd")
        let (job, printer) = await (jobTask, printerTask)
        guard job != nil || printer != nil else {
            let st: PrintStatus = lock.withLock {
                currentStatus.live = false
                return currentStatus
            }
            onStatus?(st)
            return false
        }
        let next: PrintStatus = lock.withLock {
            let merged = Self.mergeStatus(base: currentStatus, printer: printer, job: job)
            currentStatus = merged
            return merged
        }
        onStatus?(next)
        return true
    }

    public func pausePrint() {
        postJSON("/api/job", body: ["command": "pause", "action": "pause"])
    }
    public func resumePrint() {
        postJSON("/api/job", body: ["command": "pause", "action": "resume"])
    }
    public func stopPrint() {
        postJSON("/api/job", body: ["command": "cancel"])
    }
    public func setTemperature(extruder: Int?, bed: Int?) {
        if let extruder {
            postJSON("/api/printer/tool", body: ["command": "target", "targets": ["tool0": max(0, extruder)]])
        }
        if let bed {
            postJSON("/api/printer/bed", body: ["command": "target", "target": max(0, bed)])
        }
    }
    public func setFanSpeed(target: String, speed: Int) {
        guard target == "fan" else { return }
        postJSON("/api/printer/command", body: ["command": "M106 S\(min(255, max(0, speed)))"])
    }
    public func setPrintSpeed(mode: Int, percent: Int?) {
        let presets = [50, 100, 150, 200]
        let pct = min(300, max(10, percent ?? presets[min(3, max(0, mode))]))
        postJSON("/api/printer/command", body: ["command": "M220 S\(pct)"])
    }
    public func setLight(on _: Bool) {}
    public func setCamera(enable _: Bool) {}
    public func armAutoResume() {}
    public func resetForNewPrint(filename: String, totalLayers: Int, estimatedSeconds: Int?) {
        let updated: PrintStatus = lock.withLock {
            currentStatus.state = .printing
            currentStatus.filename = filename
            currentStatus.progress = 0
            currentStatus.totalLayer = max(1, totalLayers)
            currentStatus.remainingSec = estimatedSeconds
            currentStatus.live = true
            return currentStatus
        }
        onStatus?(updated)
    }
    public func shutdown() {
        let t = lock.withLock { () -> Task<Void, Never>? in
            running = false
            let old = pollTask
            pollTask = nil
            return old
        }
        t?.cancel()
    }

    public static func mergeStatus(base: PrintStatus, printer: [String: Any]?, job: [String: Any]?) -> PrintStatus {
        var s = base
        if let temp = printer?["temperature"] as? [String: Any] {
            if let t0 = temp["tool0"] as? [String: Any] {
                if let a = (t0["actual"] as? NSNumber)?.floatValue { s.nozzleTemp = a }
                if let t = (t0["target"] as? NSNumber)?.floatValue { s.nozzleTarget = t }
            }
            if let bed = temp["bed"] as? [String: Any] {
                if let a = (bed["actual"] as? NSNumber)?.floatValue { s.bedTemp = a }
                if let t = (bed["target"] as? NSNumber)?.floatValue { s.bedTarget = t }
            }
            if let ch = temp["chamber"] as? [String: Any], let a = (ch["actual"] as? NSNumber)?.floatValue {
                s.chamberTemp = a
            }
        }
        let flags = (printer?["state"] as? [String: Any])?["flags"] as? [String: Any]
        let rawState = (job?["state"] as? String)?.lowercased() ?? ""
        if (flags?["pausing"] as? Bool) == true || rawState.contains("pausing") { s.state = .pausing }
        else if (flags?["paused"] as? Bool) == true || rawState.contains("paused") { s.state = .paused }
        else if (flags?["cancelling"] as? Bool) == true || rawState.contains("cancelling") { s.state = .stopping }
        else if (flags?["printing"] as? Bool) == true || rawState.contains("printing") { s.state = .printing }
        else if (flags?["error"] as? Bool) == true || rawState.contains("error") { s.state = .error }
        else if (flags?["ready"] as? Bool) == true || rawState.contains("operational") { s.state = .idle }

        if let f = (job?["job"] as? [String: Any])?["file"] as? [String: Any] {
            let fn = (f["display"] as? String) ?? (f["name"] as? String) ?? ""
            if !fn.isEmpty { s.filename = fn }
        }
        if let prog = job?["progress"] as? [String: Any] {
            if let c = (prog["completion"] as? NSNumber)?.doubleValue { s.progress = min(100, max(0, c.wholeNumber)) }
            if let pt = ModelBrowserHTTP.printerNumber(prog["printTime"]) { s.elapsedSec = max(0, pt) }
            if let pl = ModelBrowserHTTP.printerNumber(prog["printTimeLeft"]) { s.remainingSec = max(0, pl) }
        }
        if s.state == .idle {
            s.progress = 0; s.elapsedSec = 0; s.remainingSec = nil
        }
        s.live = true
        return s
    }

    public static func probe(rawHost: String, apiKey: String) async throws -> DiscoveredPrinter {
        let (host, explicitPort) = LanPrinterClient.parseHostAndPort(rawHost)
        guard !host.isEmpty else { throw LanPrinterError.message(String(localized: "Enter a printer IP address or hostname.")) }
        let ports = explicitPort.map { [$0] } ?? [80, 5000]
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var authErr = false
        var lastErr = String(localized: "No OctoPrint server answered at \(host).")
        for port in ports {
            guard let url = URL(string: "\(MultiProtoUtil.baseURL(host: host, port: port))/api/version") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 5)
            if !key.isEmpty { req.setValue(key, forHTTPHeaderField: "X-Api-Key") }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 || code == 403 { authErr = true; lastErr = String(localized: "OctoPrint rejected the API key."); continue }
                guard (200...299).contains(code),
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (j["server"] != nil || j["api"] != nil)
                else { continue }
                let ver = (j["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "OctoPrint"
                return DiscoveredPrinter(
                    id: "octoprint:\(host):\(port)",
                    ip: host,
                    port: port,
                    serial: "octoprint:\(host):\(port)",
                    model: "OctoPrint",
                    name: "\(ver) (\(host))",
                    lanMode: true,
                    needsAccessCode: !key.isEmpty,
                    lanProtocol: .octoprint,
                    apiKey: key
                )
            } catch {
                lastErr = String(localized: "Couldn't reach \(host):\(port) (\(error.localizedDescription))")
            }
        }
        if authErr { throw LanPrinterError.message(String(localized: "OctoPrint API key required or invalid for \(host).")) }
        throw LanPrinterError.message(lastErr)
    }

    public static func uploadAndPrint(printer: ConnectedPrinter, gcodeURL: URL, timelapse: Bool = false) async throws {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP.")) }
        let fileData = try Data(contentsOf: gcodeURL)
        guard !fileData.isEmpty else { throw LanPrinterError.message(String(localized: "Sliced G-code file is empty.")) }
        let base = MultiProtoUtil.baseURL(host: ip, port: printer.port)
        await configureTimelapse(base: base, apiKey: printer.apiKey, enabled: timelapse)
        guard let url = URL(string: "\(base)/api/files/local") else { throw LanPrinterError.message(String(localized: "Invalid OctoPrint URL.")) }

        let boundary = "SlicePilot-\(UUID().uuidString)"
        var body = Data()
        func addField(_ k: String, _ v: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        addField("select", "true")
        addField("print", "true")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(gcodeURL.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !printer.apiKey.isEmpty { req.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key") }
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw LanPrinterError.message(String(localized: "OctoPrint rejected the API key.")) }
        guard (200...299).contains(code) else {
            throw LanPrinterError.message(String(localized: "OctoPrint upload failed (HTTP \(code))."))
        }
        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let eff = j["effectivePrint"] as? Bool, !eff
        {
            throw LanPrinterError.message(String(localized: "File uploaded, but OctoPrint did not start the print (printer busy or not ready)."))
        }
    }

    private static func configureTimelapse(base: String, apiKey: String, enabled: Bool) async {
        guard let url = URL(string: "\(base)/api/timelapse") else { return }
        if enabled {
            var getReq = URLRequest(url: url, timeoutInterval: 6)
            if !apiKey.isEmpty { getReq.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
            if let (d, resp) = try? await URLSession.shared.data(for: getReq),
               let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let cfg = j["config"] as? [String: Any],
               let t = (cfg["type"] as? String)?.lowercased(),
               !t.isEmpty, t != "off"
            {
                return
            }
        }
        var postReq = URLRequest(url: url, timeoutInterval: 6)
        postReq.httpMethod = "POST"
        postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { postReq.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        let payload: [String: Any] = ["type": enabled ? "zchange" : "off", "save": true]
        postReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: postReq)
    }
}

// MARK: - 2. PrusaLink LAN Monitor & Client

public final class PrusaLinkLanMonitor: LanLiveMonitor, @unchecked Sendable {
    private let ip: String
    private let port: Int
    private let credential: String

    private let lock = NSLock()
    private var running = false
    private var pollTask: Task<Void, Never>?
    private var currentStatus = PrintStatus(state: .connecting)
    private var activeJobId: Int?
    private var snapURL: String?

    public var onStatus: (@Sendable (PrintStatus) -> Void)?

    public var cameraNeedsArm: Bool { false }
    public var cameraWarmupMs: Int { 0 }
    public var cameraStreamURL: String { cameraSnapshotURL ?? "\(MultiProtoUtil.baseURL(host: ip, port: port))/api/v1/cameras/snap" }
    public var cameraSnapshotURL: String? {
        lock.withLock { snapURL } ?? "\(MultiProtoUtil.baseURL(host: ip, port: port))/api/v1/cameras/snap"
    }
    public var cameraApiKey: String { credential }
    public var cameraDigestCredentials: (user: String, pass: String)? {
        let p = Self.parseCredential(credential)
        return p.pass.isEmpty ? nil : p
    }

    public init(ip: String, port: Int = 80, credential: String = "") {
        self.ip = ip
        self.port = port
        self.credential = credential.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseCredential(_ raw: String) -> (user: String, pass: String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = t.firstIndex(of: ":") {
            return (String(t[..<idx]), String(t[t.index(after: idx)...]))
        }
        return ("maker", t)
    }

    private static func authedRequest(
        method: String,
        base: String,
        path: String,
        credential: String,
        body: Data? = nil,
        extraHeaders: [String: String] = [:]
    ) async -> (Int, Data)? {
        guard let url = URL(string: "\(base)\(path)") else { return nil }
        let (user, pass) = parseCredential(credential)
        func makeReq(auth: String? = nil, useApiKey: Bool = false) -> URLRequest {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = method
            req.httpBody = body
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
            else if useApiKey && !pass.isEmpty { req.setValue(pass, forHTTPHeaderField: "X-Api-Key") }
            return req
        }
        guard let (d1, r1) = try? await URLSession.shared.data(for: makeReq(useApiKey: !credential.contains(":"))),
              let h1 = r1 as? HTTPURLResponse
        else { return nil }
        if h1.statusCode == 401 && !pass.isEmpty,
           let www = h1.value(forHTTPHeaderField: "WWW-Authenticate"),
           let digest = CameraStreamClient.buildDigestAuthHeader(method: method, uri: path, user: user, pass: pass, wwwAuth: www)
        {
            guard let (d2, r2) = try? await URLSession.shared.data(for: makeReq(auth: digest)),
                  let h2 = r2 as? HTTPURLResponse
            else { return nil }
            return (h2.statusCode, d2)
        }
        return (h1.statusCode, d1)
    }

    public func start() async -> Bool {
        shutdown()
        lock.withLock {
            running = true
            currentStatus = PrintStatus(state: .connecting)
        }
        onStatus?(PrintStatus(state: .connecting))
        let ok = await pollOnce()
        await discoverCamera()
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, self.lock.withLock({ self.running }) else { break }
                _ = await self.pollOnce()
            }
        }
        lock.withLock { pollTask = task }
        return ok
    }

    private func discoverCamera() async {
        let base = MultiProtoUtil.baseURL(host: ip, port: port)
        guard let (code, data) = await Self.authedRequest(method: "GET", base: base, path: "/api/v1/cameras", credential: credential),
              (200...299).contains(code),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = j["camera_list"] as? [[String: Any]]
        else { return }
        for cam in list where (cam["connected"] as? Bool) ?? true {
            let cid = ((cam["config"] as? [String: Any])?["camera_id"] as? String) ?? ""
            let url = cid.isEmpty ? "\(base)/api/v1/cameras/snap" : "\(base)/api/v1/cameras/\(cid)/snap"
            lock.withLock { snapURL = url }
            return
        }
    }

    private func pollOnce() async -> Bool {
        let base = MultiProtoUtil.baseURL(host: ip, port: port)
        guard let (code, data) = await Self.authedRequest(method: "GET", base: base, path: "/api/v1/status", credential: credential),
              (200...299).contains(code),
              let statusObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let st: PrintStatus = lock.withLock { currentStatus.live = false; return currentStatus }
            onStatus?(st)
            return false
        }
        let jid = (statusObj["job"] as? [String: Any])?["id"] as? Int
        lock.withLock { activeJobId = jid }
        var jobObj: [String: Any]? = nil
        if jid != nil,
           let (jc, jd) = await Self.authedRequest(method: "GET", base: base, path: "/api/v1/job", credential: credential),
           (200...299).contains(jc)
        {
            jobObj = try? JSONSerialization.jsonObject(with: jd) as? [String: Any]
        }
        let next: PrintStatus = lock.withLock {
            let m = Self.mergeStatus(base: currentStatus, status: statusObj, job: jobObj)
            currentStatus = m
            return m
        }
        onStatus?(next)
        return true
    }

    public func pausePrint() { sendJobAction(method: "PUT", suffix: "/pause") }
    public func resumePrint() { sendJobAction(method: "PUT", suffix: "/resume") }
    public func stopPrint() { sendJobAction(method: "DELETE", suffix: "") }
    private func sendJobAction(method: String, suffix: String) {
        guard let jid = lock.withLock({ activeJobId }) else { return }
        let base = MultiProtoUtil.baseURL(host: ip, port: port)
        let cred = credential
        Task.detached(priority: .utility) {
            _ = await Self.authedRequest(method: method, base: base, path: "/api/v1/job/\(jid)\(suffix)", credential: cred)
        }
    }
    public func setTemperature(extruder _: Int?, bed _: Int?) {}
    public func setFanSpeed(target _: String, speed _: Int) {}
    public func setPrintSpeed(mode _: Int, percent _: Int?) {}
    public func setLight(on _: Bool) {}
    public func setCamera(enable _: Bool) {}
    public func armAutoResume() {}
    public func resetForNewPrint(filename: String, totalLayers: Int, estimatedSeconds: Int?) {
        let updated: PrintStatus = lock.withLock {
            currentStatus.state = .printing; currentStatus.filename = filename
            currentStatus.progress = 0; currentStatus.totalLayer = max(1, totalLayers)
            currentStatus.remainingSec = estimatedSeconds; currentStatus.live = true
            return currentStatus
        }
        onStatus?(updated)
    }
    public func shutdown() {
        let t = lock.withLock { () -> Task<Void, Never>? in running = false; let old = pollTask; pollTask = nil; return old }
        t?.cancel()
    }

    public static func mergeStatus(base: PrintStatus, status: [String: Any], job: [String: Any]?) -> PrintStatus {
        var s = base
        if let p = status["printer"] as? [String: Any] {
            switch (p["state"] as? String)?.uppercased() ?? "" {
            case "PRINTING", "BUSY": s.state = .printing
            case "PAUSED": s.state = .paused
            case "FINISHED": s.state = .completed
            case "STOPPED": s.state = .stopped
            case "ERROR", "ATTENTION": s.state = .error
            case "IDLE", "READY": s.state = .idle
            default: break
            }
            if let v = (p["temp_nozzle"] as? NSNumber)?.floatValue { s.nozzleTemp = v }
            if let v = (p["target_nozzle"] as? NSNumber)?.floatValue { s.nozzleTarget = v }
            if let v = (p["temp_bed"] as? NSNumber)?.floatValue { s.bedTemp = v }
            if let v = (p["target_bed"] as? NSNumber)?.floatValue { s.bedTarget = v }
            if let spd = ModelBrowserHTTP.printerNumber(p["speed"]), spd > 0 {
                s.reportedSpeedPercent = spd
                s.speedModeReported = true
            }
        }
        if let j = status["job"] as? [String: Any] {
            if let p = (j["progress"] as? NSNumber)?.doubleValue { s.progress = min(100, max(0, p.wholeNumber)) }
            if let e = ModelBrowserHTTP.printerNumber(j["time_printing"]) { s.elapsedSec = max(0, e) }
            if let r = ModelBrowserHTTP.printerNumber(j["time_remaining"]) { s.remainingSec = max(0, r) }
        }
        if let f = job?["file"] as? [String: Any] {
            let fn = (f["display_name"] as? String) ?? (f["name"] as? String) ?? ""
            if !fn.isEmpty { s.filename = fn }
        }
        if s.state == .idle { s.progress = 0; s.elapsedSec = 0; s.remainingSec = nil }
        s.live = true
        return s
    }

    public static func probe(rawHost: String, credential: String) async throws -> DiscoveredPrinter {
        let (host, explicitPort) = LanPrinterClient.parseHostAndPort(rawHost)
        guard !host.isEmpty else { throw LanPrinterError.message(String(localized: "Enter a printer IP address or hostname.")) }
        let port = explicitPort ?? 80
        let base = MultiProtoUtil.baseURL(host: host, port: port)
        let infoRes = await authedRequest(method: "GET", base: base, path: "/api/v1/info", credential: credential)
        let stRes = await authedRequest(method: "GET", base: base, path: "/api/v1/status", credential: credential)
        let infoOk = infoRes.map { (200...299).contains($0.0) } ?? false
        let stOk = stRes.map { (200...299).contains($0.0) } ?? false
        guard infoOk || stOk else {
            throw LanPrinterError.message(String(localized: "Couldn't authenticate with PrusaLink at \(host):\(port). Check IP and password/API key."))
        }
        let info = infoRes.flatMap { try? JSONSerialization.jsonObject(with: $0.1) as? [String: Any] }
        let name = (info?["name"] as? String) ?? (info?["hostname"] as? String) ?? "PrusaLink (\(host))"
        let serial = (info?["serial"] as? String) ?? "prusalink:\(host):\(port)"
        return DiscoveredPrinter(
            id: serial,
            ip: host,
            port: port,
            serial: serial,
            model: (info?["name"] as? String) ?? "PrusaLink",
            name: name,
            lanMode: true,
            needsAccessCode: !credential.isEmpty,
            lanProtocol: .prusalink,
            apiKey: credential.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public static func uploadAndPrint(printer: ConnectedPrinter, gcodeURL: URL) async throws {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP.")) }
        let fileData = try Data(contentsOf: gcodeURL)
        guard !fileData.isEmpty else { throw LanPrinterError.message(String(localized: "Sliced G-code file is empty.")) }
        let base = MultiProtoUtil.baseURL(host: ip, port: printer.port)
        var storage = "usb"
        if let (sc, sd) = await authedRequest(method: "GET", base: base, path: "/api/v1/storage", credential: printer.apiKey),
           (200...299).contains(sc),
           let j = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
           let list = j["storage_list"] as? [[String: Any]]
        {
            for item in list where ((item["available"] as? Bool) ?? true) && !((item["read_only"] as? Bool) ?? false) {
                let p = ((item["path"] as? String) ?? (item["name"] as? String) ?? "usb").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !p.isEmpty { storage = p; break }
            }
        }
        let rawName = gcodeURL.lastPathComponent
        let ext = (rawName as NSString).pathExtension.isEmpty ? "gcode" : (rawName as NSString).pathExtension
        let safeName = rawName.count > 86 ? String(rawName.prefix(86 - ext.count - 1)) + "." + ext : rawName
        let encStorage = ModelBrowserHTTP.urlEncode(storage)
        let encName = ModelBrowserHTTP.urlEncode(safeName)
        let putPath = "/api/v1/files/\(encStorage)/\(encName)"
        guard let (code, _) = await authedRequest(
            method: "PUT",
            base: base,
            path: putPath,
            credential: printer.apiKey,
            body: fileData,
            extraHeaders: [
                "Content-Type": "application/octet-stream",
                "Print-After-Upload": "?1",
                "Overwrite": "?1",
            ]
        ) else {
            throw LanPrinterError.message(String(localized: "Couldn't reach PrusaLink at \(ip)."))
        }
        if code == 401 || code == 403 { throw LanPrinterError.message(String(localized: "PrusaLink rejected the password/API key.")) }
        guard (200...299).contains(code) else {
            throw LanPrinterError.message(String(localized: "PrusaLink upload failed (HTTP \(code))."))
        }
    }
}

// MARK: - 3. FlashForge LAN Monitor & Client

public final class FlashForgeLanMonitor: LanLiveMonitor, @unchecked Sendable {
    private let ip: String
    private let port: Int
    private let serial: String
    private let checkCode: String

    private let lock = NSLock()
    private var running = false
    private var pollTask: Task<Void, Never>?
    private var currentStatus = PrintStatus(state: .connecting)
    private var lastDetail: [String: Any]?
    private var camURL: String?
    private var isCreator5 = false

    public var onStatus: (@Sendable (PrintStatus) -> Void)?
    public var onFilament: (@Sendable (FilamentInfo) -> Void)?

    public var cameraNeedsArm: Bool { false }
    public var cameraWarmupMs: Int { 0 }
    public var cameraStreamURL: String {
        lock.withLock { camURL } ?? "http://\(ip):8080/?action=stream"
    }

    public init(ip: String, port: Int = 8898, serial: String, checkCode: String) {
        self.ip = ip
        self.port = port
        self.serial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        self.checkCode = checkCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func postJSON(host: String, port: Int, path: String, serial: String, checkCode: String, extra: [String: Any] = [:]) async -> [String: Any]? {
        guard let url = URL(string: "http://\(host):\(port)\(path)") else { return nil }
        var body: [String: Any] = ["serialNumber": serial, "checkCode": checkCode]
        for (k, v) in extra { body[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              (ModelBrowserHTTP.intValue(obj["code"]) ?? 0) == 0
        else { return nil }
        return obj
    }

    public func start() async -> Bool {
        shutdown()
        lock.withLock { running = true; currentStatus = PrintStatus(state: .connecting) }
        onStatus?(PrintStatus(state: .connecting))
        let ok = await pollOnce()
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, self.lock.withLock({ self.running }) else { break }
                _ = await self.pollOnce()
            }
        }
        lock.withLock { pollTask = task }
        return ok
    }

    private func pollOnce() async -> Bool {
        guard let root = await Self.postJSON(host: ip, port: port, path: "/detail", serial: serial, checkCode: checkCode),
              let detail = root["detail"] as? [String: Any]
        else {
            let st: PrintStatus = lock.withLock { currentStatus.live = false; return currentStatus }
            onStatus?(st)
            return false
        }
        if let rawCam = (detail["cameraStreamUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCam.isEmpty {
            let rewritten = LanPrinterClient.rewriteLoopbackCameraHost(rawCam, host: ip)
            lock.withLock { camURL = rewritten }
        }
        if let fil = Self.parseFilament(detail: detail) { onFilament?(fil) }
        let next: PrintStatus = lock.withLock {
            lastDetail = detail
            let pid = ModelBrowserHTTP.intValue(detail["pid"]) ?? 0
            let name = (detail["name"] as? String) ?? ""
            isCreator5 = pid == 0x28 || pid == 0x29 || name.localizedCaseInsensitiveContains("creator 5")
            let m = Self.mergeStatus(base: currentStatus, detail: detail)
            currentStatus = m
            return m
        }
        onStatus?(next)
        return true
    }

    private func sendControl(_ payload: [String: Any]) {
        guard let url = URL(string: "http://\(ip):\(port)/control"),
              let bodyData = try? JSONSerialization.data(withJSONObject: [
                  "serialNumber": serial,
                  "checkCode": checkCode,
                  "payload": payload,
              ])
        else { return }
        Task.detached(priority: .utility) {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    public func pausePrint() { sendControl(["cmd": "jobCtl_cmd", "args": ["jobID": "", "action": "pause"]]) }
    public func resumePrint() { sendControl(["cmd": "jobCtl_cmd", "args": ["jobID": "", "action": "continue"]]) }
    public func stopPrint() { sendControl(["cmd": "jobCtl_cmd", "args": ["jobID": "", "action": "cancel"]]) }

    public func setTemperature(extruder: Int?, bed: Int?) {
        guard extruder != nil || bed != nil else { return }
        let c5 = lock.withLock { isCreator5 }
        let args: [String: Any]
        if c5 {
            args = [
                "nozzles": [extruder.map { max(0, $0) } ?? -1, -1, -1, -1],
                "platform": bed.map { max(0, $0) } ?? -1,
                "chamber": -1,
            ]
        } else {
            args = [
                "rightNozzle": extruder.map { $0 <= 0 ? -100 : $0 } ?? -200,
                "leftNozzle": -200,
                "platform": bed.map { $0 <= 0 ? -100 : $0 } ?? -200,
                "chamber": -200,
            ]
        }
        sendControl(["cmd": "temperatureCtl_cmd", "args": args])
    }

    public func setFanSpeed(target: String, speed: Int) {
        let pct = min(100, max(0, speed * 100 / 255))
        let d = lock.withLock { lastDetail } ?? [:]
        let spd = ModelBrowserHTTP.intValue(d["printSpeedAdjust"]) ?? 100
        let z = (d["zAxisCompensation"] as? NSNumber)?.doubleValue ?? 0
        let cool = ModelBrowserHTTP.intValue(d["coolingFanSpeed"]) ?? 0
        let ch = ModelBrowserHTTP.intValue(d["chamberFanSpeed"]) ?? 0
        let args: [String: Any] = [
            "zAxisCompensation": z,
            "speed": spd,
            "chamberFan": (target == "box_fan" || target == "aux_fan") ? pct : ch,
            "coolingFan": target == "fan" ? pct : cool,
            "coolingLeftFan": 0,
        ]
        sendControl(["cmd": "printerCtl_cmd", "args": args])
    }

    public func setPrintSpeed(mode: Int, percent: Int?) {
        let presets = [50, 100, 150, 200]
        let pct = min(200, max(50, percent ?? presets[min(3, max(0, mode))]))
        let d = lock.withLock { lastDetail } ?? [:]
        let args: [String: Any] = [
            "zAxisCompensation": (d["zAxisCompensation"] as? NSNumber)?.doubleValue ?? 0,
            "speed": pct,
            "chamberFan": ModelBrowserHTTP.intValue(d["chamberFanSpeed"]) ?? 0,
            "coolingFan": ModelBrowserHTTP.intValue(d["coolingFanSpeed"]) ?? 0,
            "coolingLeftFan": 0,
        ]
        sendControl(["cmd": "printerCtl_cmd", "args": args])
    }

    public func setLight(on: Bool) {
        sendControl(["cmd": "lightControl_cmd", "args": ["status": on ? "open" : "close"]])
    }
    public func setCamera(enable _: Bool) {}
    public func armAutoResume() {}
    public func resetForNewPrint(filename: String, totalLayers: Int, estimatedSeconds: Int?) {
        let updated: PrintStatus = lock.withLock {
            currentStatus.state = .printing; currentStatus.filename = filename
            currentStatus.progress = 0; currentStatus.totalLayer = max(1, totalLayers)
            currentStatus.remainingSec = estimatedSeconds; currentStatus.live = true
            return currentStatus
        }
        onStatus?(updated)
    }
    public func shutdown() {
        let t = lock.withLock { () -> Task<Void, Never>? in running = false; let old = pollTask; pollTask = nil; return old }
        t?.cancel()
    }

    public static func parseFilament(detail: [String: Any]) -> FilamentInfo? {
        guard let matl = detail["matlStationInfo"] as? [String: Any],
              let slots = matl["slotInfos"] as? [[String: Any]]
        else { return nil }
        var trays: [LoadedTray] = []
        for (i, s) in slots.enumerated() {
            if let has = s["hasFilament"] as? Bool, !has { continue }
            let slotId = ModelBrowserHTTP.intValue(s["slotId"]) ?? (i + 1)
            let mat = (s["materialName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let type = (mat?.isEmpty == false) ? mat! : "PLA"
            let color = MultiProtoUtil.normalizeHexColor(s["materialColor"] as? String)
            trays.append(LoadedTray(trayId: max(0, slotId - 1), name: type, type: type, colorHex: color, canvasId: 0))
        }
        guard let first = trays.first else { return nil }
        return FilamentInfo(present: true, name: first.name, colorHex: first.colorHex, trays: trays)
    }

    public static func mergeStatus(base: PrintStatus, detail: [String: Any]) -> PrintStatus {
        var s = base
        let raw = (detail["status"] as? String)?.lowercased() ?? ""
        switch raw {
        case "printing", "building", "heating", "calibrating", "homing", "busy": s.state = .printing
        case "pausing": s.state = .pausing
        case "paused": s.state = .paused
        case "completed": s.state = .completed
        case "cancel", "cancelled": s.state = .stopped
        case "error": s.state = .error
        case "ready", "idle": s.state = .idle
        default: break
        }
        s.isLeveling = raw == "calibrating"
        if let p = (detail["printProgress"] as? NSNumber)?.doubleValue {
            s.progress = min(100, max(0, (p <= 1.0 ? p * 100 : p).wholeNumber))
        }
        if let nt = (detail["nozzleTemps"] as? [NSNumber])?.first?.floatValue { s.nozzleTemp = nt }
        else if let rt = (detail["rightTemp"] as? NSNumber)?.floatValue { s.nozzleTemp = rt }
        if let ntt = (detail["nozzleTargetTemps"] as? [NSNumber])?.first?.floatValue { s.nozzleTarget = ntt }
        else if let rtt = (detail["rightTargetTemp"] as? NSNumber)?.floatValue { s.nozzleTarget = rtt }
        if let bt = (detail["platTemp"] as? NSNumber)?.floatValue { s.bedTemp = bt }
        if let btt = (detail["platTargetTemp"] as? NSNumber)?.floatValue { s.bedTarget = btt }
        if let ct = (detail["chamberTemp"] as? NSNumber)?.floatValue, ct > -50 { s.chamberTemp = ct }
        if let fn = detail["printFileName"] as? String, !fn.isEmpty { s.filename = fn }
        if let l = ModelBrowserHTTP.intValue(detail["printLayer"]) { s.currentLayer = max(0, l) }
        if let tl = ModelBrowserHTTP.intValue(detail["targetPrintLayer"]) { s.totalLayer = max(0, tl) }
        if let dur = ModelBrowserHTTP.printerNumber(detail["printDuration"]) { s.elapsedSec = max(0, dur) }
        if let rem = ModelBrowserHTTP.printerNumber(detail["estimatedTime"]) { s.remainingSec = max(0, rem) }
        if let cf = ModelBrowserHTTP.printerNumber(detail["coolingFanSpeed"]) { s.partFanSpeed = min(255, max(0, cf * 255 / 100)) }
        if let bf = ModelBrowserHTTP.printerNumber(detail["chamberFanSpeed"]) { s.boxFanSpeed = min(255, max(0, bf * 255 / 100)) }
        if let ls = detail["lightStatus"] as? String { s.lightOn = ls.lowercased() == "open" }
        if let sp = ModelBrowserHTTP.intValue(detail["printSpeedAdjust"]), sp > 0 {
            s.reportedSpeedPercent = sp
            s.speedMode = sp <= 75 ? 0 : (sp <= 125 ? 1 : (sp <= 175 ? 2 : 3))
            s.speedModeReported = true
        }
        if s.state == .idle { s.progress = 0; s.elapsedSec = 0; s.remainingSec = nil }
        s.live = true
        return s
    }

    public static func probe(rawHost: String, serial: String, checkCode: String) async throws -> DiscoveredPrinter {
        let (host, explicitPort) = LanPrinterClient.parseHostAndPort(rawHost)
        guard !host.isEmpty else { throw LanPrinterError.message(String(localized: "Enter a printer IP address or hostname.")) }
        let sn = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = checkCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sn.isEmpty && !code.isEmpty else {
            throw LanPrinterError.message(String(localized: "FlashForge LAN requires both Serial Number and Check Code from the printer screen."))
        }
        let port = explicitPort ?? 8898
        guard let root = await postJSON(host: host, port: port, path: "/detail", serial: sn, checkCode: code),
              let detail = root["detail"] as? [String: Any]
        else {
            throw LanPrinterError.message(String(localized: "Couldn't connect to FlashForge at \(host):\(port). Check IP, Serial Number, and Check Code."))
        }
        let pid = ModelBrowserHTTP.intValue(detail["pid"]) ?? 0
        let name = (detail["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "FlashForge (\(host))"
        let model = pid == 0x28 ? "FlashForge Creator 5" : (pid == 0x29 ? "FlashForge Creator 5 Pro" : name)
        return DiscoveredPrinter(
            id: sn, ip: host, port: port, serial: sn, model: model, name: name,
            lanMode: true, needsAccessCode: true, lanProtocol: .flashforge, apiKey: code
        )
    }

    public static func uploadAndPrint(printer: ConnectedPrinter, gcodeURL: URL, slots: [PrintSlot], bedLeveling: Bool, timelapse: Bool = false) async throws {
        guard let ip = printer.ip, !ip.isEmpty, let sn = printer.serial, !sn.isEmpty else {
            throw LanPrinterError.message(String(localized: "Missing FlashForge IP or serial number."))
        }
        let port = printer.port == 80 ? 8898 : printer.port
        let fileData = try Data(contentsOf: gcodeURL)
        guard !fileData.isEmpty else { throw LanPrinterError.message(String(localized: "Sliced G-code file is empty.")) }

        let detail = (await postJSON(host: ip, port: port, path: "/detail", serial: sn, checkCode: printer.apiKey))?["detail"] as? [String: Any] ?? [:]
        let pid = ModelBrowserHTTP.intValue(detail["pid"]) ?? 0
        let isC5 = pid == 0x28 || pid == 0x29 || printer.model.localizedCaseInsensitiveContains("creator 5")
        let stt = (detail["status"] as? String)?.lowercased() ?? ""
        if stt == "completed" || stt == "cancel" || !isC5 {
            _ = await postJSON(host: ip, port: port, path: "/control", serial: sn, checkCode: printer.apiKey, extra: [
                "payload": ["cmd": "stateCtrl_cmd", "args": ["action": "setClearPlatform"]],
            ])
        }

        let safeName = gcodeURL.lastPathComponent.replacingOccurrences(of: " ", with: "_")
        let maps: [[String: Any]] = slots.prefix(4).compactMap { s in
            guard (0...3).contains(s.t), (0...3).contains(s.trayId) else { return nil }
            return ["toolId": s.t, "slotId": s.trayId + 1, "materialName": "PLA", "toolMaterialColor": "#FFFFFF", "slotMaterialColor": "#FFFFFF"]
        }

        let boundary = "SlicePilot-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"gcodeFile\"; filename=\"\(safeName)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        guard let url = URL(string: "http://\(ip):\(port)/uploadGcode") else { throw LanPrinterError.message(String(localized: "Invalid FlashForge URL.")) }
        var req = URLRequest(url: url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(sn, forHTTPHeaderField: "serialNumber")
        req.setValue(printer.apiKey, forHTTPHeaderField: "checkCode")
        req.setValue("\(fileData.count)", forHTTPHeaderField: "fileSize")
        req.setValue(isC5 ? "false" : "true", forHTTPHeaderField: "printNow")
        req.setValue(bedLeveling ? "true" : "false", forHTTPHeaderField: "levelingBeforePrint")
        req.setValue("false", forHTTPHeaderField: "flowCalibration")
        req.setValue(timelapse ? "true" : "false", forHTTPHeaderField: "timeLapseVideo")
        req.setValue(maps.isEmpty ? "false" : "true", forHTTPHeaderField: "useMatlStation")
        req.setValue("\(maps.count)", forHTTPHeaderField: "gcodeToolCnt")
        if !isC5 {
            req.setValue("false", forHTTPHeaderField: "firstLayerInspection")
            let mapData = (try? JSONSerialization.data(withJSONObject: maps)) ?? Data("[]".utf8)
            req.setValue(mapData.base64EncodedString(), forHTTPHeaderField: "materialMappings")
        }
        req.httpBody = body

        let (respData, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
        guard (200...299).contains(code), (ModelBrowserHTTP.intValue(j?["code"]) ?? 0) == 0 else {
            throw LanPrinterError.message(String(localized: "FlashForge upload failed (HTTP \(code))."))
        }
        if isC5 {
            var extra: [String: Any] = ["fileName": safeName, "levelingBeforePrint": bedLeveling, "flowCalibration": false, "timeLapseVideo": timelapse]
            if !maps.isEmpty { extra["materialMappings"] = maps }
            guard await postJSON(host: ip, port: port, path: "/printGcode", serial: sn, checkCode: printer.apiKey, extra: extra) != nil else {
                throw LanPrinterError.message(String(localized: "FlashForge Creator 5 rejected /printGcode."))
            }
        }
    }
}

// MARK: - 4. Creality OS WebSocket Monitor & Client

public final class CrealityLanMonitor: LanLiveMonitor, @unchecked Sendable {
    private let ip: String
    private let port: Int

    private let lock = NSLock()
    private var running = false
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var readTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var currentStatus = PrintStatus(state: .connecting)

    public var onStatus: (@Sendable (PrintStatus) -> Void)?
    public var onFilament: (@Sendable (FilamentInfo) -> Void)?

    public var cameraNeedsArm: Bool { false }
    public var cameraWarmupMs: Int { 0 }
    public var cameraStreamURL: String { "http://\(ip):8080/?action=stream" }

    /// What `webrtcSupport` said in the printer's first full report; nil until that arrives.
    private var cameraIsWebRTC: Bool?

    /// Whether the camera is WebRTC (SPARKX i7, K2) rather than MJPEG, waiting for the printer to say so.
    func awaitCameraIsWebRTC(timeout: Double) async -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while !Task.isCancelled && Date() < until {
            if let known = lock.withLock({ cameraIsWebRTC }) { return known }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return lock.withLock { cameraIsWebRTC } ?? false
    }

    public init(ip: String, port: Int = 9999) {
        self.ip = ip
        self.port = port
    }

    public func start() async -> Bool {
        shutdown()
        lock.withLock {
            running = true
            currentStatus = PrintStatus(state: .connecting)
        }
        onStatus?(PrintStatus(state: .connecting))
        // A printer that is off or still starting is picked up by the reader once it answers.
        let ok = await connect()

        let reader = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self, let sock = self.lock.withLock({ self.wsTask }) else { break }
                do {
                    let msg = try await sock.receive()
                    let text: String
                    switch msg {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                    @unknown default: continue
                    }
                    self.handleMessage(text)
                } catch {
                    guard await self.reconnect() else { break }
                }
            }
        }
        let poller = Task.detached(priority: .utility) { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.lock.withLock({ self.running }) else { break }
                self.sendJSON(["method": "get", "params": ["ReqPrinterPara": 1]])
                if tick % 4 == 0 { self.sendJSON(["method": "get", "params": ["boxsInfo": 1]]) }
                if self.lock.withLock({ self.currentStatus.state.isInProgress }) && tick % 2 == 0 {
                    self.sendJSON(["method": "get", "params": ["reqPrintObjects": 1]])
                }
                tick += 1
            }
        }
        lock.withLock { readTask = reader; pollTask = poller }
        return ok
    }

    /// Opens the socket and asks for everything. The reader and the poller use whichever socket is current.
    private func connect() async -> Bool {
        guard let url = URL(string: "ws://\(ip):\(port)/") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("wsslicer", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        let sess = URLSession(configuration: cfg)
        let ws = sess.webSocketTask(with: req)
        let (wanted, old) = lock.withLock { () -> (Bool, URLSession?) in
            guard running else { return (false, sess) }
            let old = session
            session = sess
            wsTask = ws
            return (true, old)
        }
        old?.invalidateAndCancel()
        guard wanted else { return false }
        ws.resume()

        do {
            try await sendJSONAsync(["method": "get", "params": ["ReqPrinterPara": 1]])
            try? await sendJSONAsync(["method": "get", "params": ["boxsInfo": 1]])
            return true
        } catch {
            return false
        }
    }

    /// The connection dropped: what is on screen is old now, and it is tried again until it is back or
    /// [shutdown] cancels the reader (`scheduleReconnect` in LanPrintMonitorCreality.kt).
    private func reconnect() async -> Bool {
        if Task.isCancelled { return false }
        let stale = lock.withLock { () -> PrintStatus? in
            guard running else { return nil }
            currentStatus.live = false
            return currentStatus
        }
        guard let stale else { return false }
        onStatus?(stale)
        var waits: [Double] = [2, 4, 8, 15]
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(waits.count > 1 ? waits.removeFirst() : waits[0]))
            if Task.isCancelled { return false }
            if await connect() { return true }
        }
        return false
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        if ((j["ModeCode"] as? String)?.lowercased() == "heart_beat") || ((j["mode"] as? String)?.lowercased() == "heart_beat") {
            Task.detached(priority: .utility) { [weak self] in
                try? await self?.lock.withLock({ self?.wsTask })?.send(.string("ok"))
            }
            return
        }
        if let fil = Self.parseCfsFilament(j) { onFilament?(fil) }
        let next: PrintStatus = lock.withLock {
            let m = Self.mergeStatus(base: currentStatus, json: j)
            currentStatus = m
            if let support = j["webrtcSupport"] as? Int {
                cameraIsWebRTC = support == 1
            } else if cameraIsWebRTC == nil && j["model"] != nil {
                cameraIsWebRTC = false
            }
            return m
        }
        onStatus?(next)
    }

    private func sendJSONAsync(_ obj: [String: Any]) async throws {
        guard let ws = lock.withLock({ wsTask }),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8)
        else { return }
        try await ws.send(.string(s))
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: d, encoding: .utf8)
        else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let ws = self?.lock.withLock({ self?.wsTask }) else { return }
            try? await ws.send(.string(text))
        }
    }

    public func pausePrint() { sendJSON(["method": "set", "params": ["pause": 1]]) }
    public func resumePrint() { sendJSON(["method": "set", "params": ["pause": 0]]) }
    public func stopPrint() { sendJSON(["method": "set", "params": ["stop": 1]]) }
    public func setTemperature(extruder: Int?, bed: Int?) {
        var params: [String: Any] = [:]
        if let extruder { params["nozzleTempControl"] = max(0, extruder) }
        if let bed { params["bedTempControl"] = ["num": 0, "val": max(0, bed)] }
        if !params.isEmpty { sendJSON(["method": "set", "params": params]) }
    }
    public func setFanSpeed(target: String, speed: Int) {
        let p: Int
        switch target {
        case "fan": p = 0
        case "box_fan": p = 1
        case "aux_fan": p = 2
        default: return
        }
        sendJSON(["method": "set", "params": ["gcodeCmd": "M106 P\(p) S\(min(255, max(0, speed)))"]])
    }
    public func setPrintSpeed(mode: Int, percent: Int?) {
        let presets = [50, 100, 150, 200]
        let pct = min(200, max(50, percent ?? presets[min(3, max(0, mode))]))
        sendJSON(["method": "set", "params": ["setFeedratePct": pct]])
    }
    public func setLight(on: Bool) { sendJSON(["method": "set", "params": ["lightSw": on ? 1 : 0]]) }
    public func excludeObject(_ name: String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        sendJSON(["method": "set", "params": ["excludeObjects": [t]]])
    }
    public func setCamera(enable _: Bool) {}
    public func armAutoResume() {}
    public func resetForNewPrint(filename: String, totalLayers: Int, estimatedSeconds: Int?) {
        let updated: PrintStatus = lock.withLock {
            currentStatus.state = .printing; currentStatus.filename = filename
            currentStatus.progress = 0; currentStatus.totalLayer = max(1, totalLayers)
            currentStatus.remainingSec = estimatedSeconds; currentStatus.live = true
            return currentStatus
        }
        onStatus?(updated)
    }
    public func shutdown() {
        let (r, p, ws, sess) = lock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?) in
            running = false
            let out = (readTask, pollTask, wsTask, session)
            readTask = nil; pollTask = nil; wsTask = nil; session = nil
            return out
        }
        r?.cancel(); p?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        sess?.invalidateAndCancel()
    }

    /// A spool as the printer lists it. Box 0 is the holder on the printer itself, 1 and up are filament units.
    struct Spool: Equatable {
        let box: Int, slot: Int, type: String, color: String, loaded: Bool
    }

    /// The spools in a `boxsInfo` report: `{"materialBoxs":[{"id":1,"state":1,"materials":[...]}]}`.
    /// Nil when [j] has none. Older code expected a bare list of boxes, so that still works.
    static func parseSpools(_ j: [String: Any]) -> [Spool]? {
        let info = j["boxsInfo"]
        guard let boxes = (info as? [String: Any])?["materialBoxs"] as? [[String: Any]] ?? info as? [[String: Any]] else { return nil }
        var spools: [Spool] = []
        for (i, box) in boxes.enumerated() {
            let id = ModelBrowserHTTP.intValue(box["id"]) ?? ModelBrowserHTTP.intValue(box["boxId"]) ?? (i + 1)
            // A unit that is not plugged in keeps its old spools. The holder has no such flag to trust.
            if id > 0, ModelBrowserHTTP.intValue(box["state"]) == 0 { continue }
            let materials = (box["materials"] as? [[String: Any]]) ?? (box["slots"] as? [[String: Any]]) ?? []
            for (idx, m) in materials.enumerated() {
                var type = (m["type"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if type.isEmpty { type = (m["material"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
                let color = (m["color"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let loaded = ModelBrowserHTTP.intValue(m["state"]) != 0 && !(type.isEmpty && color.isEmpty)
                spools.append(Spool(box: id, slot: ModelBrowserHTTP.intValue(m["id"]) ?? idx, type: type, color: color, loaded: loaded))
            }
        }
        return spools
    }

    /// Creality writes a colour with a digit in front: `#0ff8800`.
    static func spoolColor(_ raw: String) -> String? {
        let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        return MultiProtoUtil.normalizeHexColor(hex.count == 7 ? String(hex.dropFirst()) : hex)
    }

    public static func parseCfsFilament(_ j: [String: Any]) -> FilamentInfo? {
        guard let loaded = parseSpools(j)?.filter(\.loaded) else { return nil }
        // With a filament unit connected, prints come from the unit and not from the holder.
        let units = loaded.filter { $0.box > 0 }
        let trays = (units.isEmpty ? loaded : units).map { spool -> LoadedTray in
            let type = spool.type.isEmpty ? "PLA" : spool.type
            return LoadedTray(trayId: spool.slot, name: type, type: type, colorHex: spoolColor(spool.color), canvasId: max(0, spool.box - 1))
        }
        guard let first = trays.first else { return nil }
        return FilamentInfo(present: true, name: first.name, colorHex: first.colorHex, trays: trays)
    }

    /// What starts the uploaded file at [path]. [spools] is what the printer has now, nil when it didn't say.
    /// Only a filament unit is told which spool is which; without one the holder's spool prints.
    static func startCommands(path: String, slots: [PrintSlot], spools: [Spool]?, bedLeveling: Bool) -> [[String: Any]] {
        // What Creality calls the self test before a print.
        let selfTest = bedLeveling ? 1 : 0
        let units = (spools ?? []).filter { $0.box > 0 }
        let chosen = slots.map { s in (s, units.first { $0.box == s.canvasId + 1 && $0.slot == s.trayId }) }
        let fromUnit = slots.count > 1 ? !units.isEmpty : chosen.first?.1?.loaded == true
        guard fromUnit else { return [["opGcodeFile": "printprt:\(path)", "enableSelfTest": selfTest]] }
        let list = chosen.map { s, spool -> [String: Any] in
            [
                // The tool in the file, not the spool: T1A is T0, T1B is T1.
                "id": "T\(s.t / 4 + 1)\(["A", "B", "C", "D"][s.t % 4])",
                "type": spool.flatMap { $0.type.isEmpty ? nil : $0.type } ?? "PLA",
                "color": spool.flatMap { $0.color.isEmpty ? nil : $0.color } ?? "#0ffffff",
                "boxId": s.canvasId + 1,
                "materialId": s.trayId,
            ]
        }
        return [
            ["colorMatch": ["path": path, "list": list] as [String: Any]],
            ["multiColorPrint": ["gcode": path, "enableSelfTest": selfTest] as [String: Any]],
        ]
    }

    /// Asks a printer that was just connected to for its spools; nil when it doesn't say within 3 seconds.
    private static func askForSpools(_ ws: URLSessionWebSocketTask) async -> [Spool]? {
        guard (try? await ws.send(.string(#"{"method":"get","params":{"boxsInfo":1}}"#))) != nil else { return nil }
        return await withTaskGroup(of: [Spool]?.self) { group in
            group.addTask {
                while !Task.isCancelled, let message = try? await ws.receive() {
                    guard case let .string(text) = message,
                          let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                    else { continue }
                    if let spools = parseSpools(j) { return spools }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    public static func mergeStatus(base: PrintStatus, json: [String: Any]) -> PrintStatus {
        var s = base
        func fVal(_ k: String) -> Float? {
            if let n = json[k] as? NSNumber { return n.floatValue }
            if let str = json[k] as? String { return Float(str) }
            return nil
        }
        if let st = ModelBrowserHTTP.intValue(json["state"]) {
            switch st {
            case 1: s.state = .printing
            case 5: s.state = .paused
            case 2: s.state = .completed
            case 4: s.state = .stopped
            case 3: s.state = .error
            case 0: s.state = .idle
            // Creality OS (SPARKX, Hi, K2, K3) also says what it is on its way to.
            case 6: s.state = .pausing
            case 7: s.state = .stopping
            case 8: s.state = .resuming
            case 9: s.state = .printing
            default: break
            }
        }
        if let v = fVal("nozzleTemp") { s.nozzleTemp = v }
        if let v = fVal("targetNozzleTemp") { s.nozzleTarget = v }
        if let v = fVal("bedTemp0") { s.bedTemp = v }
        if let v = fVal("targetBedTemp0") { s.bedTarget = v }
        if let v = fVal("boxTemp") { s.chamberTemp = v }
        if let p = ModelBrowserHTTP.intValue(json["printProgress"]) { s.progress = min(100, max(0, p)) }
        if let l = ModelBrowserHTTP.intValue(json["layer"]) { s.currentLayer = max(0, l) }
        if let tl = ModelBrowserHTTP.intValue(json["TotalLayer"]) { s.totalLayer = max(0, tl) }
        // The i7 counts a layer twice when it was paused at its start.
        if s.totalLayer > 0 { s.currentLayer = min(s.currentLayer, s.totalLayer) }
        if let e = ModelBrowserHTTP.printerNumber(json["printJobTime"]) { s.elapsedSec = max(0, e) }
        if let r = ModelBrowserHTTP.printerNumber(json["printLeftTime"]) { s.remainingSec = max(0, r) }
        if let fn = json["printFileName"] as? String, !fn.isEmpty { s.filename = (fn as NSString).lastPathComponent }
        if let f = ModelBrowserHTTP.printerNumber(json["modelFanPct"]) { s.partFanSpeed = min(255, max(0, f * 255 / 100)) }
        if let f = ModelBrowserHTTP.printerNumber(json["caseFanPct"]) { s.boxFanSpeed = min(255, max(0, f * 255 / 100)) }
        if let f = ModelBrowserHTTP.printerNumber(json["auxiliaryFanPct"]) { s.auxFanSpeed = min(255, max(0, f * 255 / 100)) }
        if let sw = ModelBrowserHTTP.intValue(json["lightSw"]) { s.lightOn = sw != 0 }
        if let sp = ModelBrowserHTTP.intValue(json["curFeedratePct"]), sp > 0 {
            s.reportedSpeedPercent = sp
            s.speedMode = sp <= 75 ? 0 : (sp <= 125 ? 1 : (sp <= 175 ? 2 : 3))
            s.speedModeReported = true
        }
        if s.state == .idle { s.progress = 0; s.elapsedSec = 0; s.remainingSec = nil }
        s.live = true
        return s
    }

    public static func probe(rawHost: String) async throws -> DiscoveredPrinter {
        let (host, explicitPort) = LanPrinterClient.parseHostAndPort(rawHost)
        guard !host.isEmpty else { throw LanPrinterError.message(String(localized: "Enter a printer IP address or hostname.")) }
        let port = explicitPort ?? 9999
        guard let url = URL(string: "ws://\(host):\(port)/") else { throw LanPrinterError.message(String(localized: "Invalid Creality URL.")) }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("wsslicer", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let sess = URLSession(configuration: .ephemeral)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil); sess.invalidateAndCancel() }
        do {
            try await ws.send(.string(#"{"method":"get","params":{"ReqPrinterPara":1}}"#))
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                let msg = try await ws.receive()
                let text: String
                switch msg {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                @unknown default: continue
                }
                guard let d = text.data(using: .utf8),
                      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                else { continue }
                if (j["ModeCode"] as? String)?.lowercased() == "heart_beat" {
                    try? await ws.send(.string("ok"))
                    continue
                }
                if j["state"] != nil || j["nozzleTemp"] != nil || j["model"] != nil {
                    let model = PrinterProfileMatcher.crealityModelName(
                        (j["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Creality OS"
                    )
                    let name = (j["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "\(model) (\(host))"
                    return DiscoveredPrinter(
                        id: "creality:\(host):\(port)", ip: host, port: port, serial: "creality:\(host):\(port)",
                        model: model.isEmpty ? "Creality OS" : model, name: name.isEmpty ? "Creality (\(host))" : name,
                        lanMode: true, needsAccessCode: false, lanProtocol: .crealityWs
                    )
                }
            }
        } catch {}
        throw LanPrinterError.message(String(localized: "No Creality OS printer answered on ws://\(host):\(port)."))
    }

    public static func uploadAndPrint(
        printer: ConnectedPrinter, gcodeURL: URL, slots: [PrintSlot] = [], bedLeveling: Bool = false, timelapse: Bool = false
    ) async throws {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP.")) }
        let fileData = try Data(contentsOf: gcodeURL)
        guard !fileData.isEmpty else { throw LanPrinterError.message(String(localized: "Sliced G-code file is empty.")) }
        let fname = gcodeURL.lastPathComponent.replacingOccurrences(of: " ", with: "_")
        let enc = ModelBrowserHTTP.urlEncode(fname)
        func uploadTo(_ uStr: String) async throws -> (Int, String) {
            guard let url = URL(string: uStr) else { throw LanPrinterError.message(String(localized: "Invalid Creality upload URL.")) }
            let boundary = "SlicePilot-\(UUID().uuidString)"
            var body = Data()
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fname)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(fileData)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            var req = URLRequest(url: url, timeoutInterval: 180)
            req.httpMethod = "POST"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let (d, r) = try await URLSession.shared.data(for: req)
            return ((r as? HTTPURLResponse)?.statusCode ?? 0, String(data: d, encoding: .utf8) ?? "")
        }
        var (code, text) = try await uploadTo("http://\(ip)/upload/\(enc)")
        if code == 404 { (code, text) = try await uploadTo("http://\(ip)/upload") }
        guard code == 200 && text.lowercased().contains("ok") else {
            throw LanPrinterError.message(String(localized: "Creality upload failed (HTTP \(code))."))
        }
        let dir = defaultGcodeDir(model: printer.model)
        let wsPort = printer.port == 80 ? 9999 : printer.port
        guard let wsURL = URL(string: "ws://\(ip):\(wsPort)/") else { return }
        var req = URLRequest(url: wsURL, timeoutInterval: 8)
        req.setValue("wsslicer", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let sess = URLSession(configuration: .ephemeral)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil); sess.invalidateAndCancel() }
        let tlObj: [String: Any] = ["method": "set", "params": ["videoElapse": timelapse ? 1 : 0]]
        if let d = try? JSONSerialization.data(withJSONObject: tlObj), let s = String(data: d, encoding: .utf8) {
            try? await ws.send(.string(s))
        }
        let spools = slots.isEmpty ? nil : await askForSpools(ws)
        for params in startCommands(path: "\(dir)/\(fname)", slots: slots, spools: spools, bedLeveling: bedLeveling) {
            let d = try JSONSerialization.data(withJSONObject: ["method": "set", "params": params])
            try await ws.send(.string(String(decoding: d, as: UTF8.self)))
        }
        try? await Task.sleep(for: .milliseconds(400))
    }

    /// Where the printer keeps uploaded G-code; a print started from the wrong folder never starts.
    /// The K1, Ender and CR lines and the K2 SE use `/usr/data`, everything newer `/mnt/UDISK`
    /// (OrcaSlicer's `stores_gcode_in_usr_data`).
    static func defaultGcodeDir(model: String) -> String {
        let m = PrinterProfileMatcher.crealityModelName(model).uppercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let onUdisk = (m.contains("K2") && !m.contains("SE"))
            || m.contains("HI") || m.contains("K3") || m.contains("SPARKX") || m == "I7"
            || m.range(of: "^F[0-9]{3}$", options: .regularExpression) != nil
        return onUdisk ? "/mnt/UDISK/printer_data/gcodes" : "/usr/data/printer_data/gcodes"
    }

    /// Queries Creality OS time-lapse video list via WebSocket `reqElapseVideoList`.
    public static func listVideosRaw(printer: ConnectedPrinter) async throws -> Any {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP.")) }
        let wsPort = printer.port == 80 ? 9999 : printer.port
        guard let wsURL = URL(string: "ws://\(ip):\(wsPort)/") else { throw LanPrinterError.message(String(localized: "Invalid Creality WebSocket URL.")) }
        var req = URLRequest(url: wsURL, timeoutInterval: 8)
        req.setValue("wsslicer", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let sess = URLSession(configuration: .ephemeral)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil); sess.invalidateAndCancel() }
        let query: [String: Any] = ["method": "get", "params": ["reqElapseVideoList": 1]]
        if let d = try? JSONSerialization.data(withJSONObject: query), let s = String(data: d, encoding: .utf8) {
            try await ws.send(.string(s))
        }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let remaining = max(0.2, deadline.timeIntervalSinceNow)
            let msg = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
                group.addTask { try await ws.receive() }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(Int(remaining * 1000)))
                    throw URLError(.timedOut)
                }
                guard let first = try await group.next() else { throw URLError(.timedOut) }
                group.cancelAll()
                return first
            }
            let text: String
            switch msg {
            case .string(let s): text = s
            case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
            @unknown default: continue
            }
            guard let raw = text.data(using: .utf8),
                  let j = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
            else { continue }
            if let v = j["elapseVideoList"]
                ?? (j["params"] as? [String: Any])?["elapseVideoList"]
                ?? (j["result"] as? [String: Any])?["elapseVideoList"]
            {
                return v
            }
        }
        throw LanPrinterError.message(String(localized: "Printer did not respond."))
    }

    /// Deletes a Creality OS time-lapse video via WebSocket `delElapseVideo`.
    public static func deleteVideo(printer: ConnectedPrinter, filename: String) async throws {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP.")) }
        let wsPort = printer.port == 80 ? 9999 : printer.port
        guard let wsURL = URL(string: "ws://\(ip):\(wsPort)/") else { throw LanPrinterError.message(String(localized: "Invalid Creality WebSocket URL.")) }
        var req = URLRequest(url: wsURL, timeoutInterval: 8)
        req.setValue("wsslicer", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let sess = URLSession(configuration: .ephemeral)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil); sess.invalidateAndCancel() }
        let del: [String: Any] = ["method": "set", "params": ["delElapseVideo": filename]]
        if let d = try? JSONSerialization.data(withJSONObject: del), let s = String(data: d, encoding: .utf8) {
            try await ws.send(.string(s))
        }
        try? await Task.sleep(for: .milliseconds(400))
    }
}

// MARK: - 5. Bambu Lab LAN Monitor & Client

public final class BambuLanMonitor: LanLiveMonitor, @unchecked Sendable {
    private let ip: String
    private let port: UInt16
    private var serial: String
    private let accessCode: String

    private let lock = NSLock()
    private var running = false
    /// Goes up with every `start()` and `shutdown()`, so that what an older connection reports late is ignored.
    private var generation = 0
    private var client: MqttWireClient?
    private var pollTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var codeRejected = false
    private var currentStatus = PrintStatus(state: .connecting)
    private var seq = 1

    public var onStatus: (@Sendable (PrintStatus) -> Void)?
    public var onFilament: (@Sendable (FilamentInfo) -> Void)?

    public var cameraNeedsArm: Bool { false }
    public var cameraWarmupMs: Int { 0 }
    public var cameraStreamURL: String { "bambu6000://\(ip):6000" }
    public var cameraApiKey: String { accessCode }

    public init(ip: String, serial: String, accessCode: String, mqttPort: UInt16 = 8883) {
        self.ip = ip
        self.serial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessCode = accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = mqttPort
    }

    /// The printer refused the access code, so it is not asked again.
    public var accessCodeRejected: Bool { lock.withLock { codeRejected } }

    /// A printer that is off, restarting or out of reach is tried again until `shutdown()` (`scheduleReconnect`
    /// in LanPrintMonitorBambu.kt).
    public func start() async -> Bool {
        shutdown()
        let gen = lock.withLock {
            running = true
            codeRejected = false
            currentStatus = PrintStatus(state: .connecting)
            return generation
        }
        onStatus?(PrintStatus(state: .connecting))
        let ok = await connectOnce(gen: gen)
        if !ok { scheduleReconnect(gen: gen) }
        return ok
    }

    private func isCurrent(_ gen: Int) -> Bool { lock.withLock { running && generation == gen } }

    private func connectOnce(gen: Int) async -> Bool {
        let mqtt = MqttWireClient(
            endpoint: .tls(host: ip, port: port),
            version: .v311,
            clientId: "slicepilot-bb-\(Int.random(in: 100_000...999_999))",
            username: "bblp",
            password: accessCode,
            keepAlive: 30
        )
        mqtt.onMessage = { [weak self] msg in
            guard let self, self.isCurrent(gen) else { return }
            self.handleReport(msg.text)
        }
        mqtt.onDisconnect = { [weak self, weak mqtt] _ in self?.connectionLost(mqtt) }
        let wanted = lock.withLock { () -> Bool in
            guard running, generation == gen else { return false }
            client = mqtt
            return true
        }
        guard wanted else { return false }

        do {
            try await mqtt.connect(timeoutSeconds: 10)
            let sn: String = lock.withLock {
                if serial.isEmpty, let cn = mqtt.peerCommonName, !cn.isEmpty { serial = cn }
                return serial
            }
            guard !sn.isEmpty else { throw MqttClientError.protocolError("no serial number") }
            try await mqtt.subscribe(topics: ["device/\(sn)/report"], timeoutSeconds: 8)
        } catch {
            mqtt.disconnect()
            lock.withLock {
                if client === mqtt { client = nil }
                if (error as? MqttClientError)?.isAuthFailure == true { codeRejected = true }
            }
            return false
        }
        // It may have dropped again already, or the printer is no longer wanted.
        guard lock.withLock({ client === mqtt }) else { mqtt.disconnect(); return false }
        sendPushAll()
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, !Task.isCancelled, self.isCurrent(gen) else { break }
                self.sendPushAll()
            }
        }
        let old = lock.withLock { () -> Task<Void, Never>? in let old = pollTask; pollTask = task; return old }
        old?.cancel()
        return true
    }

    private func connectionLost(_ mqtt: MqttWireClient?) {
        let lost = lock.withLock { () -> (PrintStatus, Int)? in
            guard running, let mqtt, client === mqtt else { return nil }
            client = nil
            currentStatus.live = false
            return (currentStatus, generation)
        }
        guard let (stale, gen) = lost else { return }
        onStatus?(stale)
        scheduleReconnect(gen: gen)
    }

    private func scheduleReconnect(gen: Int) {
        lock.withLock {
            guard running, generation == gen, !codeRejected, reconnectTask == nil else { return }
            reconnectTask = Task.detached(priority: .utility) { [weak self] in
                var waits: [Double] = [3, 6, 12, 20]
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(waits.count > 1 ? waits.removeFirst() : waits[0]))
                    guard let self, self.isCurrent(gen) else { return }
                    _ = await self.connectOnce(gen: gen)
                    let done = self.lock.withLock { () -> Bool in
                        guard self.generation == gen else { return true }
                        guard self.client != nil || self.codeRejected else { return false }
                        self.reconnectTask = nil
                        return true
                    }
                    if done { return }
                }
            }
        }
    }

    private func handleReport(_ raw: String) {
        guard let d = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let pr = root["print"] as? [String: Any]
        else { return }
        if let fil = Self.parseAmsFilament(pr) { onFilament?(fil) }
        let next: PrintStatus = lock.withLock {
            let m = Self.mergeStatus(base: currentStatus, pr: pr)
            currentStatus = m
            return m
        }
        onStatus?(next)
    }

    private func publishRequest(_ obj: [String: Any]) {
        let (c, sn) = lock.withLock { (client, serial) }
        guard let c, !sn.isEmpty, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        Task.detached(priority: .utility) {
            try? await c.publish(topic: "device/\(sn)/request", payload: data)
        }
    }

    private func nextSeq() -> String {
        lock.withLock { seq += 1; return "\(seq)" }
    }

    private func sendPushAll() {
        publishRequest(["pushing": ["sequence_id": nextSeq(), "command": "pushall", "version": 1, "push_target": 1]])
    }

    public func pausePrint() { publishRequest(["print": ["sequence_id": nextSeq(), "command": "pause", "param": ""]]) }
    public func resumePrint() { publishRequest(["print": ["sequence_id": nextSeq(), "command": "resume", "param": ""]]) }
    public func stopPrint() { publishRequest(["print": ["sequence_id": nextSeq(), "command": "stop", "param": ""]]) }
    public func setTemperature(extruder: Int?, bed: Int?) {
        var lines: [String] = []
        if let extruder { lines.append("M104 S\(max(0, extruder))") }
        if let bed { lines.append("M140 S\(max(0, bed))") }
        guard !lines.isEmpty else { return }
        publishRequest(["print": ["sequence_id": nextSeq(), "command": "gcode_line", "param": lines.joined(separator: "\n") + "\n"]])
    }
    public func setFanSpeed(target: String, speed: Int) {
        let p = target == "fan" ? 1 : (target == "aux_fan" ? 2 : (target == "box_fan" ? 3 : 0))
        guard p > 0 else { return }
        publishRequest(["print": ["sequence_id": nextSeq(), "command": "gcode_line", "param": "M106 P\(p) S\(min(255, max(0, speed)))\n"]])
    }
    public func setPrintSpeed(mode: Int, percent: Int?) {
        let lvl: Int
        if let p = percent {
            lvl = p <= 75 ? 1 : (p <= 112 ? 2 : (p <= 145 ? 3 : 4))
        } else {
            lvl = min(4, max(1, mode + 1))
        }
        publishRequest(["print": ["sequence_id": nextSeq(), "command": "print_speed", "param": "\(lvl)"]])
    }
    public func setLight(on: Bool) {
        publishRequest(["system": [
            "sequence_id": nextSeq(), "command": "ledctrl", "led_node": "chamber_light",
            "led_mode": on ? "on" : "off", "led_on_time": 500, "led_off_time": 500, "loop_times": 0, "interval_time": 0,
        ]])
    }
    public func setCamera(enable _: Bool) {}
    public func armAutoResume() {}
    public func resetForNewPrint(filename: String, totalLayers: Int, estimatedSeconds: Int?) {
        let updated: PrintStatus = lock.withLock {
            currentStatus.state = .printing; currentStatus.filename = filename
            currentStatus.progress = 0; currentStatus.totalLayer = max(1, totalLayers)
            currentStatus.remainingSec = estimatedSeconds; currentStatus.live = true
            return currentStatus
        }
        onStatus?(updated)
    }
    public func shutdown() {
        let (tasks, c) = lock.withLock { () -> ([Task<Void, Never>?], MqttWireClient?) in
            running = false
            generation += 1
            let out = ([pollTask, reconnectTask], client)
            pollTask = nil; reconnectTask = nil; client = nil
            return out
        }
        tasks.forEach { $0?.cancel() }
        c?.disconnect()
    }

    public static func parseAmsFilament(_ pr: [String: Any]) -> FilamentInfo? {
        var trays: [LoadedTray] = []
        if let units = (pr["ams"] as? [String: Any])?["ams"] as? [[String: Any]] {
            for (i, u) in units.enumerated() {
                let amsId = ModelBrowserHTTP.intValue(u["id"]) ?? i
                for (j, t) in ((u["tray"] as? [[String: Any]]) ?? []).enumerated() {
                    let type = (t["tray_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let sub = (t["tray_sub_brands"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let rawColor = (t["tray_color"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if type.isEmpty && rawColor.isEmpty { continue }
                    let colorHex = rawColor.count >= 6 ? "#\(rawColor.prefix(6))" : nil
                    let mat = type.isEmpty ? "PLA" : type
                    trays.append(LoadedTray(trayId: ModelBrowserHTTP.intValue(t["id"]) ?? j, name: sub.isEmpty ? mat : sub, type: mat, colorHex: colorHex, canvasId: amsId))
                }
            }
        }
        if trays.isEmpty, let vt = pr["vt_tray"] as? [String: Any] {
            let type = (vt["tray_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawColor = (vt["tray_color"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !type.isEmpty || !rawColor.isEmpty {
                let colorHex = rawColor.count >= 6 ? "#\(rawColor.prefix(6))" : nil
                let mat = type.isEmpty ? "PLA" : type
                trays.append(LoadedTray(trayId: 0, name: mat, type: mat, colorHex: colorHex, canvasId: 0))
            }
        }
        guard let first = trays.first else { return nil }
        return FilamentInfo(present: true, name: first.name, colorHex: first.colorHex, trays: trays)
    }

    /// Decode Bambu Lab firmware Authorization Control from MQTT `print.fun` (bit 29 = `0x20000000`).
    ///
    /// - bit 29 == `1` -> Authorization Control active (Developer Mode OFF; cloud commands require Bambu signing).
    /// - bit 29 == `0` -> Developer Mode ON (unsigned commands accepted).
    /// Returns `nil` when absent or malformed so partial delta pushes preserve the last known state.
    public static func parseAuthorizationControl(_ rawFun: Any?) -> Bool? {
        if let n = rawFun as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return (n.uint64Value & 0x2000_0000) != 0
        }
        guard let raw = rawFun as? String else { return nil }
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("0x") || clean.hasPrefix("0X") {
            clean.removeFirst(2)
        }
        guard !clean.isEmpty, clean.allSatisfy(\.isHexDigit) else { return nil }
        let lowHex = clean.count > 8 ? String(clean.suffix(8)) : clean
        guard let low = UInt64(lowHex, radix: 16) else { return nil }
        return (low & 0x2000_0000) != 0
    }

    public static func mergeStatus(base: PrintStatus, pr: [String: Any]) -> PrintStatus {
        var s = base
        switch (pr["gcode_state"] as? String)?.uppercased() ?? "" {
        case "RUNNING", "PREPARE", "SLICING": s.state = .printing
        case "PAUSE": s.state = .paused
        case "FINISH": s.state = .completed
        case "FAILED": s.state = .error
        case "IDLE": s.state = .idle
        default: break
        }
        if let v = (pr["nozzle_temper"] as? NSNumber)?.floatValue { s.nozzleTemp = v }
        if let v = (pr["nozzle_target_temper"] as? NSNumber)?.floatValue { s.nozzleTarget = v }
        if let v = (pr["bed_temper"] as? NSNumber)?.floatValue { s.bedTemp = v }
        if let v = (pr["bed_target_temper"] as? NSNumber)?.floatValue { s.bedTarget = v }
        if let v = (pr["chamber_temper"] as? NSNumber)?.floatValue { s.chamberTemp = v }
        if let p = ModelBrowserHTTP.intValue(pr["mc_percent"]) { s.progress = min(100, max(0, p)) }
        if let l = ModelBrowserHTTP.intValue(pr["layer_num"]) { s.currentLayer = max(0, l) }
        if let tl = ModelBrowserHTTP.intValue(pr["total_layer_num"]) { s.totalLayer = max(0, tl) }
        if let rem = ModelBrowserHTTP.printerNumber(pr["mc_remaining_time"]) { s.remainingSec = max(0, rem * 60) }
        if let fn = ((pr["subtask_name"] as? String) ?? (pr["gcode_file"] as? String)), !fn.isEmpty {
            s.filename = (fn as NSString).lastPathComponent
        }
        func fan15(_ v: Any?) -> Int? { ModelBrowserHTTP.intValue(v).map { min(15, max(0, $0)) * 255 / 15 } }
        if let f = fan15(pr["cooling_fan_speed"]) { s.partFanSpeed = f }
        if let f = fan15(pr["big_fan1_speed"]) { s.auxFanSpeed = f }
        if let f = fan15(pr["big_fan2_speed"]) { s.boxFanSpeed = f }
        if let lights = pr["lights_report"] as? [[String: Any]] {
            for l in lights where (l["node"] as? String) == "chamber_light" {
                if (l["mode"] as? String) == "on" { s.lightOn = true }
                else if (l["mode"] as? String) == "off" { s.lightOn = false }
            }
        }
        if let lvl = ModelBrowserHTTP.intValue(pr["spd_lvl"]) {
            let clamped = min(4, max(1, lvl))
            s.speedMode = clamped - 1
            s.reportedSpeedPercent = [50, 100, 124, 166][clamped - 1]
            s.speedModeReported = true
        }
        if let ac = Self.parseAuthorizationControl(pr["fun"]) {
            s.authorizationControl = ac
        }
        if s.state == .idle { s.progress = 0; s.elapsedSec = 0; s.remainingSec = nil }
        s.live = true
        return s
    }

    public static func probe(rawHost: String, serial: String, accessCode: String) async throws -> DiscoveredPrinter {
        let (host, explicitPort) = LanPrinterClient.parseHostAndPort(rawHost)
        guard !host.isEmpty else { throw LanPrinterError.message(String(localized: "Enter a printer IP address or hostname.")) }
        let code = accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw LanPrinterError.message(String(localized: "Enter the 8-character Bambu LAN Access Code.")) }
        let port = UInt16(clamping: explicitPort ?? 8883)
        let mqtt = MqttWireClient(
            endpoint: .tls(host: host, port: port),
            version: .v311,
            clientId: "slicepilot-bb-probe-\(Int.random(in: 1000...9999))",
            username: "bblp",
            password: code,
            keepAlive: 20
        )
        defer { mqtt.disconnect() }
        do {
            try await mqtt.connect(timeoutSeconds: 8)
        } catch let e as MqttClientError where e.isAuthFailure {
            throw LanPrinterError.message(String(localized: "Bambu Lab rejected the Access Code. Check LAN-Only mode and the 8-character code."))
        } catch {
            throw LanPrinterError.message(String(localized: "Couldn't connect to Bambu Lab on \(host):\(Int(port)) (\(error.localizedDescription))."))
        }
        let cleanSerial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSerial = cleanSerial.isEmpty ? (mqtt.peerCommonName ?? host) : cleanSerial
        return DiscoveredPrinter(
            id: resolvedSerial, ip: host, port: Int(port), serial: resolvedSerial,
            model: "Bambu Lab", name: "Bambu Lab (\(resolvedSerial))",
            lanMode: true, needsAccessCode: true, lanProtocol: .bambuLan, apiKey: code
        )
    }

    /// Implicit FTPS `:990` upload + MQTT `project_file` start.
    public static func uploadAndPrint(
        printer: ConnectedPrinter,
        gcodeURL: URL,
        slots: [PrintSlot],
        bedLeveling: Bool,
        timelapse: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing Bambu IP.")) }
        // iOS stores a letter like "ü" in file names as two characters.
        let baseName = gcodeURL.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: ".gcode", with: "")
            .replacingOccurrences(of: " ", with: "_")
        let remote = "\(baseName.isEmpty ? "print" : String(baseName.prefix(60))).gcode.3mf"
        let watch = TransferWatch(beforePrint: true)
        let file = try await BambuFtps.run(watch) { try BambuPrintFile(gcode: gcodeURL) }
        defer { file.remove() }
        try await BambuFtps.upload(file.url, as: remote, host: ip, accessCode: printer.apiKey, watch: watch) { percent in
            onStatus?(percent < 100
                ? String(localized: "Uploading G-code… \(percent)%")
                : String(localized: "Upload complete — waiting for the printer to process the file…"))
        }
        try Task.checkCancellation()
        onStatus?(String(localized: "Starting print…"))

        // MQTT project_file start
        let mqtt = try await connectToStart(ip: ip, port: UInt16(clamping: printer.port == 80 ? 8883 : printer.port), accessCode: printer.apiKey)
        defer { mqtt.disconnect() }
        let sn = (printer.serial?.isEmpty == false ? printer.serial! : (mqtt.peerCommonName ?? ""))
        guard !sn.isEmpty else { throw LanPrinterError.message(String(localized: "Missing Bambu serial number.")) }

        let useAms = !slots.isEmpty
        let maxTool = (slots.map { $0.t }.max() ?? 0) + 1
        var amsMap = Array(repeating: -1, count: max(1, maxTool))
        var amsMap2: [[String: Int]] = Array(repeating: ["ams_id": 255, "slot_id": 255], count: max(1, maxTool))
        for s in slots where (0..<amsMap.count).contains(s.t) {
            amsMap[s.t] = s.canvasId * 4 + s.trayId
            amsMap2[s.t] = ["ams_id": s.canvasId, "slot_id": s.trayId]
        }
        let payload: [String: Any] = ["print": [
            "sequence_id": "\(Int.random(in: 10000...99999))",
            "command": "project_file",
            "param": "Metadata/plate_1.gcode",
            "subtask_name": baseName,
            "url": "ftp://\(remote)",
            "file": remote,
            "md5": file.md5,
            "project_id": "0", "profile_id": "0", "task_id": "0", "subtask_id": "0", "job_id": 0,
            "bed_type": "auto", "bed_leveling": bedLeveling, "auto_bed_leveling": bedLeveling ? 1 : 0,
            "flow_cali": false, "vibration_cali": false, "layer_inspect": false, "timelapse": timelapse,
            "use_ams": useAms, "ams_mapping": useAms ? amsMap : [-1], "ams_mapping2": amsMap2,
        ]]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        try await mqtt.publish(topic: "device/\(sn)/request", payload: jsonData)
        try? await Task.sleep(for: .milliseconds(400))
    }

    /// The file is on the printer by now, so a bad moment in the Wi-Fi gets two more tries.
    private static func connectToStart(ip: String, port: UInt16, accessCode: String) async throws -> MqttWireClient {
        var tries = 0
        while true {
            let mqtt = MqttWireClient(
                endpoint: .tls(host: ip, port: port),
                version: .v311,
                clientId: "slicepilot-bb-start-\(Int.random(in: 1000...9999))",
                username: "bblp",
                password: accessCode,
                keepAlive: 20
            )
            do {
                try await mqtt.connect(timeoutSeconds: 10)
                return mqtt
            } catch {
                mqtt.disconnect()
                try Task.checkCancellation()
                if (error as? MqttClientError)?.isAuthFailure == true {
                    throw LanPrinterError.message(String(localized: "Bambu Lab rejected the Access Code. Check LAN-Only mode and the 8-character code."))
                }
                tries += 1
                guard tries < 3 else {
                    throw LanPrinterError.message(String(localized: "Couldn't connect to Bambu Lab on \(ip):\(Int(port)) (\(error.localizedDescription))."))
                }
            }
            try await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: - Implicit FTPS `:990` time-lapse listing / download / delete

    public static func listTimelapseFtps(ip: String, accessCode: String) async throws -> String {
        try await BambuFtps.list("/timelapse", host: ip, accessCode: accessCode)
    }

    public static func downloadTimelapseFtps(
        ip: String,
        accessCode: String,
        remotePath: String,
        destURL: URL,
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        try await BambuFtps.download(timelapsePath(remotePath), to: destURL, host: ip, accessCode: accessCode) {
            onProgress($0, expectedBytes)
        }
    }

    public static func deleteTimelapseFtps(ip: String, accessCode: String, remotePath: String) async throws {
        try await BambuFtps.delete(timelapsePath(remotePath), host: ip, accessCode: accessCode)
    }

    private static func timelapsePath(_ path: String) -> String {
        path.hasPrefix("/") ? path : "/timelapse/\(path)"
    }
}
