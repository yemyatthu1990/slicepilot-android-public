//
//  MakerworldCustomizer.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/repo/MakerworldCustomizer.kt`.
//  Handles MakerWorld Parametric Model Maker (OpenSCAD): loading source, submitting & polling
//  `creation-executor-service/scad/modelv2`, downloading STL/OBJ/3MF output, unwrapping
//  MakerWorld's 80-byte `MW 1.0` container header, and converting OBJ -> binary STL.
//

import Foundation

public enum MakerworldCustomizerError: LocalizedError, Sendable {
    case message(String)
    public var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

public struct MakerworldRenderJob: Hashable, Sendable {
    public let id: String
    public let objUrl: String?
    public let stlUrl: String?
    public let mtlUrl: String?

    public init(id: String, objUrl: String?, stlUrl: String? = nil, mtlUrl: String? = nil) {
        self.id = id
        self.objUrl = objUrl
        self.stlUrl = stlUrl
        self.mtlUrl = mtlUrl
    }
}

public final class MakerworldCustomizer: @unchecked Sendable {
    private static let site = "https://makerworld.com"
    private static let gateway = "https://api.bambulab.com/v1"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    private static let bambuTokenKey = "slicepilot.bambu_access_token"
    private static let bambuRefreshKey = "slicepilot.bambu_refresh_token"
    private static let bambuUidKey = "slicepilot.bambu_uid"
    private static let webCookiesKey = "slicepilot.mw_web_cookies"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var accessToken: String {
        defaults.string(forKey: Self.bambuTokenKey) ?? ""
    }

    public var signedIn: Bool {
        !accessToken.isEmpty
    }

    public var webCookies: String? {
        defaults.string(forKey: Self.webCookiesKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func setWebCookies(_ cookie: String) {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        defaults.set(trimmed, forKey: Self.webCookiesKey)
    }

    public func cacheScad(for info: ParametricInfo, text: String) {
        defaults.set(text, forKey: scadCacheKey(info))
    }

    public func cachedScad(for info: ParametricInfo) -> String? {
        defaults.string(forKey: scadCacheKey(info)).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func cachePayload(for info: ParametricInfo, body: String) {
        defaults.set(body, forKey: payloadCacheKey(info))
    }

    public func cachedPayload(for info: ParametricInfo) -> String? {
        defaults.string(forKey: payloadCacheKey(info)).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func scadCacheKey(_ info: ParametricInfo) -> String {
        "slicepilot.mw_scad.\(info.designId).\(info.unikey)"
    }

    private func payloadCacheKey(_ info: ParametricInfo) -> String {
        "slicepilot.mw_pmm_payload.\(info.designId).\(info.unikey)"
    }

    // MARK: - Loading OpenSCAD Source

    public func loadScad(info: ParametricInfo) async -> String? {
        guard info.modelType == "scad" else { return nil }
        if let cached = cachedScad(for: info), Self.looksLikeScad(cached) {
            return cached
        }
        if info.modelUrl.hasPrefix("http"),
           let text = try? await getRaw(urlString: info.modelUrl, html: false),
           Self.looksLikeScad(text) {
            return text
        }
        if let signed = try? await signModelFile(info: info),
           let text = try? await getRaw(urlString: signed, html: false),
           Self.looksLikeScad(text) {
            return text
        }
        if let raw = try? await authed(method: "GET", urlString: "\(Self.site)/api/v1/design-service/design/\(info.designId)", body: nil),
           let data = raw.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let ext = obj["designExtension"] as? [String: Any],
           let files = ext["model_files"] as? [[String: Any]] {
            for f in files {
                let mu = ModelBrowserHTTP.stringValue(f["modelUrl"]) ?? ""
                let ukey = ModelBrowserHTTP.stringValue(f["unikey"]) ?? ""
                let mtype = ModelBrowserHTTP.stringValue(f["modelType"]) ?? ""
                let matchesKey = info.unikey.isEmpty || ukey == info.unikey
                if mtype == "scad", matchesKey, mu.hasPrefix("http"),
                   let text = try? await getRaw(urlString: mu, html: false),
                   Self.looksLikeScad(text) {
                    return text
                }
            }
        }
        if let makeId = await makeIdFor(info: info) {
            if let h = try? await authed(method: "GET", urlString: "\(Self.gateway)/creation-executor-service/my/scad/history?makeId=\(makeId)", body: nil),
               let scad = Self.findScadInJSON(h) {
                return scad
            }
            if let mk = try? await authed(method: "GET", urlString: "\(Self.gateway)/creation-service/my/make/\(makeId)", body: nil),
               let scad = Self.findScadInJSON(mk) {
                return scad
            }
        }
        return await fetchScadSource(designId: info.designId, unikey: info.unikey, modelName: info.modelName)
    }

    // MARK: - Render via `scad/modelv2`

    public func render(
        scad: String,
        info: ParametricInfo,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> MakerworldRenderJob {
        onStatus("Submitting to MakerWorld…")
        let makeId = await makeIdFor(info: info)
        if info.isProtected, let makeId {
            await saveCustomization(makeId: makeId, paramsJson: Self.paramsJsonFromScad(scad))
        }

        let freshScad = "\(scad)\n// generated \(Int64(Date().timeIntervalSince1970 * 1000))\n"
        let encodedCode = Data(freshScad.utf8).base64EncodedString()
        let baseFlags = "--backend=manifold\n--enable=fast-csg\n--enable=textmetrics\n--enable=roof\n--colorscheme=AllWhite"
        let encodedParams = Data(baseFlags.utf8).base64EncodedString()

        var payload: [String: Any]
        if info.isProtected,
           let cached = cachedPayload(for: info),
           let d = cached.data(using: .utf8),
           var parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            parsed["code"] = encodedCode
            parsed["params"] = encodedParams
            payload = parsed
        } else if info.isProtected {
            payload = [
                "code": encodedCode,
                "params": encodedParams,
                "type": "obj",
                "color": "#ffffff",
                "designId": Int64(info.designId) ?? info.designId,
                "isClosedSource": true,
                "uniqueKey": info.unikey,
            ]
        } else {
            payload = [
                "code": encodedCode,
                "params": encodedParams,
                "type": "stl",
                "color": "#ffffff",
                "designId": Int64(info.designId) ?? info.designId,
                "isClosedSource": false,
                "uniqueKey": info.unikey,
            ]
        }

        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        let bodyStr = String(data: bodyData, encoding: .utf8) ?? "{}"
        let submitText = try await authed(
            method: "POST",
            urlString: "\(Self.gateway)/creation-executor-service/scad/modelv2",
            body: bodyStr
        )
        guard let submitData = submitText.data(using: .utf8),
              let submitObj = (try? JSONSerialization.jsonObject(with: submitData)) as? [String: Any]
        else {
            throw MakerworldCustomizerError.message("Unexpected response from MakerWorld customizer.")
        }

        if let immediate = Self.parseJobFromResponse(submitObj),
           (immediate.stlUrl != nil || immediate.objUrl != nil) {
            return immediate
        }

        guard let jobId = ModelBrowserHTTP.stringValue(submitObj["id"])
                ?? ModelBrowserHTTP.stringValue(submitObj["taskId"]),
              !jobId.isEmpty
        else {
            let msg = ModelBrowserHTTP.stringValue(submitObj["message"]) ?? "MakerWorld did not start a render job."
            throw MakerworldCustomizerError.message(msg)
        }

        onStatus("Generating customized 3D model…")
        for attempt in 0..<60 {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(attempt < 5 ? 1200 : 2000))
            let pollText = try await authed(
                method: "GET",
                urlString: "\(Self.gateway)/creation-executor-service/scad/modelv2?id=\(ModelBrowserHTTP.urlEncode(jobId))",
                body: nil
            )
            guard let pd = pollText.data(using: .utf8),
                  let pobj = (try? JSONSerialization.jsonObject(with: pd)) as? [String: Any]
            else { continue }

            let status = (ModelBrowserHTTP.stringValue(pobj["status"]) ?? "").lowercased()
            if status == "success" || status == "done" || status == "completed" {
                if let job = Self.parseJobFromResponse(pobj), (job.stlUrl != nil || job.objUrl != nil) {
                    return job
                }
            } else if status == "failed" || status == "error" {
                let err = ModelBrowserHTTP.stringValue(pobj["error"])
                    ?? ModelBrowserHTTP.stringValue(pobj["message"])
                    ?? "MakerWorld failed to generate this model."
                throw MakerworldCustomizerError.message(err)
            }
            onStatus("Generating customized 3D model… (\(attempt * 2)s)")
        }
        throw MakerworldCustomizerError.message("MakerWorld customizer timed out. Please try again.")
    }

    // MARK: - Download + Unwrap + OBJ -> Binary STL

    public func downloadResult(job: MakerworldRenderJob, stem: String) async throws -> URL {
        let downloadUrl: String
        let isObj: Bool
        if let stl = job.stlUrl, stl.hasPrefix("http") {
            downloadUrl = stl
            isObj = false
        } else if let obj = job.objUrl, obj.hasPrefix("http") {
            downloadUrl = obj
            isObj = true
        } else {
            throw MakerworldCustomizerError.message("No downloadable 3D mesh URL returned by MakerWorld.")
        }

        guard let url = URL(string: downloadUrl) else {
            throw MakerworldCustomizerError.message("Invalid generated model URL.")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let c = webCookies { req.setValue(c, forHTTPHeaderField: "Cookie") }
        let (rawData, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !rawData.isEmpty else {
            throw MakerworldCustomizerError.message("Failed to download customized 3D mesh.")
        }

        let unwrapped = Self.unwrapMakerWorldContainer(rawData)
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeStem = stem.replacingOccurrences(of: #"[^A-Za-z0-9._-]"#, with: "_", options: .regularExpression)
        let baseName = safeStem.isEmpty ? "customized" : String(safeStem.prefix(48))
        let ts = Int(Date().timeIntervalSince1970)

        let finalData: Data
        let ext: String
        let looksLikeZip = unwrapped.count >= 4 && unwrapped[0] == 0x50 && unwrapped[1] == 0x4B
        if looksLikeZip {
            finalData = unwrapped
            ext = "3mf"
        } else if isObj || Self.looksLikeObj(unwrapped) {
            guard let objText = String(data: unwrapped, encoding: .utf8),
                  let stlBytes = Self.objToStlBytes(objText)
            else {
                throw MakerworldCustomizerError.message("Could not convert MakerWorld OBJ mesh to STL.")
            }
            finalData = stlBytes
            ext = "stl"
        } else {
            finalData = unwrapped
            ext = "stl"
        }

        let outURL = dir.appendingPathComponent("\(baseName)_custom_\(ts).\(ext)")
        try finalData.write(to: outURL, options: .atomic)
        return outURL
    }

    /// Parses a `scad/modelv2` JSON response captured by `MakerWorldWebViewScreen`.
    public static func parseJobFromJSONString(_ text: String) -> MakerworldRenderJob? {
        guard let d = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        else { return nil }
        return parseJobFromResponse(obj)
    }

    private static func parseJobFromResponse(_ obj: [String: Any]) -> MakerworldRenderJob? {
        let dataObj = (obj["data"] as? [String: Any]) ?? obj
        let id = ModelBrowserHTTP.stringValue(dataObj["id"]) ?? ModelBrowserHTTP.stringValue(obj["id"]) ?? UUID().uuidString
        let stl = ModelBrowserHTTP.stringValue(dataObj["stlUrl"])
            ?? ModelBrowserHTTP.stringValue(dataObj["stl_url"])
            ?? ModelBrowserHTTP.stringValue(dataObj["threemfUrl"])
        let objUrl = ModelBrowserHTTP.stringValue(dataObj["objUrl"])
            ?? ModelBrowserHTTP.stringValue(dataObj["obj_url"])
        let mtl = ModelBrowserHTTP.stringValue(dataObj["mtlUrl"])
        guard (stl?.hasPrefix("http") == true) || (objUrl?.hasPrefix("http") == true) else { return nil }
        return MakerworldRenderJob(id: id, objUrl: objUrl, stlUrl: stl, mtlUrl: mtl)
    }

    // MARK: - Private Network Helpers

    private func authed(method: String, urlString: String, body: String?) async throws -> String {
        let tok = accessToken
        guard !tok.isEmpty else {
            throw MakerworldCustomizerError.message("Sign in with your Bambu Lab account to customize this model.")
        }
        guard let url = URL(string: urlString) else {
            throw MakerworldCustomizerError.message("Invalid MakerWorld URL.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 45
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue("MakerWorld", forHTTPHeaderField: "x-bbl-client-name")
        req.setValue("web", forHTTPHeaderField: "x-bbl-client-type")
        req.setValue("makerworld", forHTTPHeaderField: "x-bbl-app-source")
        req.setValue("en-US", forHTTPHeaderField: "x-bbl-language")
        req.setValue("true", forHTTPHeaderField: "x-bbl-region-global")
        if let c = webCookies { req.setValue(c, forHTTPHeaderField: "Cookie") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body.utf8)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        if code == 401 || code == 403 {
            throw MakerworldCustomizerError.message("MakerWorld refused the request (HTTP \(code)). Sign in again with your Bambu Lab account.")
        }
        guard (200...299).contains(code) else {
            throw MakerworldCustomizerError.message("MakerWorld returned HTTP \(code).")
        }
        return text
    }

    private func getRaw(urlString: String, html: Bool) async throws -> String {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 35
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(html ? "text/html" : "*/*", forHTTPHeaderField: "Accept")
        if let c = webCookies { req.setValue(c, forHTTPHeaderField: "Cookie") }
        if !accessToken.isEmpty && urlString.hasPrefix(Self.site) {
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else { throw URLError(.badServerResponse) }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func signModelFile(info: ParametricInfo) async throws -> String? {
        let q = "key=\(ModelBrowserHTTP.urlEncode(info.unikey))"
            + "&modelFileName=\(ModelBrowserHTTP.urlEncode(info.modelFileName))"
            + "&modelType=scad&type=preview"
            + "&modelName=\(ModelBrowserHTTP.urlEncode(info.modelName))"
            + "&dirName=\(ModelBrowserHTTP.urlEncode(info.dirName))"
        let body = try await authed(method: "GET", urlString: "\(Self.site)/api/v1/design-service/design/\(info.designId)/model?\(q)", body: nil)
        guard let d = body.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let url = ModelBrowserHTTP.stringValue(obj["url"]),
              url.hasPrefix("http")
        else { return nil }
        return url
    }

    private func makeIdFor(info: ParametricInfo) async -> String? {
        if let raw = try? await authed(method: "GET", urlString: "\(Self.gateway)/creation-service/scad/gethistoryid?uniqueKey=\(ModelBrowserHTTP.urlEncode(info.unikey))", body: nil),
           let d = raw.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let id = ModelBrowserHTTP.stringValue(obj["makeId"]) ?? ModelBrowserHTTP.stringValue(obj["id"]),
           !id.isEmpty {
            return id
        }
        let bodyStr = #"{"uniqueKey":"\#(info.unikey)","category":6}"#
        if let raw = try? await authed(method: "POST", urlString: "\(Self.gateway)/creation-service/my/createfromdesign/\(info.designId)", body: bodyStr),
           let d = raw.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let id = ModelBrowserHTTP.stringValue(obj["makeId"]) ?? ModelBrowserHTTP.stringValue(obj["id"]),
           !id.isEmpty {
            return id
        }
        return nil
    }

    private func saveCustomization(makeId: String, paramsJson: String) async {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        let entry: [String: Any] = [
            "isCollected": false,
            "name": fmt.string(from: Date()),
            "time": Int64(Date().timeIntervalSince1970 * 1000),
            "params": paramsJson,
        ]
        guard let mergedData = try? JSONSerialization.data(withJSONObject: [entry]),
              let mergedStr = String(data: mergedData, encoding: .utf8)
        else { return }
        let makeVal: Any = Int64(makeId) ?? makeId
        let reqObj: [String: Any] = ["makeId": makeVal, "history": mergedStr]
        guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
              let reqStr = String(data: reqData, encoding: .utf8)
        else { return }
        _ = try? await authed(method: "PUT", urlString: "\(Self.gateway)/creation-executor-service/my/scad/history", body: reqStr)
    }

    private func fetchScadSource(designId: String, unikey: String, modelName: String) async -> String? {
        let url = "\(Self.site)/en/makerlab/parametricModelMaker?designId=\(designId)"
            + "&modelName=\(ModelBrowserHTTP.urlEncode(modelName))&protected=true&unikey=\(ModelBrowserHTTP.urlEncode(unikey))"
        guard let html = try? await getRaw(urlString: url, html: true) else { return nil }
        for pattern in [#""scadContent":"((?:\\.|[^"\\])*)""#, #""scad":"((?:\\.|[^"\\])*)""#] {
            if let re = try? NSRegularExpression(pattern: pattern),
               let m = re.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
               let r = Range(m.range(at: 1), in: html) {
                let literal = "\"\(html[r])\""
                if let d = literal.data(using: .utf8),
                   let decoded = (try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed)) as? String,
                   Self.looksLikeScad(decoded) {
                    return decoded
                }
            }
        }
        return nil
    }

    private static func paramsJsonFromScad(_ scad: String) -> String {
        var dict: [String: Any] = [:]
        for p in ScadCustomizer.parse(scad) where p.isVisibleInForm {
            switch p.kind {
            case .bool: dict[p.name] = p.boolValue
            case .text: dict[p.name] = ScadCustomizer.unquoteScadString(p.value)
            case .slider, .number: dict[p.name] = Double(p.value) ?? p.value
            case .choice(_, let quoted): dict[p.name] = quoted ? ScadCustomizer.unquoteScadString(p.value) : (Double(p.value) ?? p.value)
            case .raw: break
            }
        }
        guard let d = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: d, encoding: .utf8)
        else { return "{}" }
        return s
    }

    private static func looksLikeScad(_ text: String) -> Bool {
        guard text.count >= 40 else { return false }
        let head = String(text.prefix(64))
        if head.hasPrefix("MW 1.0") { return false }
        if head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") { return false }
        return text.contains("=") && text.contains(";")
    }

    private static func findScadInJSON(_ raw: String) -> String? {
        guard let d = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d)
        else { return nil }
        func scan(_ v: Any) -> String? {
            if let s = v as? String, s.count > 100, looksLikeScad(s) { return s }
            if let dict = v as? [String: Any] {
                for val in dict.values { if let hit = scan(val) { return hit } }
            }
            if let arr = v as? [Any] {
                for val in arr { if let hit = scan(val) { return hit } }
            }
            return nil
        }
        return scan(obj)
    }

    private static func looksLikeObj(_ data: Data) -> Bool {
        guard let head = String(data: data.prefix(512), encoding: .utf8) else { return false }
        return head.contains("\nv ") || head.hasPrefix("v ") || head.contains("mtllib ")
    }

    /// Unwraps MakerWorld's 80-byte `MW 1.0 ...` container header (`MakerworldCustomizer.kt:unwrapMakerWorldContainer`).
    public static func unwrapMakerWorldContainer(_ data: Data) -> Data {
        guard data.count >= 84,
              let prefix = String(data: data.prefix(3), encoding: .ascii),
              prefix == "MW "
        else { return data }

        let triCount = UInt32(data[80])
            | (UInt32(data[81]) << 8)
            | (UInt32(data[82]) << 16)
            | (UInt32(data[83]) << 24)
        if triCount > 0 && UInt64(84) + UInt64(triCount) * 50 == UInt64(data.count) {
            return data
        }
        let body = data.subdata(in: 80..<data.count)
        let trimmed = (String(data: body, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("outer loop") {
            return Data(("solid Model\nfacet normal 0 0 0\n" + trimmed).utf8)
        } else if trimmed.hasPrefix("vertex ") {
            return Data(("solid Model\nfacet normal 0 0 0\nouter loop\n" + trimmed).utf8)
        } else if trimmed.hasPrefix("facet ") {
            return Data(("solid Model\n" + trimmed).utf8)
        }
        return body
    }

    /// Converts Wavefront OBJ text to binary STL bytes (`MakerworldCustomizer.kt:objToStlBytes`).
    public static func objToStlBytes(_ obj: String) -> Data? {
        var verts: [(Float, Float, Float)] = []
        verts.reserveCapacity(4096)
        var faces: [(Int, Int, Int)] = []
        faces.reserveCapacity(4096)

        for rawLine in obj.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("v ") || line.hasPrefix("v\t") {
                let parts = line.dropFirst().split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 3,
                      let x = Float(parts[0]), let y = Float(parts[1]), let z = Float(parts[2])
                else { continue }
                verts.append((x, y, z))
            } else if line.hasPrefix("f ") || line.hasPrefix("f\t") {
                let tokens = line.dropFirst().split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tokens.count >= 3 else { continue }
                var idx: [Int] = []
                idx.reserveCapacity(tokens.count)
                var valid = true
                for tok in tokens {
                    let first = tok.split(separator: "/").first.map(String.init) ?? ""
                    guard let rawIdx = Int(first) else { valid = false; break }
                    let resolved = rawIdx < 0 ? verts.count + rawIdx + 1 : rawIdx
                    guard resolved >= 1 && resolved <= verts.count else { valid = false; break }
                    idx.append(resolved - 1)
                }
                guard valid else { continue }
                for i in 1..<(idx.count - 1) {
                    faces.append((idx[0], idx[i], idx[i + 1]))
                }
            }
        }
        guard !verts.isEmpty, !faces.isEmpty else { return nil }

        var out = Data(capacity: 84 + faces.count * 50)
        out.append(Data(count: 80))
        var countLE = UInt32(faces.count).littleEndian
        withUnsafeBytes(of: &countLE) { out.append(contentsOf: $0) }

        @inline(__always)
        func appendFloat(_ v: Float) {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }

        var zeroAttr: UInt16 = 0
        for (i0, i1, i2) in faces {
            let v0 = verts[i0], v1 = verts[i1], v2 = verts[i2]
            let ux = v1.0 - v0.0, uy = v1.1 - v0.1, uz = v1.2 - v0.2
            let wx = v2.0 - v0.0, wy = v2.1 - v0.1, wz = v2.2 - v0.2
            var nx = uy * wz - uz * wy
            var ny = uz * wx - ux * wz
            var nz = ux * wy - uy * wx
            let len = (nx * nx + ny * ny + nz * nz).squareRoot()
            if len > 1e-6 { nx /= len; ny /= len; nz /= len }
            appendFloat(nx); appendFloat(ny); appendFloat(nz)
            appendFloat(v0.0); appendFloat(v0.1); appendFloat(v0.2)
            appendFloat(v1.0); appendFloat(v1.1); appendFloat(v1.2)
            appendFloat(v2.0); appendFloat(v2.1); appendFloat(v2.2)
            withUnsafeBytes(of: &zeroAttr) { out.append(contentsOf: $0) }
        }
        return out
    }
}
