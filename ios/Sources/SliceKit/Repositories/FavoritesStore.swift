import Foundation

/// `repo/FavoritesStore.kt` — the starred-model library. Kotlin's header describes the design:
/// "starred models get copied into the app's private `favorites/` folder and kept in two places:
/// the file itself (so the model is ready to print without the cache — plus a JSON manifest with
/// name/source/thumbnail/date for the library screen."
///
/// Compose exposes `entries: StateFlow<List<FavoriteModel>>`; the port publishes the same array
/// from an `ObservableObject`, and `LibraryView` observes it the way `LibraryScreen.kt:99` does
/// (`val entries by favorites.entries.collectAsState()`).
///
/// The entry type is `Models/ModelBrowser.swift:307 FavoriteModel`, ported with the browse models
/// because `BrowseState` needed it first; this class is the owner Kotlin describes, and it is what
/// `ui/LibraryScreen.kt:97 favorites: FavoritesStore` receives. Android's `context.filesDir`
/// becomes Application Support (Android's private files directory — not Documents, which iOS
/// exposes to the user, and not the engine's `dataDirectory`, which holds slic3r's configuration),
/// and the `Context` constructor argument becomes an injectable `directory:` the way
/// `SliceEngine.initialize(dataDirectory:resourcesDirectory:)` is injected.
public final class FavoritesStore: ObservableObject {
    /// Compose: `File(context.filesDir, "favorites")`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("favorites", isDirectory: true)
    }

    private let directory: URL

    /// Compose: `File(dir, "thumbs")`.
    private let thumbDirectory: URL

    /// Compose: `File(dir, "favorites.json")`.
    private let manifest: URL

    /// Compose: `val entries: StateFlow<List<FavoriteModel>>`.
    @Published public private(set) var entries: [FavoriteModel]

    /// Told the path of a kept file right before it is deleted, for whoever still needs it.
    public var beforeDelete: ((String) -> Void)?

    public init(directory: URL = FavoritesStore.defaultDirectory) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let thumbs = directory.appendingPathComponent("thumbs", isDirectory: true)
        try? fm.createDirectory(at: thumbs, withIntermediateDirectories: true)
        self.directory = directory
        self.thumbDirectory = thumbs
        self.manifest = directory.appendingPathComponent("favorites.json")
        self.entries = Self.readManifest(from: manifest)
    }

    /// `isFavorited` — the check the feed's star button renders as filled or outlined.
    public func isFavorited(key: String) -> Bool {
        entries.contains { $0.key == key }
    }

    /// `add` — "Copies [sourceFile] into private storage and records it. Newest first."
    ///
    /// Kotlin marks it `suspend`/`withContext(Dispatchers.IO)`; Foundation's file calls are cheap
    /// enough to run inline here, and the caller (`ModelBrowser`/`LibraryView`) keeps the same
    /// order: newest first, then rewrite the manifest. A file already inside `favorites/` is
    /// registered in place; otherwise the name is de-duplicated (`name(2).3mf`) and copied.
    @discardableResult
    public func add(
        sourceFile: URL,
        name: String,
        source: String,
        key: String,
        listingId: String = ""
    ) -> FavoriteModel? {
        // Kotlin: `val safe = name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")`;
        // `val base = safe.substringBeforeLast('.', safe)`; `val ext = safe.substringAfterLast('.', "")`.
        let safe = Self.sanitize(name)
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension

        let target: URL
        if sourceFile.deletingLastPathComponent().path == directory.path {
            target = sourceFile
        } else {
            var candidate = directory.appendingPathComponent(safe)
            var n = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base)(\(n))" : "\(base)(\(n)).\(ext)")
                n += 1
            }
            if (try? FileManager.default.moveItem(at: sourceFile, to: candidate)) == nil,
               (try? FileManager.default.copyItem(at: sourceFile, to: candidate)) == nil
            {
                return nil
            }
            target = candidate
        }

        let entry = FavoriteModel(
            id: UUID().uuidString,
            name: name,
            source: source,
            key: key,
            listingId: listingId,
            path: target.path,
            thumbPath: nil,
            sizeBytes: Self.fileSize(target),
            addedAt: Self.nowMillis()
        )
        entries = [entry] + entries
        writeManifest()
        return entry
    }

    /// `remove(id, deleteFile = true)` — forget the entry and, unless the caller says otherwise,
    /// delete the copy it owns (Kotlin also deletes `thumbPath`, and wraps both in `runCatching`).
    public func remove(_ id: String, deleteFile: Bool = true) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        entries = entries.filter { $0.id != id }
        writeManifest()
        guard deleteFile else { return }
        beforeDelete?(entry.path)
        try? FileManager.default.removeItem(atPath: entry.path)
        if let thumbPath = entry.thumbPath { try? FileManager.default.removeItem(atPath: thumbPath) }
    }

    /// `writeManifest` — the same objects Kotlin's `JSONObject` writes (same keys, and null
    /// `thumbPath` written as `""` so both platforms read one another's file), serialised with
    /// Foundation because `org.json` has no iOS counterpart.
    private func writeManifest() {
        let objects = entries.map { entry -> [String: Any] in
            [
                "id": entry.id,
                "name": entry.name,
                "source": entry.source,
                "key": entry.key,
                "listingId": entry.listingId,
                "path": entry.path,
                "thumbPath": entry.thumbPath ?? "",
                "sizeBytes": entry.sizeBytes,
                "addedAt": entry.addedAt,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: objects) else { return }
        try? data.write(to: manifest)
    }

    /// `readManifest` — Kotlin's `try`/`catch` returns an empty library for a malformed file, and
    /// its `e.takeIf { File(e.path).exists() }` drops entries whose copied file vanished
    /// ("e.g. cleared storage"). Both behaviours are kept.
    private static func readManifest(from url: URL) -> [FavoriteModel] {
        guard let data = try? Data(contentsOf: url),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        let fm = FileManager.default
        return array.compactMap { object in
            guard let id = object["id"] as? String, let path = object["path"] as? String else { return nil }
            let entry = FavoriteModel(
                id: id,
                name: object["name"] as? String ?? "",
                source: object["source"] as? String ?? "",
                key: object["key"] as? String ?? "",
                listingId: object["listingId"] as? String ?? "",
                path: path,
                thumbPath: (object["thumbPath"] as? String)?.isEmpty == false ? object["thumbPath"] as? String : nil,
                sizeBytes: object["sizeBytes"] as? Int64 ?? 0,
                addedAt: object["addedAt"] as? Int64 ?? 0
            )
            return fm.fileExists(atPath: entry.path) ? entry : nil
        }
    }

    /// Kotlin's `name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")` — "Slashes/colons are
    /// illegal in Android filenames", and every other character the regex lists is replaced rather
    /// than rejected, so a wild model name still produces a file.
    static func sanitize(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let filtered = String(String.UnicodeScalarView(
            name.unicodeScalars.filter { !illegal.contains($0) && $0.value > 0x1F }
        ))
        return filtered.isEmpty ? "_" : filtered
    }

    /// `File.length()` — the size on disk, 0 when it cannot be read.
    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
    }

    /// `System.currentTimeMillis()`.
    private static func nowMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
