import Foundation

// MARK: - Cults3D (`repo/Cults3dApi.kt`)

/// Cults3D (cults3d.com), read from the site's own pages through `CultsWeb`. Its official API is no way
/// in: it wants the key of a Cults account, which must never be in an app. Browsing needs no account. A
/// free creation is downloaded through the user's own, and a paid one on its own page (`CultsPageScreen`).
public enum Cults3dAPI {
    /// How long a list may wait, unseen, for Cults' check to clear before a person is asked.
    private static let listPatience = 45.0

    /// The same for a model page, which the user is looking at a spinner for.
    private static let detailPatience = 8.0

    private static let popularKept = 6.0 * 3600

    static func search(_ q: String, page: Int = 1) async throws -> [ModelListing] {
        let words = ModelBrowserHTTP.urlEncode(q.trimmingCharacters(in: .whitespacesAndNewlines))
        return try await list("/en/search?q=\(words)&only_safe=true&page=\(page)")
    }

    /// The site's Popular page with its Free filter on, so everything in it can be sliced. Its start is
    /// kept for a while: the app opens on this list, and an unseen web page is a lot of work for each
    /// launch.
    static func popular(page: Int = 1) async throws -> [ModelListing] {
        let path = "/en/creations/popular?only_free=true&only_safe=true&page=\(page)"
        guard page == 1 else { return try await list(path) }
        let kept = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("cults-popular.json")
        if let saved = try? kept.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           (0...popularKept).contains(Date().timeIntervalSince(saved)),
           let answer = (try? JSONSerialization.jsonObject(with: Data(contentsOf: kept))) as? [String: Any] {
            return parseRows(answer)
        }
        // Starting a web view holds up the screen for a moment, so the rest of the home feed goes first.
        try await Task.sleep(for: .seconds(1))
        return try await list(path, keepIn: kept)
    }

    @MainActor
    private static func list(_ path: String, keepIn file: URL? = nil) async throws -> [ModelListing] {
        let answer = try await CultsWeb.read("list", path, patience: listPatience)
        let rows = parseRows(answer)
        if let file, !rows.isEmpty { try? JSONSerialization.data(withJSONObject: answer).write(to: file) }
        return rows
    }

    @MainActor
    static func detail(_ listing: ModelListing) async throws -> ModelDetail {
        try parseDetail(listing, await CultsWeb.read("model", listing.id, patience: detailPatience))
    }

    @MainActor
    static func savedModels() async throws -> [ModelListing] {
        try parseRows(await CultsWeb.savedModels(patience: detailPatience))
    }

    static func parseRows(_ answer: [String: Any]) -> [ModelListing] {
        (answer["rows"] as? [Any] ?? []).compactMap { row in
            guard let row = row as? [String: Any], let slug = text(row["slug"]) else { return nil }
            return ModelListing(
                source: ModelSource.cults3d.rawValue,
                id: slug,
                name: text(row["name"]) ?? String(localized: "Untitled"),
                // No author: Cults' own cards don't name the designer either.
                thumbnailUrl: text(row["image"]).flatMap { $0.hasPrefix("https://") ? $0 : nil },
                price: text(row["price"])
            )
        }
    }

    static func parseDetail(_ listing: ModelListing, _ o: [String: Any]) throws -> ModelDetail {
        guard let page = text(o["url"]), isCultsUrl(URL(string: page)) else {
            throw ModelBrowserError.message(String(localized: "This Cults model is no longer available."))
        }
        let author = text(o["author"])
        let price = text(o["price"])
        let free = price == nil && ModelBrowserHTTP.boolValue(o["free"])
        let images = (o["images"] as? [String] ?? []).filter { $0.hasPrefix("https://") }
        let tip = free && ModelBrowserHTTP.boolValue(o["tip"]) ? author : nil
        let description = [
            price.map { String(localized: "Paid model: \($0) on Cults. You can download it here once you own it.") },
            tip.map { String(localized: "The price is up to you: downloading here is free, and you can support \($0) on Cults3D.") },
            text(o["description"]),
            text(o["license"]),
        ]
        .compactMap { $0 }
        .joined(separator: "\n\n")
        var seen = Set<String>()
        let names = (o["files"] as? [String] ?? []).map(percentDecoded)
            .filter { ModelBrowserHTTP.isModelFile($0) && seen.insert($0).inserted }
        return ModelDetail(
            listing: ModelListing(
                source: listing.source, id: listing.id, name: text(o["name"]) ?? listing.name, author: author,
                thumbnailUrl: images.first ?? listing.thumbnailUrl, downloads: count(o["downloads"]), price: price
            ),
            description: description,
            images: images.isEmpty ? [listing.thumbnailUrl].compactMap { $0 } : images,
            likes: count(o["likes"]),
            published: text(o["published"]).map { String($0.prefix(10)) },
            files: names.map { ModelFile(name: $0, url: "\(fileRef)\(listing.id)/\(names.count == 1 ? "only" : "one-of")") },
            webDownloadUrl: free ? nil : page
        )
    }

    /// Stands for a file of a free creation; `ModelBrowser` turns it into a download when it is picked.
    static let fileRef = "cults3d://file/"

    /// The creation's slug, and whether the file is its only model file.
    static func parseFileRef(_ ref: String) -> (slug: String, only: Bool)? {
        guard ref.hasPrefix(fileRef) else { return nil }
        let parts = ref.dropFirst(fileRef.count).split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty ? (String(parts[0]), parts[1] == "only") : nil
    }

    /// True for https pages on cults3d.com itself or one of its subdomains.
    public static func isCultsUrl(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "cults3d.com" || host.hasSuffix(".cults3d.com")
    }

    /// "di%C5%9Fi.stl" as "dişi.stl": Cults encodes some names, also inside its ZIPs.
    static func percentDecoded(_ name: String) -> String { name.removingPercentEncoding ?? name }

    private static func text(_ any: Any?) -> String? { ModelBrowserHTTP.stringValue(any) }

    private static func count(_ any: Any?) -> Int? { ModelBrowserHTTP.intValue(any).flatMap { $0 >= 0 ? $0 : nil } }
}

// MARK: - Site ZIPs (`ModelBrowser.kt unwrapModelZip / extractFromModelZip`)

/// Sites with several files per model hand them out as one plain ZIP.
public enum ModelZip {
    private static let maxModelBytes = 1024 * 1024 * 1024

    /// The model inside the ZIP (3MF before STL, the largest first), or `file` itself when it already is
    /// a model file.
    static func unwrap(_ file: URL) throws -> URL {
        guard let entries = try entries(of: file) else { return file }
        // A 3MF is a ZIP too, with its mesh in a .model part.
        if entries.list.contains(where: { $0.name.lowercased().hasSuffix(".model") }) { return file }
        for ext in [".3mf", ".stl"] {
            let hits = entries.list.filter { $0.name.lowercased().hasSuffix(ext) }
            if let best = hits.max(by: { $0.uncompressedSize < $1.uncompressedSize }) {
                return try save(best, from: entries.zip, nextTo: file)
            }
        }
        throw withoutModel
    }

    /// The file called `wanted` from a site's "all files" ZIP. The names are compared by letters and
    /// digits only, since sites tidy up spaces and dashes when they pack. When it is the model's `only`
    /// file, a name that doesn't match is no reason to give up. A picked ZIP is unpacked in turn.
    static func extract(_ wanted: String, from archive: URL, only: Bool) throws -> URL {
        guard let entries = try entries(of: archive) else {
            guard only else { throw withoutModel }
            let out = archive.deletingLastPathComponent().appendingPathComponent(ModelBrowserHTTP.sanitizeFilename(wanted))
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.copyItem(at: archive, to: out)
            return out
        }
        func plain(_ name: String) -> String { String(name.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let zips = entries.list.filter { $0.name.lowercased().hasSuffix(".zip") }
        let entry = entries.list.first { fileName($0) == wanted }
            ?? entries.list.first { plain(fileName($0)) == plain(wanted) }
            ?? (only && zips.count == 1 ? zips.first : nil)
        if let entry { return try unwrap(save(entry, from: entries.zip, nextTo: archive)) }
        guard only else { throw withoutModel }
        return try unwrap(archive)
    }

    /// Separates a download's own reference from the file picked out of the ZIP it turned out to be.
    private static let inZip = "#in-zip/"

    /// The download `url` stands for, and which file of its ZIP, if one was picked.
    public static func splitRef(_ url: String) -> (origin: String, entry: String?) {
        guard let mark = url.range(of: inZip) else { return (url, nil) }
        return (String(url[..<mark.lowerBound]), String(url[mark.upperBound...]))
    }

    /// The models inside a downloaded ZIP, each as a file of `origin` to pick, or nil when `archive` is a
    /// model itself. What a site calls "x.stl" can be a ZIP, so only the content counts.
    static func models(in archive: URL, origin: String) throws -> [ModelFile]? {
        guard let entries = try entries(of: archive) else {
            guard try looksLikeStl(archive) else { throw unreadable }
            return nil
        }
        // A 3MF is a ZIP too, with its mesh in a .model part.
        if entries.list.contains(where: { $0.name.lowercased().hasSuffix(".model") }) { return nil }
        func base(_ entry: ZipArchiveReader.Entry) -> String { entry.name.split(separator: "/").last.map(String.init) ?? entry.name }
        let models = entries.list.filter {
            let name = base($0).lowercased()
            return !name.hasPrefix("._") && (name.hasSuffix(".stl") || name.hasSuffix(".3mf"))
        }
        guard !models.isEmpty else { throw withoutModel }
        let names = Dictionary(grouping: models, by: base)
        return models.map {
            ModelFile(
                name: names[base($0)]?.count == 1 ? base($0) : $0.name,
                url: origin + inZip + $0.name,
                sizeBytes: Int64($0.uncompressedSize)
            )
        }
    }

    /// Unpacks the file `entry` of `archive` next to it, as `name`.
    static func extract(entry: String, of archive: URL, as name: String) throws -> URL {
        guard let entries = try entries(of: archive), let hit = entries.list.first(where: { $0.name == entry }) else {
            throw withoutModel
        }
        guard let data = entries.zip.extract(hit, maxBytes: maxModelBytes) else { throw unreadable }
        let out = archive.deletingLastPathComponent().appendingPathComponent(ModelBrowserHTTP.sanitizeFilename(name))
        try data.write(to: out, options: .atomic)
        return out
    }

    /// False for what is certainly no STL, e.g. a photo uploaded as "x.stl".
    static func looksLikeStl(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let head = [UInt8](try handle.read(upToCount: 64 * 1024) ?? Data())
        if head.count >= 84 {
            let triangles = (0..<4).reduce(UInt64(0)) { $0 | UInt64(head[80 + $1]) << (8 * UInt64($1)) }
            if triangles > 0, try handle.seekToEnd() >= 84 + 50 * triangles { return true }
        }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return text.drop(while: \.isWhitespace).hasPrefix("solid") || text.contains("facet")
    }

    private static var unreadable: ModelBrowserError {
        .message(String(localized: "This file can't be read. It may be damaged, or not a 3D model."))
    }

    private static var withoutModel: ModelBrowserError {
        .message(String(localized: "This ZIP has no STL or 3MF file in it."))
    }

    /// Nil when `file` is no ZIP at all.
    private static func entries(of file: URL) throws -> (zip: ZipArchiveReader, list: [ZipArchiveReader.Entry])? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 2) == Data("PK".utf8) else { return nil }
        guard let zip = ZipArchiveReader(url: file) else { throw withoutModel }
        return (zip, zip.entries.filter { !$0.name.hasSuffix("/") && !$0.name.contains("__MACOSX") })
    }

    private static func fileName(_ entry: ZipArchiveReader.Entry) -> String {
        Cults3dAPI.percentDecoded(entry.name.split(separator: "/").last.map(String.init) ?? entry.name)
    }

    private static func save(_ entry: ZipArchiveReader.Entry, from zip: ZipArchiveReader, nextTo archive: URL) throws -> URL {
        guard let data = zip.extract(entry, maxBytes: maxModelBytes) else { throw withoutModel }
        let out = archive.deletingLastPathComponent().appendingPathComponent(ModelBrowserHTTP.sanitizeFilename(fileName(entry)))
        try data.write(to: out, options: .atomic)
        return out
    }
}
