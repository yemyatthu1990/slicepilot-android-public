import Foundation
import Network

public enum TimelapseVideoState: String, Hashable, Sendable {
    case ready
    case needsRender
    case rendering
    case printerOnly
}

public struct TimelapseVideo: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let filename: String
    public let remotePath: String
    public let sizeBytes: Int64?
    public let durationSec: Int?
    public let printDurationSec: Int?
    public let timestampSec: Int64?
    public let thumbnailUrl: String?
    public let state: TimelapseVideoState
    public let canDelete: Bool

    public init(
        id: String,
        title: String,
        filename: String,
        remotePath: String,
        sizeBytes: Int64? = nil,
        durationSec: Int? = nil,
        printDurationSec: Int? = nil,
        timestampSec: Int64? = nil,
        thumbnailUrl: String? = nil,
        state: TimelapseVideoState = .ready,
        canDelete: Bool = false
    ) {
        self.id = id
        self.title = title
        self.filename = filename
        self.remotePath = remotePath
        self.sizeBytes = sizeBytes
        self.durationSec = durationSec
        self.printDurationSec = printDurationSec
        self.timestampSec = timestampSec
        self.thumbnailUrl = thumbnailUrl
        self.state = state
        self.canDelete = canDelete
    }
}

public struct TimelapseCapabilities: Equatable, Sendable {
    public let canRecord: Bool
    public let canList: Bool
    public let canDownload: Bool
    public let canDelete: Bool
    public let cloudModeOnly: Bool

    public var canShowEntry: Bool { canList || cloudModeOnly }

    public static let none = TimelapseCapabilities(canRecord: false, canList: false, canDownload: false, canDelete: false)
    public static let cloudOnly = TimelapseCapabilities(canRecord: false, canList: false, canDownload: false, canDelete: false, cloudModeOnly: true)

    public init(canRecord: Bool, canList: Bool, canDownload: Bool, canDelete: Bool, cloudModeOnly: Bool = false) {
        self.canRecord = canRecord
        self.canList = canList
        self.canDownload = canDownload
        self.canDelete = canDelete
        self.cloudModeOnly = cloudModeOnly
    }
}

/// A downloaded time-lapse video stored locally on this device (shown in Files -> Photos).
public struct SavedTimelapse: Identifiable, Equatable, Sendable {
    public let url: URL
    public let filename: String
    public let title: String
    public let sizeBytes: Int64
    public let savedAt: Int64

    public var id: String { url.path }

    public init(url: URL, filename: String, title: String, sizeBytes: Int64, savedAt: Int64) {
        self.url = url
        self.filename = filename
        self.title = title
        self.sizeBytes = sizeBytes
        self.savedAt = savedAt
    }
}

/// Wi-Fi / LAN time-lapse video listing, CC2 rendering (`1051`), downloading, and deletion
/// across all supported local printer protocols (Swift mirror of `LanTimelapse.kt`).
public enum LanTimelapse {
    private static let methodPrintTaskList = 1036
    private static let methodTimelapseRender = 1051
    private static let videoExtensions: Set<String> = ["mp4", "avi", "mkv", "mov", "webm", "mpg", "mpeg"]

    private static func baseURL(host: String, port: Int) -> String {
        port == 80 ? "http://\(host)" : "http://\(host):\(port)"
    }

    public static func capabilitiesFor(
        protocol proto: PrinterProtocol?,
        isLocal: Bool,
        model: String = "",
        moonrakerTimelapseSupported: Bool = false,
        anycubicTimelapseSupported: Bool? = nil,
        isCloudPrinter: Bool = false
    ) -> TimelapseCapabilities {
        guard isLocal, let proto else {
            return isCloudPrinter ? .cloudOnly : .none
        }
        let isU1 = model.localizedCaseInsensitiveContains("Snapmaker U1")
        switch proto {
        case .cc2Mqtt:
            return TimelapseCapabilities(canRecord: true, canList: true, canDownload: true, canDelete: false)
        case .cc1Sdcp:
            return TimelapseCapabilities(canRecord: true, canList: true, canDownload: true, canDelete: false)
        case .bambuLan:
            return TimelapseCapabilities(canRecord: true, canList: true, canDownload: true, canDelete: true)
        case .flashforge:
            return TimelapseCapabilities(canRecord: true, canList: false, canDownload: false, canDelete: false)
        case .anycubicLan:
            return TimelapseCapabilities(
                canRecord: anycubicTimelapseSupported != false,
                canList: true,
                canDownload: false,
                canDelete: true
            )
        case .crealityWs:
            return TimelapseCapabilities(canRecord: true, canList: true, canDownload: true, canDelete: true)
        case .octoprint:
            return TimelapseCapabilities(canRecord: true, canList: true, canDownload: true, canDelete: true)
        case .moonraker:
            let supported = isU1 || moonrakerTimelapseSupported
            return TimelapseCapabilities(
                canRecord: supported,
                canList: supported,
                canDownload: supported,
                canDelete: supported
            )
        case .prusalink:
            return .none
        }
    }

    public static func percentEncodeRfc3986(_ value: String) -> String {
        let bytes = Array(value.utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            let unreserved =
                (b >= 0x41 && b <= 0x5A) ||
                (b >= 0x61 && b <= 0x7A) ||
                (b >= 0x30 && b <= 0x39) ||
                b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E
            if unreserved {
                out.append(b)
            } else {
                out.append(0x25)
                out.append(hex[Int(b >> 4)])
                out.append(hex[Int(b & 0x0F)])
            }
        }
        return String(bytes: out, encoding: .ascii) ?? value
    }

    public static func encodePathSegments(_ path: String) -> String {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return trimmed.split(separator: "/").map { percentEncodeRfc3986(String($0)) }.joined(separator: "/")
    }

    public static func isVideoFilename(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    public static func sanitizeLocalFilename(_ raw: String, fallbackExt: String = "mp4") -> String {
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? raw
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-()"))
        let cleaned = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let base = cleaned.isEmpty ? "timelapse" : cleaned
        return isVideoFilename(base) ? base : "\(base).\(fallbackExt)"
    }

    // MARK: - List

    public static func listVideos(
        printer: ConnectedPrinter,
        cc2Monitor: CC2LanMonitor? = nil,
        anycubicMonitor: AnycubicLanMonitor? = nil
    ) async throws -> [TimelapseVideo] {
        guard printer.isLocal else { return [] }
        switch printer.lanProtocol {
        case .cc2Mqtt:
            return try await listCc2(printer: printer, cc2Monitor: cc2Monitor)
        case .cc1Sdcp:
            return try await listCc1(printer: printer)
        case .bambuLan:
            guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing Bambu IP.")) }
            let listing = try await BambuLanMonitor.listTimelapseFtps(ip: ip, accessCode: printer.apiKey)
            return parseBambuFtpsList(listing)
        case .moonraker:
            return try await listMoonraker(printer: printer)
        case .crealityWs:
            let raw = try await CrealityLanMonitor.listVideosRaw(printer: printer)
            return parseCrealityVideoList(raw)
        case .octoprint:
            return try await listOctoPrint(printer: printer)
        case .anycubicLan:
            if let monitor = anycubicMonitor, let raw = try await monitor.listVideosLive() {
                return parseAnycubicVideoList(raw)
            }
            let raw = try await AnycubicLan.listVideosRaw(printer: printer)
            return parseAnycubicVideoList(raw)
        case .flashforge, .prusalink:
            return []
        }
    }

    // MARK: - Render (CC2 1051)

    public static func renderCc2Video(
        printer: ConnectedPrinter,
        video: TimelapseVideo,
        cc2Monitor: CC2LanMonitor? = nil
    ) async throws -> TimelapseVideo {
        guard printer.lanProtocol == .cc2Mqtt else {
            throw LanPrinterError.message(String(localized: "Rendering is only needed on Elegoo Centauri Carbon 2."))
        }
        guard video.remotePath.hasPrefix("picture/") else {
            throw LanPrinterError.message(String(localized: "This time-lapse has no raw frames to render."))
        }
        guard let ack = await cc2Rpc(printer: printer, method: methodTimelapseRender, params: ["url": video.remotePath], cc2Monitor: cc2Monitor, seconds: 12) else {
            throw LanPrinterError.message(String(localized: "Printer did not respond."))
        }
        let errCode = LanStatusMerger.startErrorCode(ack)
        if errCode != 0 {
            throw LanPrinterError.message(String(localized: "The printer could not start rendering this time-lapse."))
        }

        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(2500))
            guard let listReply = await cc2Rpc(printer: printer, method: methodPrintTaskList, params: [:], cc2Monitor: cc2Monitor, seconds: 10),
                  let res = listReply["result"] as? [String: Any],
                  let entries = res["history_task_list"] as? [[String: Any]]
            else { continue }
            for obj in entries {
                if (obj["task_id"] as? String) == video.id {
                    let st = ModelBrowserHTTP.intValue(obj["time_lapse_video_status"]) ?? 0
                    if st == 2 {
                        let tok = printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        let resolvedToken = tok.isEmpty ? LanPrinterClient.cc2DefaultToken : tok
                        if let parsed = parseCc2HistoryTimelapses(listReply, printerIp: printer.ip ?? "", token: resolvedToken).first(where: { $0.id == video.id }) {
                            return parsed
                        }
                    } else if st == 3 || st == 0 {
                        throw LanPrinterError.message(String(localized: "No raw frames were found on the printer for this print."))
                    }
                    break
                }
            }
        }
        throw LanPrinterError.message(String(localized: "Rendering is still running on the printer. Refresh in a moment."))
    }

    // MARK: - Download

    public static func downloadVideo(
        printer: ConnectedPrinter,
        video: TimelapseVideo,
        destURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws -> URL {
        guard let ip = printer.ip, !ip.isEmpty else {
            throw LanPrinterError.message(String(localized: "Missing printer IP address."))
        }
        switch printer.lanProtocol {
        case .cc2Mqtt:
            let token = printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? LanPrinterClient.cc2DefaultToken
                : printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            try await cc2HttpDownload(
                host: ip,
                port: 80,
                token: token,
                remotePath: video.remotePath,
                destURL: destURL,
                expectedBytes: video.sizeBytes,
                onProgress: onProgress
            )
            return destURL

        case .cc1Sdcp:
            let urlStr = resolveCc1Url(ip: ip, rawUrl: video.remotePath)
            try await httpDownload(urlString: urlStr, headers: [:], destURL: destURL, expectedBytes: video.sizeBytes, busyOn500: true, onProgress: onProgress)
            return destURL

        case .bambuLan:
            try await BambuLanMonitor.downloadTimelapseFtps(
                ip: ip,
                accessCode: printer.apiKey,
                remotePath: video.remotePath,
                destURL: destURL,
                expectedBytes: video.sizeBytes,
                onProgress: onProgress
            )
            return destURL

        case .moonraker:
            let base = baseURL(host: ip, port: printer.port)
            var headers: [String: String] = [:]
            if !printer.apiKey.isEmpty, printer.apiKey != LanPrinterClient.cc2DefaultToken {
                headers["X-Api-Key"] = printer.apiKey
            }
            let urlStr = "\(base)/server/files/\(encodePathSegments(video.remotePath))"
            try await httpDownload(urlString: urlStr, headers: headers, destURL: destURL, expectedBytes: video.sizeBytes, busyOn500: false, onProgress: onProgress)
            return destURL

        case .crealityWs:
            let urlStr: String
            if video.remotePath.hasPrefix("http://") || video.remotePath.hasPrefix("https://") {
                urlStr = video.remotePath
            } else if video.remotePath.hasPrefix("/") {
                urlStr = "http://\(ip)\(video.remotePath)"
            } else {
                urlStr = "http://\(ip)/downloads/video/\(encodePathSegments(video.remotePath))"
            }
            try await httpDownload(urlString: urlStr, headers: [:], destURL: destURL, expectedBytes: video.sizeBytes, busyOn500: false, onProgress: onProgress)
            return destURL

        case .octoprint:
            let base = baseURL(host: ip, port: printer.port)
            var headers: [String: String] = [:]
            if !printer.apiKey.isEmpty { headers["X-Api-Key"] = printer.apiKey }
            let urlStr: String
            if video.remotePath.hasPrefix("http://") || video.remotePath.hasPrefix("https://") {
                urlStr = video.remotePath
            } else if video.remotePath.hasPrefix("/") {
                urlStr = "\(base)\(video.remotePath)"
            } else {
                urlStr = "\(base)/downloads/timelapse/\(encodePathSegments(video.remotePath))"
            }
            try await httpDownload(urlString: urlStr, headers: headers, destURL: destURL, expectedBytes: video.sizeBytes, busyOn500: false, onProgress: onProgress)
            return destURL

        case .anycubicLan:
            throw LanPrinterError.message(String(localized: "This printer does not support video downloads over Wi-Fi. Export videos via USB or the Anycubic app."))

        case .flashforge, .prusalink:
            throw LanPrinterError.message(String(localized: "Downloading time-lapses is not supported for this printer."))
        }
    }

    // MARK: - Delete

    public static func deleteVideo(
        printer: ConnectedPrinter,
        video: TimelapseVideo,
        anycubicMonitor: AnycubicLanMonitor? = nil
    ) async throws {
        guard let ip = printer.ip, !ip.isEmpty else {
            throw LanPrinterError.message(String(localized: "Missing printer IP address."))
        }
        switch printer.lanProtocol {
        case .bambuLan:
            try await BambuLanMonitor.deleteTimelapseFtps(ip: ip, accessCode: printer.apiKey, remotePath: video.remotePath)
        case .moonraker:
            let base = baseURL(host: ip, port: printer.port)
            guard let url = URL(string: "\(base)/server/files/\(encodePathSegments(video.remotePath))") else { return }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "DELETE"
            if !printer.apiKey.isEmpty, printer.apiKey != LanPrinterClient.cc2DefaultToken {
                req.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key")
            }
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { throw LanPrinterError.message("HTTP \(code)") }
        case .octoprint:
            let base = baseURL(host: ip, port: printer.port)
            guard let url = URL(string: "\(base)/api/timelapse/\(percentEncodeRfc3986(video.filename))") else { return }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "DELETE"
            if !printer.apiKey.isEmpty { req.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key") }
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { throw LanPrinterError.message("HTTP \(code)") }
        case .crealityWs:
            try await CrealityLanMonitor.deleteVideo(printer: printer, filename: video.filename)
        case .anycubicLan:
            if let monitor = anycubicMonitor, try await monitor.deleteVideoLive(filename: video.remotePath) {
                return
            }
            try await AnycubicLan.deleteVideo(printer: printer, filename: video.remotePath)
        default:
            throw LanPrinterError.message(String(localized: "Deleting time-lapses over Wi-Fi is not supported for this printer."))
        }
    }

    // MARK: - Protocol listing helpers

    private static func listCc2(printer: ConnectedPrinter, cc2Monitor: CC2LanMonitor?) async throws -> [TimelapseVideo] {
        guard let reply = await cc2Rpc(printer: printer, method: methodPrintTaskList, params: [:], cc2Monitor: cc2Monitor, seconds: 10) else {
            throw LanPrinterError.message(String(localized: "Printer did not respond."))
        }
        let tok = printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = tok.isEmpty ? LanPrinterClient.cc2DefaultToken : tok
        return parseCc2HistoryTimelapses(reply, printerIp: printer.ip ?? "", token: resolvedToken)
    }

    private static func cc2Rpc(
        printer: ConnectedPrinter,
        method: Int,
        params: [String: Any],
        cc2Monitor: CC2LanMonitor?,
        seconds: Double
    ) async -> [String: Any]? {
        guard let ip = printer.ip, !ip.isEmpty, let serial = printer.serial, !serial.isEmpty else { return nil }
        let token = printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LanPrinterClient.cc2DefaultToken
            : printer.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cc2Monitor, cc2Monitor.matches(ip: ip, serial: serial, accessCode: token),
           let reply = await cc2Monitor.requestRpc(method, params: params, seconds: seconds)
        {
            return reply
        }
        return await oneShotCc2Rpc(ip: ip, serial: serial, token: token, method: method, params: params, seconds: seconds)
    }

    private static func oneShotCc2Rpc(
        ip: String,
        serial: String,
        token: String,
        method: Int,
        params: [String: Any],
        seconds: Double
    ) async -> [String: Any]? {
        let clientId = "1_TL_\(Int.random(in: 100_000...999_999))"
        let requestId = "\(clientId)_req"
        let responses = TimelapseStringQueue()
        let registrations = TimelapseStringQueue()

        let client = MqttWireClient(
            endpoint: .tcp(host: ip, port: 1883),
            version: .v311,
            clientId: clientId,
            username: "elegoo",
            password: token,
            keepAlive: 20
        )
        client.onMessage = { msg in
            if msg.topic.hasSuffix("/register_response") {
                registrations.push(msg.text)
            } else {
                responses.push(msg.text)
            }
        }
        defer { client.disconnect() }
        do {
            try await client.connect(timeoutSeconds: 10)
            try await client.subscribe(topics: [
                "elegoo/\(serial)/\(clientId)/api_response",
                "elegoo/\(serial)/\(requestId)/register_response",
            ], timeoutSeconds: 8)
            let reg = try JSONSerialization.data(withJSONObject: ["client_id": clientId, "request_id": requestId])
            try await client.publish(topic: "elegoo/\(serial)/api_register", payload: reg)

            let regDeadline = Date().addingTimeInterval(6)
            while Date() < regDeadline, registrations.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
            }
            if let regMsg = registrations.pop(),
               let obj = try? JSONSerialization.jsonObject(with: Data(regMsg.utf8)) as? [String: Any],
               let err = obj["error"] as? String, !err.isEmpty, err != "ok"
            {
                return nil
            }
            let id = Int.random(in: 1000...9000)
            let msgData = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
            try await client.publish(topic: "elegoo/\(serial)/\(clientId)/api_request", payload: msgData)

            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                guard let raw = responses.pop() else {
                    try? await Task.sleep(for: .milliseconds(120))
                    continue
                }
                if let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                   ModelBrowserHTTP.intValue(obj["id"]) == id
                {
                    return obj
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    private static func listCc1(printer: ConnectedPrinter) async throws -> [TimelapseVideo] {
        guard let ip = printer.ip, !ip.isEmpty, let serial = printer.serial, !serial.isEmpty else {
            throw LanPrinterError.message(String(localized: "Missing CC1 mainboard serial."))
        }
        let wsPort = printer.port == 80 ? CC1LanMonitor.wsPort : printer.port
        guard let hist = await CC1LanMonitor.oneShotQuery(ip: ip, mainboard: serial, cmd: CC1LanMonitor.cmdGetHistory, port: wsPort) else {
            throw LanPrinterError.message(String(localized: "Printer did not respond."))
        }
        let ids = (hist["HistoryData"] as? [String] ?? []).filter { !$0.isEmpty }
        if ids.isEmpty { return [] }

        let recent = Array(ids.suffix(40).reversed())
        var collected: [TimelapseVideo] = []
        var idx = 0
        while idx < recent.count {
            let chunk = Array(recent[idx..<min(idx + 20, recent.count)])
            idx += 20
            if let detail = await CC1LanMonitor.oneShotQuery(
                ip: ip,
                mainboard: serial,
                cmd: CC1LanMonitor.cmdGetHistoryDetail,
                data: ["Id": chunk],
                port: wsPort
            ) {
                collected.append(contentsOf: parseCc1HistoryTimelapses(detail, printerIp: ip))
            }
        }
        return collected.sorted { ($0.timestampSec ?? 0) > ($1.timestampSec ?? 0) }
    }

    private static func listMoonraker(printer: ConnectedPrinter) async throws -> [TimelapseVideo] {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP address.")) }
        let base = baseURL(host: ip, port: printer.port)
        let isU1 = printer.model.localizedCaseInsensitiveContains("Snapmaker U1")
        let roots = isU1 ? ["camera", "timelapse"] : ["timelapse"]
        var lastErr: Error?
        for root in roots {
            guard let url = URL(string: "\(base)/server/files/list?root=\(root)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            if !printer.apiKey.isEmpty, printer.apiKey != LanPrinterClient.cc2DefaultToken {
                req.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key")
            }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(code),
                   let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    let parsed = parseMoonrakerTimelapses(j, root: root, baseUrl: base)
                    if !parsed.isEmpty || root == roots.last { return parsed }
                } else if (code == 404 || code == 400) && root == roots.last {
                    return []
                } else {
                    lastErr = LanPrinterError.message("HTTP \(code)")
                }
            } catch {
                lastErr = error
            }
        }
        if let lastErr { throw lastErr }
        return []
    }

    private static func listOctoPrint(printer: ConnectedPrinter) async throws -> [TimelapseVideo] {
        guard let ip = printer.ip, !ip.isEmpty else { throw LanPrinterError.message(String(localized: "Missing printer IP address.")) }
        let base = baseURL(host: ip, port: printer.port)
        guard let url = URL(string: "\(base)/api/timelapse") else { throw LanPrinterError.message(String(localized: "Invalid OctoPrint URL.")) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if !printer.apiKey.isEmpty { req.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw LanPrinterError.message("HTTP \(code)")
        }
        return parseOctoPrintTimelapses(j, baseUrl: base)
    }

    // MARK: - Parsers

    public static func parseCc2HistoryTimelapses(
        _ reply: [String: Any],
        printerIp: String = "",
        token: String = LanPrinterClient.cc2DefaultToken
    ) -> [TimelapseVideo] {
        guard let res = reply["result"] as? [String: Any],
              let list = res["history_task_list"] as? [[String: Any]]
        else { return [] }
        var out: [TimelapseVideo] = []
        for item in list {
            let status = ModelBrowserHTTP.intValue(item["time_lapse_video_status"]) ?? 0
            let url = ((item["time_lapse_video_url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let state: TimelapseVideoState
            if status == 2 && !url.isEmpty {
                state = .ready
            } else if status == 1 && url.hasPrefix("picture/") {
                state = .needsRender
            } else {
                continue
            }
            let taskId = (item["task_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url
            let rawName = (item["task_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (url as NSString).lastPathComponent
            let title = rawName.replacingOccurrences(of: ".gcode", with: "", options: .caseInsensitive)
            let cleanTitle = title.isEmpty ? rawName : title
            let file = sanitizeLocalFilename(url.lowercased().hasSuffix(".mp4") ? url : "\(cleanTitle).mp4", fallbackExt: "mp4")
            let size = int64Positive(item["time_lapse_video_size"])
            let dur = ModelBrowserHTTP.intValue(item["time_lapse_video_duration"]).flatMap { $0 > 0 ? $0 : nil }
            let beginTs = int64Positive(item["begin_time"])
            let endTs = int64Positive(item["end_time"])
            let ts = beginTs ?? endTs
            let printDur: Int? =
                ModelBrowserHTTP.intValue(item["print_time"]).flatMap { $0 > 0 ? $0 : nil }
                ?? ModelBrowserHTTP.intValue(item["total_time"]).flatMap { $0 > 0 ? $0 : nil }
                ?? ModelBrowserHTTP.intValue(item["cost_time"]).flatMap { $0 > 0 ? $0 : nil }
                ?? ModelBrowserHTTP.intValue(item["duration"]).flatMap { $0 > 0 ? $0 : nil }
                ?? {
                    if let b = beginTs, let e = endTs, e > b, (e - b) < 30 * 86400 {
                        return Int(e - b)
                    }
                    return nil
                }()
            let rawThumb = ["thumbnail", "thumbnail_url", "thumb_url", "preview_url", "pic_url", "image_url"]
                .compactMap { (item[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let thumbUrl: String? = rawThumb.flatMap { raw in
                let lower = raw.lowercased()
                if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return raw }
                guard !printerIp.isEmpty else { return nil }
                if raw.hasPrefix("/") { return "http://\(printerIp)\(raw)" }
                return "http://\(printerIp)/download?X-Token=\(percentEncodeRfc3986(token))&file_name=\(percentEncodeRfc3986(raw))"
            }
            out.append(TimelapseVideo(
                id: taskId,
                title: cleanTitle,
                filename: file,
                remotePath: url,
                sizeBytes: size,
                durationSec: dur,
                printDurationSec: printDur,
                timestampSec: ts,
                thumbnailUrl: thumbUrl,
                state: state,
                canDelete: false
            ))
        }
        return out.sorted { ($0.timestampSec ?? 0) > ($1.timestampSec ?? 0) }
    }

    public static func parseCc1HistoryTimelapses(
        _ detailData: [String: Any],
        printerIp: String = ""
    ) -> [TimelapseVideo] {
        guard let list = detailData["HistoryDetailList"] as? [[String: Any]] else { return [] }
        var out: [TimelapseVideo] = []
        for item in list {
            let st = ModelBrowserHTTP.intValue(item["TimeLapseVideoStatus"]) ?? 0
            let url = ((item["TimeLapseVideoUrl"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let state: TimelapseVideoState
            if st == 1 && !url.isEmpty {
                state = .ready
            } else if st == 3 {
                state = .rendering
            } else {
                continue
            }
            let taskId = (item["TaskId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url
            let rawName = (item["TaskName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (url as NSString).lastPathComponent
            let title = rawName.replacingOccurrences(of: ".gcode", with: "", options: .caseInsensitive)
            let cleanTitle = title.isEmpty ? rawName : title
            let lastComp = (url as NSString).lastPathComponent
            let file = sanitizeLocalFilename(lastComp.isEmpty ? "\(cleanTitle).mp4" : lastComp, fallbackExt: "mp4")
            let beginTs = int64Positive(item["BeginTime"])
            let endTs = int64Positive(item["EndTime"])
            let ts = beginTs ?? endTs
            let printDur: Int? =
                ModelBrowserHTTP.intValue(item["TotalTime"]).flatMap { $0 > 0 ? $0 : nil }
                ?? ModelBrowserHTTP.intValue(item["PrintTime"]).flatMap { $0 > 0 ? $0 : nil }
                ?? {
                    if let b = beginTs, let e = endTs, e > b, (e - b) < 30 * 86400 {
                        return Int(e - b)
                    }
                    return nil
                }()
            let rawThumb = ["Thumbnail", "PreviewUrl", "ThumbUrl"]
                .compactMap { (item[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let thumbUrl: String? = rawThumb.flatMap { raw in
                let lower = raw.lowercased()
                if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return raw }
                guard !printerIp.isEmpty else { return nil }
                return resolveCc1Url(ip: printerIp, rawUrl: raw)
            }
            out.append(TimelapseVideo(
                id: taskId,
                title: cleanTitle,
                filename: file,
                remotePath: url,
                printDurationSec: printDur,
                timestampSec: ts,
                thumbnailUrl: thumbUrl,
                state: state,
                canDelete: false
            ))
        }
        return out
    }

    public static func parseBambuFtpsList(_ listing: String) -> [TimelapseVideo] {
        var out: [TimelapseVideo] = []
        let rx = try? NSRegularExpression(pattern: #"^([\-dDl])[\w\-]{9}\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\w+\s+\d+\s+[\d:]+\s+(.+)$"#)
        for rawLine in listing.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.lowercased().hasPrefix("total ") { continue }
            let name: String
            let size: Int64?
            if let rx, let m = rx.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let r1 = Range(m.range(at: 1), in: line),
               let r2 = Range(m.range(at: 2), in: line),
               let r3 = Range(m.range(at: 3), in: line)
            {
                if line[r1] != "-" { continue }
                size = Int64(line[r2]).flatMap { $0 > 0 ? $0 : nil }
                name = String(line[r3]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                name = line
                size = nil
            }
            guard isVideoFilename(name) else { continue }
            let clean = (name as NSString).lastPathComponent
            let title = (clean as NSString).deletingPathExtension
            out.append(TimelapseVideo(
                id: "/timelapse/\(clean)",
                title: title.isEmpty ? clean : title,
                filename: sanitizeLocalFilename(clean, fallbackExt: "avi"),
                remotePath: "/timelapse/\(clean)",
                sizeBytes: size,
                state: .ready,
                canDelete: true
            ))
        }
        return out.sorted { $0.filename > $1.filename }
    }

    public static func parseMoonrakerTimelapses(
        _ json: [String: Any],
        root: String,
        baseUrl: String = ""
    ) -> [TimelapseVideo] {
        guard let arr = json["result"] as? [[String: Any]] else { return [] }
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp"]
        var sidecarThumbs: [String: String] = [:]
        for item in arr {
            let path = ((item["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { continue }
            let ext = (path as NSString).pathExtension.lowercased()
            if imageExts.contains(ext) {
                sidecarThumbs[(path as NSString).deletingPathExtension] = path
            }
        }
        var out: [TimelapseVideo] = []
        for item in arr {
            let path = ((item["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, isVideoFilename(path) else { continue }
            let size = int64Positive(item["size"])
            let modified = (item["modified"] as? NSNumber).flatMap { $0.doubleValue > 0 ? Int64($0.doubleValue) : nil }
            let printDur = (item["print_duration"] as? NSNumber).flatMap { $0.doubleValue > 0 ? Int($0.doubleValue) : nil }
            let clean = (path as NSString).lastPathComponent
            let title = (clean as NSString).deletingPathExtension
            let thumbUrl: String?
            if let thumbPath = sidecarThumbs[(path as NSString).deletingPathExtension], !baseUrl.isEmpty {
                thumbUrl = "\(baseUrl)/server/files/\(root)/\(encodePathSegments(thumbPath))"
            } else {
                thumbUrl = nil
            }
            out.append(TimelapseVideo(
                id: "\(root)/\(path)",
                title: title.isEmpty ? clean : title,
                filename: sanitizeLocalFilename(clean, fallbackExt: "mp4"),
                remotePath: "\(root)/\(path)",
                sizeBytes: size,
                printDurationSec: printDur,
                timestampSec: modified,
                thumbnailUrl: thumbUrl,
                state: .ready,
                canDelete: true
            ))
        }
        return out.sorted { ($0.timestampSec ?? 0) > ($1.timestampSec ?? 0) }
    }

    public static func parseOctoPrintTimelapses(
        _ json: [String: Any],
        baseUrl: String = ""
    ) -> [TimelapseVideo] {
        guard let arr = json["files"] as? [[String: Any]] else { return [] }
        var out: [TimelapseVideo] = []
        for item in arr {
            let name = ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let url = ((item["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let bytes = int64Positive(item["bytes"])
            let ts = int64Positive(item["timestamp"])
            let rawThumb = ((item["thumbnail"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let thumbUrl: String? = rawThumb.isEmpty ? nil : {
                let lower = rawThumb.lowercased()
                if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return rawThumb }
                guard !baseUrl.isEmpty else { return nil }
                return "\(baseUrl)\(rawThumb.hasPrefix("/") ? rawThumb : "/\(rawThumb)")"
            }()
            let title = (name as NSString).deletingPathExtension
            out.append(TimelapseVideo(
                id: name,
                title: title.isEmpty ? name : title,
                filename: sanitizeLocalFilename(name, fallbackExt: "mp4"),
                remotePath: url.isEmpty ? "/downloads/timelapse/\(name)" : url,
                sizeBytes: bytes,
                timestampSec: ts,
                thumbnailUrl: thumbUrl,
                state: .ready,
                canDelete: true
            ))
        }
        return out
    }

    public static func parseCrealityVideoList(_ payload: Any) -> [TimelapseVideo] {
        var out: [TimelapseVideo] = []
        func addEntry(_ rawName: String, size: Int64? = nil, ts: Int64? = nil) {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, isVideoFilename(trimmed) else { return }
            let clean = (trimmed as NSString).lastPathComponent
            let title = (clean as NSString).deletingPathExtension
            let inferredTs = ts ?? Int64(title).flatMap { $0 > 1_000_000_000 ? $0 : nil }
            out.append(TimelapseVideo(
                id: trimmed,
                title: title.isEmpty ? clean : title,
                filename: sanitizeLocalFilename(clean, fallbackExt: "mp4"),
                remotePath: trimmed,
                sizeBytes: size,
                timestampSec: inferredTs,
                state: .ready,
                canDelete: true
            ))
        }
        if let arr = payload as? [Any] {
            for el in arr {
                if let s = el as? String {
                    addEntry(s)
                } else if let d = el as? [String: Any] {
                    let name = (d["filename"] as? String)
                        ?? (d["name"] as? String)
                        ?? (d["path"] as? String)
                        ?? (d["video"] as? String)
                        ?? ""
                    let size = int64Positive(d["size"]) ?? int64Positive(d["fileSize"])
                    let ts = int64Positive(d["time"]) ?? int64Positive(d["createTime"])
                    addEntry(name, size: size, ts: ts)
                }
            }
        } else if let str = payload as? String {
            for part in str.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }) {
                let name = String(part.split(separator: ":").first ?? part)
                addEntry(name)
            }
        }
        return out.sorted { ($0.timestampSec ?? 0) > ($1.timestampSec ?? 0) }
    }

    public static func parseAnycubicVideoList(_ root: [String: Any]) -> [TimelapseVideo] {
        guard let data = root["data"] as? [String: Any],
              let records = data["records"] as? [[String: Any]]
        else { return [] }
        var out: [TimelapseVideo] = []
        for item in records {
            let filename = ((item["filename"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !filename.isEmpty else { continue }
            let mainFile = ((item["main_file_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let base = mainFile.isEmpty ? filename : mainFile
            let title = (base as NSString).deletingPathExtension
            let size = int64Positive(item["fileSize"])
            let duration = ModelBrowserHTTP.intValue(item["duration"]).flatMap { $0 > 0 ? $0 : nil }
            let created = int64Positive(item["createTime"])
            let id = (item["fileKey"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? filename
            out.append(TimelapseVideo(
                id: id,
                title: title.isEmpty ? base : title,
                filename: sanitizeLocalFilename(filename, fallbackExt: "mp4"),
                remotePath: filename,
                sizeBytes: size,
                durationSec: duration,
                timestampSec: created,
                state: .printerOnly,
                canDelete: true
            ))
        }
        return out.sorted { ($0.timestampSec ?? 0) > ($1.timestampSec ?? 0) }
    }

    public static func resolveCc1Url(ip: String, rawUrl: String) -> String {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return trimmed
        }
        let path = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return "http://\(ip)\(path)"
    }

    private static func int64Positive(_ raw: Any?) -> Int64? {
        if let n = raw as? NSNumber {
            let v = n.int64Value
            return v > 0 ? v : nil
        }
        if let s = raw as? String, let v = Int64(s), v > 0 { return v }
        return nil
    }

    // MARK: - HTTP Downloaders

    private static func httpDownload(
        urlString: String,
        headers: [String: String],
        destURL: URL,
        expectedBytes: Int64?,
        busyOn500: Bool,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        guard let url = URL(string: urlString) else {
            throw LanPrinterError.message(String(localized: "Invalid download URL."))
        }
        var req = URLRequest(url: url, timeoutInterval: 60)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if busyOn500 && code == 500 {
            throw LanPrinterError.message(String(localized: "Printer is busy. Wait for the print to finish before downloading."))
        }
        guard (200...299).contains(code) else {
            throw LanPrinterError.message("HTTP \(code)")
        }
        let total = resp.expectedContentLength > 0 ? resp.expectedContentLength : expectedBytes
        let fm = FileManager.default
        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = destURL.appendingPathExtension("part")
        fm.createFile(atPath: partURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: partURL)
        var written: Int64 = 0
        var chunk = Data()
        chunk.reserveCapacity(65536)
        do {
            for try await b in bytes {
                chunk.append(b)
                if chunk.count >= 65536 {
                    try fh.write(contentsOf: chunk)
                    written += Int64(chunk.count)
                    chunk.removeAll(keepingCapacity: true)
                    onProgress(written, total)
                }
            }
            if !chunk.isEmpty {
                try fh.write(contentsOf: chunk)
                written += Int64(chunk.count)
                onProgress(written, total)
            }
            try fh.close()
        } catch {
            try? fh.close()
            try? fm.removeItem(at: partURL)
            throw error
        }
        guard written > 0 else {
            try? fm.removeItem(at: partURL)
            throw LanPrinterError.message(String(localized: "Downloaded video was empty."))
        }
        try? fm.removeItem(at: destURL)
        try fm.moveItem(at: partURL, to: destURL)
    }

    /// Raw HTTP/1.1 downloader for Elegoo CC2 `:80/download` using `LanBlockingSocket`.
    /// Handles stock firmware's dual `Content-Length` + `Transfer-Encoding: chunked` headers (RFC 9112 §6.3)
    /// and bounds header reads with `headerTimeoutSeconds` so silent missing/mid-print files fail fast.
    public static func cc2HttpDownload(
        host: String,
        port: UInt16 = 80,
        token: String,
        remotePath: String,
        destURL: URL,
        expectedBytes: Int64? = nil,
        headerTimeoutSeconds: TimeInterval = 6,
        bodyTimeoutSeconds: TimeInterval = 20,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LanPrinterError.message("Invalid port.")
        }
        let encodedName = percentEncodeRfc3986(remotePath)
        let encodedToken = percentEncodeRfc3986(token)
        let path = "/download?X-Token=\(encodedToken)&file_name=\(encodedName)"
        let hostHeader = port == 80 ? host : "\(host):\(port)"

        let sock = LanBlockingSocket(host: host, port: nwPort, useTLS: false, connectTimeoutSeconds: 5)
        defer { sock.close() }
        try await sock.connect()

        let reqStr = "GET \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nConnection: close\r\n\r\n"
        try sock.write(Data(reqStr.utf8))

        var buf = Data()
        func readLine(timeout: TimeInterval) throws -> String? {
            let nl = Data([0x0A])
            while true {
                if let r = buf.range(of: nl) {
                    let lineData = Data(buf[..<r.lowerBound])
                    buf.removeSubrange(..<r.upperBound)
                    var s = String(data: lineData, encoding: .ascii) ?? ""
                    if s.hasSuffix("\r") { s.removeLast() }
                    return s
                }
                let more = try sock.readSome(maxBytes: 65536, timeoutSeconds: timeout)
                if more.isEmpty {
                    if buf.isEmpty { return nil }
                    let s = String(data: buf, encoding: .ascii) ?? ""
                    buf.removeAll()
                    return s.trimmingCharacters(in: .newlines)
                }
                buf.append(more)
            }
        }
        func readExact(_ count: Int, timeout: TimeInterval) throws -> Data {
            while buf.count < count {
                let more = try sock.readSome(maxBytes: max(65536, count - buf.count), timeoutSeconds: timeout)
                if more.isEmpty { throw LanPrinterError.message(String(localized: "Connection closed while downloading.")) }
                buf.append(more)
            }
            let out = Data(buf.prefix(count))
            buf.removeFirst(count)
            return out
        }

        let statusLine: String
        do {
            guard let sl = try readLine(timeout: headerTimeoutSeconds) else {
                throw LanPrinterError.message(String(localized: "Video is unavailable — wait if a print is running, or it may have been deleted on the printer."))
            }
            statusLine = sl
        } catch {
            throw LanPrinterError.message(String(localized: "Video is unavailable — wait if a print is running, or it may have been deleted on the printer."))
        }

        let parts = statusLine.split(separator: " ")
        let statusCode = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        var headers: [String: String] = [:]
        while let line = try readLine(timeout: headerTimeoutSeconds) {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = headers[k].map { "\($0), \(v)" } ?? v
            }
        }
        guard statusCode == 200 else {
            if statusCode == 404 {
                throw LanPrinterError.message(String(localized: "Video is unavailable — wait if a print is running, or it may have been deleted on the printer."))
            }
            throw LanPrinterError.message("HTTP \(statusCode)")
        }

        let contentLength = headers["content-length"].flatMap { Int64($0) }.flatMap { $0 > 0 ? $0 : nil }
        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        let progressTotal = contentLength ?? expectedBytes

        let fm = FileManager.default
        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = destURL.appendingPathExtension("part")
        fm.createFile(atPath: partURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: partURL)
        var written: Int64 = 0

        do {
            if isChunked {
                while let sizeLine = try readLine(timeout: bodyTimeoutSeconds) {
                    let hex = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                    if hex.isEmpty { continue }
                    guard let chunkSize = Int(hex, radix: 16) else {
                        throw LanPrinterError.message("Invalid chunk size: \(hex)")
                    }
                    if chunkSize == 0 { break }
                    var remaining = chunkSize
                    while remaining > 0 {
                        let take = min(remaining, 65536)
                        let data = try readExact(take, timeout: bodyTimeoutSeconds)
                        try fh.write(contentsOf: data)
                        remaining -= data.count
                        written += Int64(data.count)
                        onProgress(written, progressTotal)
                    }
                    _ = try readLine(timeout: bodyTimeoutSeconds)
                }
            } else {
                var remaining = contentLength
                while remaining == nil || remaining! > 0 {
                    if !buf.isEmpty {
                        let take = remaining.map { min(Int($0), buf.count) } ?? buf.count
                        let slice = Data(buf.prefix(take))
                        buf.removeFirst(take)
                        try fh.write(contentsOf: slice)
                        written += Int64(slice.count)
                        if let r = remaining { remaining = r - Int64(slice.count) }
                        onProgress(written, progressTotal)
                        continue
                    }
                    do {
                        let more = try sock.readSome(maxBytes: 65536, timeoutSeconds: bodyTimeoutSeconds)
                        if more.isEmpty { break }
                        buf.append(more)
                    } catch {
                        if remaining == nil && written > 0 { break }
                        throw error
                    }
                }
            }
            try fh.close()
        } catch {
            try? fh.close()
            try? fm.removeItem(at: partURL)
            throw error
        }

        guard written > 0 else {
            try? fm.removeItem(at: partURL)
            throw LanPrinterError.message(String(localized: "Downloaded video was empty."))
        }
        try? fm.removeItem(at: destURL)
        try fm.moveItem(at: partURL, to: destURL)
    }
}

private final class TimelapseStringQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    var isEmpty: Bool { lock.withLock { items.isEmpty } }

    func push(_ s: String) {
        lock.withLock { items.append(s) }
    }

    func pop() -> String? {
        lock.withLock { items.isEmpty ? nil : items.removeFirst() }
    }
}
