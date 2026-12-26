import Foundation

/// The spool one filament of a g-code prints from: tool T[tool] draws from `trayId` of `canvasId`.
/// `type` and `colorHex` are what that spool was (empty / nil when the printer didn't say), so a print
/// from the shelf can tell whether it is still there. `repo/GcodeHistoryStore.kt FileSpool`.
public struct FileSpool: Hashable, Sendable {
    public let tool: Int
    public let canvasId: Int
    public let trayId: Int
    public let type: String
    public let colorHex: String?

    public init(tool: Int, canvasId: Int, trayId: Int, type: String = "", colorHex: String? = nil) {
        self.tool = tool
        self.canvasId = canvasId
        self.trayId = trayId
        self.type = type
        self.colorHex = colorHex
    }

    /// `t` / `canvas_id` / `tray_id` as in the `slot_map` a print starts with.
    fileprivate var manifestObject: [String: Any] {
        ["t": tool, "canvas_id": canvasId, "tray_id": trayId, "type": type, "color": colorHex ?? ""]
    }

    fileprivate init(manifestObject o: [String: Any], index: Int) {
        let color = o["color"] as? String ?? ""
        self.init(
            tool: (o["t"] as? NSNumber)?.intValue ?? index,
            canvasId: (o["canvas_id"] as? NSNumber)?.intValue ?? 0,
            trayId: (o["tray_id"] as? NSNumber)?.intValue ?? 0,
            type: o["type"] as? String ?? "",
            colorHex: color.isEmpty ? nil : color
        )
    }
}

/// One g-code the app sliced. `repo/GcodeHistoryStore.kt:22 GcodeHistoryEntry` — ported in the
/// same file as its store, the way Kotlin keeps them together (where `FavoriteModel` sits in
/// `Models/ModelBrowser.swift` only because `BrowseState` needed that type first).
///
/// Kotlin documents why `gcodePath` lives in private storage rather than in `cacheDir` where the
/// slicer writes: "a cache file is disposable — Android evicts it and discarding the model
/// deletes it — while the g-code is the thing a print is actually sent from." `sizeBytes` and
/// `slicedAt` are Kotlin's `Long`; the port uses `Int64`, matching `FavoriteModel`.
public struct GcodeHistoryEntry: Hashable, Sendable, Identifiable {
    public let id: String
    public let modelName: String
    public let gcodePath: String

    /// The slice's own picture (`gcodes/thumbs`); null until one can be made.
    public let thumbPath: String?

    /// The model file it was cut from, when that file still exists.
    public let modelPath: String?

    /// Slicer profile the g-code was cut for ("Elegoo Centauri Carbon 2 0").
    public let printer: String?

    public let sizeBytes: Int64
    public let slicedAt: Int64

    /// The spools it was sliced for, or last printed from; empty for a file from before they were kept.
    public let spools: [FileSpool]

    public init(
        id: String,
        modelName: String,
        gcodePath: String,
        thumbPath: String?,
        modelPath: String?,
        printer: String?,
        sizeBytes: Int64,
        slicedAt: Int64,
        spools: [FileSpool] = []
    ) {
        self.id = id
        self.modelName = modelName
        self.gcodePath = gcodePath
        self.thumbPath = thumbPath
        self.modelPath = modelPath
        self.printer = printer
        self.sizeBytes = sizeBytes
        self.slicedAt = slicedAt
        self.spools = spools
    }

    /// The JSON record Kotlin's `JSONObject(...)` builds in `writeManifest`, field for field.
    fileprivate var manifestObject: [String: Any] {
        [
            "id": id,
            "modelName": modelName,
            "gcodePath": gcodePath,
            "thumbPath": thumbPath ?? "",
            "modelPath": modelPath ?? "",
            "printer": printer ?? "",
            "sizeBytes": sizeBytes,
            "slicedAt": slicedAt,
            "spools": spools.map(\.manifestObject),
        ]
    }
}

/// `repo/GcodeHistoryStore.kt` — "The Files tab's 'G-code' shelf: every slice the app finished,
/// newest first."
///
/// Kotlin's note on why this exists: "There used to be one slot — `last_gcode_path` — and it went
/// away with the model, so a sliced-but-not-printed job had to be re-sliced to be printed. Slices
/// are filed here instead, keeping the newest [MAX_ENTRIES] files within [MAX_BYTES] and deleting
/// the older ones."
///
/// Android's `context.filesDir` becomes Application Support (Android's private files directory;
/// not Documents, which iOS exposes to the user, and not the engine's `dataDirectory`, which holds
/// slic3r's configuration). `initialize`-style injection replaces the `Context` argument, the way
/// `SliceEngine.initialize(dataDirectory:resourcesDirectory:)` does, so a test can point the store
/// at a temporary directory.
@MainActor
public final class GcodeHistoryStore: ObservableObject {
    /// `companion object { MAX_ENTRIES = 10; MAX_BYTES = 200L * 1024 * 1024 }`.
    static let maxEntries = 10
    static let maxBytes: Int64 = 200 * 1024 * 1024

    /// Compose: `File(context.filesDir, "gcodes")`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("gcodes", isDirectory: true)
    }

    private let directory: URL

    /// Compose: `File(dir, "thumbs")`.
    private let thumbDirectory: URL

    /// Compose: `File(dir, "history.json")`.
    private let manifest: URL

    /// Compose: `val entries: StateFlow<List<GcodeHistoryEntry>>`.
    @Published public private(set) var entries: [GcodeHistoryEntry]

    /// "Entries tried and found unrenderable, so one bad file is not parsed on every start."
    private var unrenderable: Set<String> = []

    public init(directory: URL = GcodeHistoryStore.defaultDirectory) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let thumbs = directory.appendingPathComponent("thumbs", isDirectory: true)
        try? fm.createDirectory(at: thumbs, withIntermediateDirectories: true)
        self.directory = directory
        self.thumbDirectory = thumbs
        self.manifest = directory.appendingPathComponent("history.json")
        self.entries = Self.readManifest(from: manifest, directory: directory, thumbDirectory: thumbs)
    }

    /// `outputFileFor` — "Where a slice of [modelPath] should be written, so it lands in the
    /// archive."
    public func outputFile(forModelPath modelPath: String?) -> URL {
        let base = modelPath.map {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
        } ?? ""
        let name = base.isEmpty ? "model" : base
        return directory.appendingPathComponent(archivedName(name))
    }

    /// `owns` — "True when [path] is a file this store owns (an archived g-code)."
    public func owns(_ path: String) -> Bool {
        URL(fileURLWithPath: path).path.hasPrefix(directory.path + "/")
    }

    /// `record` — "File [gcodeFile] — written by the slicer — and return the path the app should
    /// now use for it. A file already in the archive is registered in place; a cache file is
    /// moved in (copied if the filesystem refuses the rename), so the app ends up with one
    /// canonical g-code instead of two copies. Re-registering a known path returns it as is. The
    /// new entry has no picture yet: `renderMissingThumbs()` draws it."
    @discardableResult
    public func record(gcodeFile: URL, modelPath: String?, printer: String?, spools: [FileSpool] = []) -> String? {
        let absolute = gcodeFile.path
        if let known = entries.first(where: { $0.gcodePath == absolute }) { return known.gcodePath }

        let target: URL
        if owns(absolute) {
            target = gcodeFile
        } else {
            let base = modelPath.map {
                URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
            } ?? gcodeFile.deletingPathExtension().lastPathComponent
            let named = directory.appendingPathComponent(archivedName(base))
            if (try? FileManager.default.moveItem(at: gcodeFile, to: named)) == nil {
                guard (try? FileManager.default.copyItem(at: gcodeFile, to: named)) != nil else { return nil }
                try? FileManager.default.removeItem(at: gcodeFile)
            }
            target = named
        }

        let entry = GcodeHistoryEntry(
            id: UUID().uuidString,
            modelName: modelPath.map { ($0 as NSString).lastPathComponent }
                ?? target.deletingPathExtension().lastPathComponent,
            gcodePath: target.path,
            thumbPath: nil,
            // `modelPath?.takeIf { File(it).exists() }`
            modelPath: modelPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil },
            printer: printer,
            sizeBytes: Self.fileSize(target),
            slicedAt: Self.nowMillis(),
            spools: spools
        )
        entries = prune([entry] + entries)
        writeManifest()
        renderMissingThumbs()
        return entry.gcodePath
    }

    /// `setThumb` — "Give an entry its picture; null leaves the row to its fallback glyph."
    public func setThumb(_ entry: GcodeHistoryEntry, path: String?) {
        if entry.thumbPath == path || path != nil && !FileManager.default.fileExists(atPath: path!) { return }
        entries = entries.map { $0.id == entry.id ? Self.copy($0, thumbPath: path, spools: $0.spools) : $0 }
        writeManifest()
    }

    /// `spoolsOf` — the spools kept with the g-code at `path`; empty when there are none.
    public func spools(of path: String) -> [FileSpool] {
        entries.first { $0.gcodePath == path }?.spools ?? []
    }

    /// `setSpools` — other spools were picked for the g-code at `path`.
    public func setSpools(_ spools: [FileSpool], of path: String) {
        guard entries.contains(where: { $0.gcodePath == path && $0.spools != spools }) else { return }
        entries = entries.map { $0.gcodePath == path ? Self.copy($0, thumbPath: $0.thumbPath, spools: spools) : $0 }
        writeManifest()
    }

    /// `renderMissingThumbs` — renders missing PNG thumbnails off the main thread using
    /// `GcodePreviewImage` (embedded slicer PNG first, falling back to isometric toolpath render)
    /// and stores them in `gcodes/thumbs/<id>.png`.
    public func renderMissingThumbs() {
        let missing = entries
            .filter { $0.thumbPath == nil || !FileManager.default.fileExists(atPath: $0.thumbPath!) }
            .filter { unrenderable.insert($0.id).inserted }
        guard !missing.isEmpty else { return }
        let thumbDir = self.thumbDirectory
        // Render off-thread without capturing non-Sendable `self` across the detached boundary.
        let renderJob = Task.detached(priority: .utility) { () -> [(GcodeHistoryEntry, String)] in
            var results: [(GcodeHistoryEntry, String)] = []
            for entry in missing {
                let gcodeURL = URL(fileURLWithPath: entry.gcodePath)
                guard let png = GcodePreviewImage.renderPng(url: gcodeURL) else { continue }
                let outURL = thumbDir.appendingPathComponent("\(entry.id).png")
                if (try? png.write(to: outURL, options: .atomic)) != nil {
                    results.append((entry, outURL.path))
                }
            }
            return results
        }
        Task { @MainActor in
            let rendered = await renderJob.value
            for (entry, path) in rendered {
                self.setThumb(entry, path: path)
            }
        }
    }

    /// `remove` — "Forget an entry, its g-code, and its picture."
    public func remove(_ id: String) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        entries = entries.filter { $0.id != id }
        writeManifest()
        discard(entry)
    }

    /// `discard` — delete the g-code and its picture. Kotlin logs the failure
    /// (`Log.d(TAG, "gcode delete failed: …")`); Foundation's `try?` carries the same
    /// don't-crash-on-a-locked-file intent without a logging framework on iOS.
    private func discard(_ entry: GcodeHistoryEntry) {
        try? FileManager.default.removeItem(atPath: entry.gcodePath)
        if let path = entry.thumbPath { try? FileManager.default.removeItem(atPath: path) }
    }

    /// `archivedName` — "`<name>.gcode`, or `<name>(2).gcode` when that slice is already filed."
    private func archivedName(_ base: String) -> String {
        let safe = Self.sanitize(base)
        var n = 1
        var name = "\(safe).gcode"
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            n += 1
            name = "\(safe)(\(n)).gcode"
        }
        return name
    }

    /// Kotlin's `base.substringBeforeLast('.').replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")`
    /// with `.ifBlank { "model" }`. `FavoriteModel.add` runs the same sanitising on the model's
    /// own name (Kotlin comment: "Slashes/colons are illegal in Android filenames").
    private static func sanitize(_ base: String) -> String {
        let leaf = (base as NSString).lastPathComponent
        let stripped = leaf.isEmpty ? leaf : (leaf as NSString).deletingPathExtension
        let allowed = CharacterSet(charactersIn: "/\\:*?\"<>|").inverted
        let filtered = String.UnicodeScalarView(
            stripped.unicodeScalars.map { scalar in
                (allowed.contains(scalar) && scalar.value > 0x1F) ? scalar : UnicodeScalar("_")
            }
        )
        let safe = String(filtered).trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? "model" : safe
    }

    /// `prune` — "Newest first, at most [MAX_ENTRIES] files and [MAX_BYTES] of storage.
    /// Everything dropped is g-code nothing points at any more, and its listing was the only place
    /// it could be reached from."
    private func prune(_ entries: [GcodeHistoryEntry]) -> [GcodeHistoryEntry] {
        var total: Int64 = 0
        var kept: [GcodeHistoryEntry] = []
        for entry in entries {
            if kept.count >= Self.maxEntries { break }
            let fits = (total + entry.sizeBytes <= Self.maxBytes) || total == 0
            if !fits { break }
            total += entry.sizeBytes
            kept.append(entry)
        }
        // Kotlin: `entries.drop(kept.size).forEach(::discard)`
        entries.dropFirst(kept.count).forEach { discard($0) }
        return kept
    }

    /// `writeManifest` — the same array of objects Kotlin's `JSONObject` builds, serialised with
    /// Foundation (`org.json` has no iOS counterpart; the field names and the empty-string-for-null
    /// convention are kept so either platform can read a file the other wrote).
    private func writeManifest() {
        let objects = entries.map { $0.manifestObject }
        guard let data = try? JSONSerialization.data(withJSONObject: objects) else { return }
        try? data.write(to: manifest)
    }

    /// `readManifest` — Kotlin wraps the parse in `try` and returns `emptyList()` on a malformed
    /// file; the same behaviour, and the same "Drop entries whose file vanished" filter.
    /// On iOS, app reinstalls/updates can relocate the sandbox container UUID, so if a stored
    /// absolute path no longer exists we fall back to resolving its leaf filename inside the
    /// current `directory` / `thumbDirectory`.
    private static func readManifest(from url: URL, directory: URL, thumbDirectory: URL) -> [GcodeHistoryEntry] {
        guard let data = try? Data(contentsOf: url),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        let fm = FileManager.default
        return array.compactMap { object in
            guard let id = object["id"] as? String else { return nil }
            let rawPath = object["gcodePath"] as? String ?? ""
            let resolvedGcodePath: String? = {
                if !rawPath.isEmpty && fm.fileExists(atPath: rawPath) { return rawPath }
                let leaf = URL(fileURLWithPath: rawPath).lastPathComponent
                guard !leaf.isEmpty else { return nil }
                let relocated = directory.appendingPathComponent(leaf).path
                return fm.fileExists(atPath: relocated) ? relocated : nil
            }()
            guard let gcodePath = resolvedGcodePath else { return nil }
            let rawThumb = (object["thumbPath"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let resolvedThumbPath: String? = rawThumb.flatMap { path in
                if fm.fileExists(atPath: path) { return path }
                let leaf = URL(fileURLWithPath: path).lastPathComponent
                let relocated = thumbDirectory.appendingPathComponent(leaf).path
                return fm.fileExists(atPath: relocated) ? relocated : nil
            }
            let rawModel = (object["modelPath"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return GcodeHistoryEntry(
                id: id,
                modelName: object["modelName"] as? String ?? "",
                gcodePath: gcodePath,
                thumbPath: resolvedThumbPath,
                modelPath: rawModel.flatMap { fm.fileExists(atPath: $0) ? $0 : nil },
                printer: (object["printer"] as? String)?.isEmpty == false ? object["printer"] as? String : nil,
                sizeBytes: (object["sizeBytes"] as? NSNumber)?.int64Value ?? 0,
                slicedAt: (object["slicedAt"] as? NSNumber)?.int64Value ?? 0,
                spools: (object["spools"] as? [[String: Any]] ?? []).enumerated().map {
                    FileSpool(manifestObject: $1, index: $0)
                }
            )
        }
    }

    /// Kotlin's `data class` copy for the fields `setThumb` and `setSpools` change.
    private static func copy(_ entry: GcodeHistoryEntry, thumbPath: String?, spools: [FileSpool]) -> GcodeHistoryEntry {
        GcodeHistoryEntry(
            id: entry.id, modelName: entry.modelName, gcodePath: entry.gcodePath,
            thumbPath: thumbPath, modelPath: entry.modelPath, printer: entry.printer,
            sizeBytes: entry.sizeBytes, slicedAt: entry.slicedAt, spools: spools
        )
    }

    /// `File.length()` — the size on disk, 0 when it cannot be read.
    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
    }

    /// `System.currentTimeMillis()`.
    private static func nowMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
