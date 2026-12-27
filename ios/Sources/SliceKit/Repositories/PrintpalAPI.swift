import Foundation

// MARK: - PrintPal API (`repo/PrintpalApi.kt`)

/// PrintPal (printpal.io) community library, all anonymous:
///
/// - search: the public MCP endpoint (`POST /mcp`, JSON-RPC `tools/call search_3d_models`), the
///   only keyword search that answers JSON. `limit` tops out at 30 and there is no offset, so a
///   search is one page.
/// - popular: `/model/get_explore_models?selectedTab=Popular&startIdx=N`, 9 rows per call.
/// - detail: the model page's schema.org `3DModel` JSON-LD plus its Quill description block, and
///   the MCP `fetch` tool for the file format the page never names.
/// - download: `/model/download/<uid>` answers `{link, filename}` with an S3 link valid for an hour,
///   so it is resolved at click time from a `printpal://file/<uid>` reference.
///
/// Paid models (`const price = N` > 0, or `isAccessibleForFree: false`) are listed without files.
enum PrintpalAPI {
    private static let base = "https://printpal.io"
    private static let searchLimit = 30
    private static let explorePage = 9
    private static let sliceable: Set<String> = ["stl", "3mf", "zip"]
    private static let thumbWidth = 512
    private static let galleryWidth = 1280
    private static let cdn = "https://cdn.printpal.io/"

    /// Model images are stored as uploaded (3000 px PNGs of ~6 MB are common), so they go through
    /// the CDN's Cloudflare resizer: `cdn-cgi/image/width=512/models/x.png` answers ~40 KB.
    static func resized(_ url: String, width: Int) -> String {
        guard url.hasPrefix(cdn), !url.hasPrefix(cdn + "cdn-cgi/") else { return url }
        return cdn + "cdn-cgi/image/width=\(width)/" + url.dropFirst(cdn.count)
    }

    static func search(_ q: String, page: Int = 1) async throws -> [ModelListing] {
        guard page <= 1 else { return [] }
        let result = try await callTool("search_3d_models", arguments: ["query": q, "limit": searchLimit])
        let rows = result["results"] as? [[String: Any]] ?? []
        return rows.compactMap { o in
            guard let uid = ModelBrowserHTTP.stringValue(o["uid"]) else { return nil }
            return ModelListing(
                source: ModelSource.printpal.rawValue,
                id: uid,
                name: ModelBrowserHTTP.stringValue(o["title"]) ?? String(localized: "Untitled"),
                author: ModelBrowserHTTP.stringValue(o["author"]),
                thumbnailUrl: ModelBrowserHTTP.stringValue(o["thumbnail_url"]).flatMap { $0.hasPrefix("http") ? resized($0, width: thumbWidth) : nil }
            )
        }
    }

    static func popular(page: Int = 1) async throws -> [ModelListing] {
        let start = max(page - 1, 0) * explorePage
        let json = try await ModelBrowserHTTP.getJSONObject(
            urlString: "\(base)/model/get_explore_models?startIdx=\(start)&selectedTab=Popular"
        )
        return parseExploreRows(json["rows"] as? [[String: Any]] ?? [])
    }

    static func parseExploreRows(_ rows: [[String: Any]]) -> [ModelListing] {
        rows.compactMap { o in
            guard let uid = ModelBrowserHTTP.stringValue(o["uid"]) else { return nil }
            return ModelListing(
                source: ModelSource.printpal.rawValue,
                id: uid,
                name: ModelBrowserHTTP.stringValue(o["title"]) ?? String(localized: "Untitled"),
                author: ModelBrowserHTTP.stringValue(o["display_name"]) ?? ModelBrowserHTTP.stringValue(o["username"]),
                thumbnailUrl: ModelBrowserHTTP.stringValue(o["media"]).flatMap { $0.hasPrefix("http") ? resized($0, width: thumbWidth) : nil }
            )
        }
    }

    static func detail(_ listing: ModelListing) async throws -> ModelDetail {
        let (data, code) = try await ModelBrowserHTTP.getData(urlString: "\(base)/model/\(listing.id)")
        if code == 404 { throw ModelBrowserError.message(String(localized: "This PrintPal model is no longer available.")) }
        guard (200...299).contains(code) else { throw ModelBrowserError.message("HTTP \(code) from printpal.io") }
        let page = parseModelPage(String(decoding: data, as: UTF8.self))
        // The page never says what the one download file is; the MCP record does ("stl", "3mf", "zip").
        let format = (try? await callTool("fetch", arguments: ["id": "model:\(listing.id)"]))
            .flatMap { ($0["metadata"] as? [String: Any])?["file_formats"] as? String } ?? ""
        let name = page.name ?? listing.name
        let files: [ModelFile] = page.paid ? [] : [modelFile(uid: listing.id, title: name, formats: format)].compactMap { $0 }
        let paidNote = page.paid ? String(localized: "This is a paid model. Buy it on printpal.io to download it.") + "\n\n" : ""
        return ModelDetail(
            listing: ModelListing(
                source: listing.source,
                id: listing.id,
                name: name,
                author: page.author ?? listing.author,
                thumbnailUrl: listing.thumbnailUrl ?? page.images.first,
                downloads: page.downloads ?? listing.downloads
            ),
            description: (paidNote + page.description).trimmingCharacters(in: .whitespacesAndNewlines),
            images: page.images.isEmpty ? [listing.thumbnailUrl].compactMap { $0 } : page.images,
            likes: page.likes,
            published: page.published,
            files: files
        )
    }

    /// The one file a PrintPal model downloads as, or nil when its format can't be sliced.
    static func modelFile(uid: String, title: String, formats: String) -> ModelFile? {
        let candidates = formats
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            .map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
            .filter { !$0.isEmpty }
        let ext: String
        if candidates.contains(where: { sliceable.contains($0) }) {
            // Several formats come as one ZIP. So do several files of one format, but nothing says so
            // before the download: ModelBrowser goes by what it got.
            ext = candidates.count == 1 ? candidates[0] : "zip"
        } else if formats.trimmingCharacters(in: .whitespaces).isEmpty {
            // Unknown (empty fetch): STL is the library's usual upload. A known but unsupported
            // format (obj, glb) is left out rather than failing to open.
            ext = "stl"
        } else {
            return nil
        }
        var baseName = ModelBrowserHTTP.sanitizeFilename(title.trimmingCharacters(in: .whitespacesAndNewlines))
        if baseName.isEmpty { baseName = uid }
        return ModelFile(name: "\(baseName.prefix(80)).\(ext)", url: "printpal://file/\(uid)")
    }

    /// Fresh signed download URL for `uid` (valid one hour).
    static func downloadLink(uid: String) async throws -> String {
        let json = try await ModelBrowserHTTP.getJSONObject(urlString: "\(base)/model/download/\(uid)?")
        guard let link = ModelBrowserHTTP.stringValue(json["link"]), link.hasPrefix("http") else {
            throw ModelBrowserError.message(
                String(localized: "PrintPal returned no download link for this model.")
            )
        }
        return link
    }

    struct ModelPage {
        var name: String?
        var author: String?
        var description: String
        var images: [String]
        var likes: Int?
        var downloads: Int?
        var published: String?
        var paid: Bool
    }

    static func parseModelPage(_ html: String) -> ModelPage {
        let ld: [String: Any]? = matches(#"<script type="application/ld\+json">(.*?)</script>"#, in: html)
            .lazy
            .compactMap { block -> [String: Any]? in
                guard let d = block.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            }
            .first { ($0["@type"] as? String) == "3DModel" }

        let images = ((ld?["image"] as? [Any]) ?? [])
            .compactMap { $0 as? String }
            .filter { $0.hasPrefix("http") }
            .prefix(12)
            .map { resized($0, width: galleryWidth) }

        var likes: Int?
        var downloads: Int?
        for o in (ld?["interactionStatistic"] as? [[String: Any]]) ?? [] {
            guard let n = ModelBrowserHTTP.intValue(o["userInteractionCount"]), n >= 0 else { continue }
            switch (o["interactionType"] as? String)?.split(separator: "/").last.map(String.init) ?? "" {
            case "LikeAction": likes = n
            case "DownloadAction": downloads = n
            default: break
            }
        }

        // The Quill block keeps paragraphs and headings; the JSON-LD copy runs them together.
        let descHtml = matches(#"<div id="content" class="[^"]*model-description[^"]*">(.*?)</div>"#, in: html).first
            ?? (ld?["description"] as? String) ?? ""
        let price = matches(#"const price = ([0-9.]+)"#, in: html).first.flatMap(Double.init) ?? 0
        let notFree = (ld?["isAccessibleForFree"] as? Bool) == false
        let published = (ld?["datePublished"] as? String).map { String($0.prefix(10)) }

        return ModelPage(
            name: ModelBrowserHTTP.stringValue(ld?["name"]),
            author: ModelBrowserHTTP.stringValue((ld?["author"] as? [String: Any])?["name"]),
            description: ModelBrowserHTTP.stripHtml(descHtml),
            images: Array(images),
            likes: likes,
            downloads: downloads,
            published: published?.count == 10 ? published : nil,
            paid: price > 0 || notFree
        )
    }

    /// First capture group of every match of `pattern` (dot matches newlines).
    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return rx.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    /// Calls a read-only tool on PrintPal's public MCP endpoint and returns its structured result.
    private static func callTool(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": name, "arguments": arguments],
        ]
        let (data, code) = try await ModelBrowserHTTP.postJSON(urlString: "\(base)/mcp", body: body)
        guard (200...299).contains(code) else { throw ModelBrowserError.message("HTTP \(code) from printpal.io") }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ModelBrowserError.message("PrintPal: unexpected response.")
        }
        if let err = json["error"] as? [String: Any] {
            throw ModelBrowserError.message("PrintPal: \(ModelBrowserHTTP.stringValue(err["message"]) ?? "request failed")")
        }
        guard let result = json["result"] as? [String: Any] else { throw ModelBrowserError.message("PrintPal: empty response") }
        if (result["isError"] as? Bool) == true { throw ModelBrowserError.message("PrintPal: search failed") }
        return result["structuredContent"] as? [String: Any] ?? [:]
    }
}
