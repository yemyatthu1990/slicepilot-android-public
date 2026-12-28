//
//  Cc2CommunityApi.swift
//
//  Port of `Cc2CommunityApi.kt`: the web service that the community firmware for the Centauri Carbon 2
//  (github.com/Neme77/centauri-carbon-2-community) runs next to Elegoo's own MQTT service.
//  Elegoo's firmware has no command to skip an object and nothing listening on this port.
//

import Foundation

public struct Cc2CommunityApi: Sendable {
    struct Objects: Sendable {
        var objects: [PrintObject] = []
        var excluded: Set<String> = []
        var current: String?
    }

    /// `busy`: the printer runs one command at a time, and a filament change holds the next one up for a minute or two.
    enum SkipReply: Sendable { case accepted, busy, refused, noAnswer }

    /// Serial numbers of the printers that were found to run this firmware. Kept after the connection
    /// ends, for the files that are sliced later.
    private static let known = LockedBox<Set<String>>([])

    public static func runs(onSerial serial: String?) -> Bool {
        guard let serial, !serial.isEmpty else { return false }
        return known.get().contains(serial)
    }

    static func remember(serial: String, runs: Bool) {
        known.update { if runs { $0.insert(serial) } else { $0.remove(serial) } }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()

    let ip: String
    var port = 8081

    /// Whether the printer can skip objects with this firmware; nil when nothing answered.
    func canSkipObjects() async -> Bool? {
        guard let (code, body) = await call("/api/v1/system/info") else { return nil }
        return code == 200 && Self.parseCanSkipObjects(body)
    }

    /// The objects of the running print; nil while the printer can't tell (it answers 503 as a print starts).
    func objects() async -> Objects? {
        guard let (code, body) = await call("/api/exclude-objects"), code == 200 else { return nil }
        return Self.parseObjects(body)
    }

    /// Asks the printer to skip an object. "Accepted" only means that the command is on its way.
    func skipObject(_ name: String) async -> SkipReply {
        guard let (code, body) = await call("/api/control", post: "object:exclude:\(name)") else { return .noAnswer }
        if (200...299).contains(code) { return .accepted }
        return code == 409 && String(decoding: body, as: UTF8.self).contains("Another command is running") ? .busy : .refused
    }

    private func call(_ path: String, post: String? = nil) async -> (Int, Data)? {
        guard let url = URL(string: "http://\(ip):\(port)\(path)") else { return nil }
        var request = URLRequest(url: url)
        if let post {
            request.httpMethod = "POST"
            request.httpBody = Data(post.utf8)
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "X-CC2-Request")
        }
        guard let (data, response) = try? await Self.session.data(for: request),
              let code = (response as? HTTPURLResponse)?.statusCode
        else { return nil }
        return (code, data)
    }

    static func parseCanSkipObjects(_ body: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return json["platform"] as? String == "cc2-community"
            // Changes that break this version get another address and number.
            && ModelBrowserHTTP.intValue(json["api_version"]) == 1
            && (json["capabilities"] as? [String: Any])?["object_exclusion"] as? Bool == true
    }

    static func parseObjects(_ body: Data) -> Objects? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let result = json["result"] as? [String: Any] ?? json
        let status = result["status"] as? [String: Any] ?? result
        guard let state = status["exclude_object"] as? [String: Any] else { return nil }
        var parsed = PrintStatus()
        LanStatusMerger.mergeExcludeObject(state, into: &parsed)
        // The command only carries the name, so two objects with one name can't be told apart.
        let count = Dictionary(parsed.objects.map { ($0.name, 1) }, uniquingKeysWith: +)
        return Objects(
            objects: parsed.objects.filter { count[$0.name] == 1 },
            excluded: parsed.excludedObjects,
            current: parsed.currentObject?.isEmpty == false ? parsed.currentObject : nil
        )
    }
}
