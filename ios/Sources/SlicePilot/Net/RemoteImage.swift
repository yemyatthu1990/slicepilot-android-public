//  `android/app/src/main/java/world/yemyat/slicepilot/ui/RemoteImage.kt` — every picture in the
//  app goes through one loader: a pooled HTTP client, a memory cache, a byte cache on disk, and
//  CDN-side resizing.
//
//  Kotlin needed this file because Compose has no image loader: its `ImageEngine` object replaced
//  a per-call `URL.openConnection()` loader that "paid a fresh TCP+TLS handshake per image and
//  downloaded the site's original (tens of megabytes for a MakerWorld photo) to paint a 56 dp
//  tile, and kept everything in memory only, so each app start fetched the whole gallery again".
//  The Swift port keeps all four responsibilities for the same reasons, and diverges in exactly
//  two places, both marked below: the HTTP client is `URLSession` (SwiftUI's default `AsyncImage`
//  is not usable here because it has no size hint, no byte cap and no shared cache the app can
//  peek into), and the memory budget is a flat 32 MB rather than `maxMemory / 8`, which is an
//  Android-runtime concept with no iOS equivalent.

import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// The sizes a model's photo is loaded at, in px along its longest edge.
enum PhotoSize {
    /// As a tile: a card, the strip under the carousel, the overview of all photos.
    static let tile = 512
    /// Across a phone's screen.
    static let page = 1600
    /// Across a tablet's.
    static let wide = 2048
    /// Zoomed in. Nothing is decoded bigger.
    static let detail = 3072

    /// Every size the app asks for, so that a copy already here can stand in for another one.
    static let all = [96, 192, tile, page, wide, detail]

    /// The copy to load for a photo drawn `edge` px long: a quarter of enlargement doesn't show.
    static func forEdge(_ edge: CGFloat) -> Int {
        [page, wide].first { edge <= CGFloat($0) * 1.25 } ?? detail
    }
}

/// `RemoteImage.kt ImageEngine` — the shared loader (Kotlin's singleton `object`, here a
/// `@MainActor` singleton because every caller is a view).
@MainActor
public final class RemoteImageEngine {
    @MainActor public static let shared = RemoteImageEngine()

    /// `MAX_DOWNLOAD_BYTES` — "Refuse absurd responses outright; an unbounded readBytes() once
    /// OOMed the app."
    nonisolated static let maxDownloadBytes = 8 * 1024 * 1024

    /// `MAX_DISK_BYTES` — "Total on-disk budget before the oldest cached images are dropped."
    nonisolated static let maxDiskBytes = 64 * 1024 * 1024

    /// `memory = LruCache(minOf(maxMemory / 8, 32 MB))` — see the header note on the budget.
    static let memoryBudgetBytes = 32 * 1024 * 1024

    /// `LruCache` + its `sizeOf = width * height * 4`. Swift has no LRUCache, so recency is an
    /// explicit order array beside the dictionary — the same bookkeeping, visible instead of
    /// inherited.
    private var memory: [String: UIImage] = [:]
    private var memoryOrder: [String] = []
    private var memoryBytes = 0

    /// The copies being loaded now.
    private var underWay: [String: Task<UIImage?, Never>] = [:]

    /// `client = OkHttpClient…` — one client means one connection pool, which is the whole reason
    /// the old per-URL loader was slow. `URLSession.shared` is Swift's pooled client.
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15      // readTimeout(15s)
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData   // the engine owns its own cache
        return URLSession(configuration: config)
    }()

    /// Writes and prunes one after another: when every picture of a long list did that at the same
    /// time, `URLResourceValues` crashed in `pruneDisk`.
    private static let diskQueue = DispatchQueue(label: "imagecache", qos: .background)

    /// `diskRoot = File(app.cacheDir, "imagecache")`, and `if (!dir.isDirectory) return false` —
    /// an engine with nowhere to cache refuses to load rather than degrading silently.
    private var diskRoot: URL? {
        guard let caches = try? FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        let dir = caches.appendingPathComponent("imagecache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    /// `key(url, maxDim) = "$maxDim|$url"` — the rendition, not the URL, is the cache key, so
    /// upgrading a 96 px avatar to a 1 600 px photo never evicts the small one it came from.
    static func key(_ url: String, maxDim: Int) -> String { "\(maxDim)|\(url)" }

    /// `sizedUrl` — the address of `url` at about `maxDim` px along its longest edge, for the sites
    /// that resize. Their originals run to 7 MB a photo, and one model can have forty. Other addresses
    /// are returned as they are. The rules are `RemoteImageTest.kt`'s; change both together.
    nonisolated static func sizedUrl(_ url: String, maxDim: Int) -> String {
        let size = min(max(maxDim, 64), PhotoSize.detail)
        let box = "\(url.contains("?") ? "&" : "?")x-oss-process=image/resize,m_lfit,w_\(size),h_\(size)"
        // A copy already.
        if url.contains("x-oss-process=") || url.contains("/thumbs/") { return url }
        // MakerWorld. It answers in WebP by itself; asked for WebP, it sends a GIF with every frame.
        if url.contains("bblmw.com/") { return url + box }
        // Nexprint. WebP is a fifth of its JPEG, but a GIF would keep every frame.
        if url.hasPrefix("https://np.nexprint.com/") {
            return url + box + (url.lowercased().hasSuffix(".gif") ? "/format,jpg" : "/format,webp")
        }
        // Thingiverse pads photos with white to the box it names; "inside" doesn't, "we" won't enlarge
        // and "n=1" is a GIF's first frame.
        if url.hasPrefix("https://resize.thingiverse.com/") {
            return url
                .replacing(#/&w=\d+/#, with: "&w=\(size)", maxReplacements: 1)
                .replacing(#/&h=\d+/#, with: "&h=\(size)", maxReplacements: 1)
                .replacing("&fit=contain", with: "&fit=inside")
                .replacing("&n=-1", with: "&n=1") + "&we&output=webp"
        }
        if url.hasPrefix("https://cdn.printpal.io/cdn-cgi/image/width=") {
            return url.replacing(#/width=\d+/#, with: "width=\(size)", maxReplacements: 1)
        }
        // Printables, a photo of a model or in a comment, or somebody's profile picture. It keeps copies
        // in these boxes only; anything else answers 400.
        guard let photo = url.wholeMatch(
            of: #/(https://media\.printables\.com/media/(?:prints|comment_images|auth)(?:/.+)?)/([^/]+)\.(\w+)/#
        ) else { return url }
        let copy: String
        switch size {
        case ...240: copy = "320x240"
        case ...512: copy = "640x480"
        case ...1200: copy = "1600x1200"
        case ...PhotoSize.wide: copy = "1920x1440"
        default: return url
        }
        return "\(photo.1)/thumbs/inside/\(copy)/\(photo.3)/\(photo.2).webp"
    }

    /// `peek` — "Memory-only lookup, cheap enough to call during composition."
    public func peek(_ url: String?, maxDim: Int) -> UIImage? {
        guard let url else { return nil }
        let cacheKey = Self.key(url, maxDim: maxDim)
        guard let hit = memory[cacheKey] else { return nil }
        if let idx = memoryOrder.firstIndex(of: cacheKey) {
            memoryOrder.remove(at: idx)
            memoryOrder.append(cacheKey)
        }
        return hit
    }

    /// `peekAny` — the biggest copy of `url` in memory, whatever size it was asked for.
    func peekAny(_ url: String?) -> UIImage? {
        for size in PhotoSize.all.reversed() {
            if let hit = peek(url, maxDim: size) { return hit }
        }
        return nil
    }

    /// `load` — memory, then the byte cache on disk (off main thread), then the network. Cancelling
    /// it, by paging past a photo, stops the download.
    func load(_ url: String?, maxDim: Int) async -> UIImage? {
        guard let url, let root = diskRoot else { return nil }
        if let hit = peek(url, maxDim: maxDim) { return hit }
        // A photo picked for full screen is wanted by the carousel behind it too, and a comment's author
        // by each of their replies: the second waits for the first one's copy.
        let cacheKey = Self.key(url, maxDim: maxDim)
        while let first = underWay[cacheKey] {
            let image = await first.value
            // Unless the first one went away before it had it, and this one is still here.
            if image != nil || !first.isCancelled || Task.isCancelled { return image }
        }
        let work = Task {
            defer { underWay[cacheKey] = nil }
            // A bigger copy on disk will do as well as this size.
            let sizes = [maxDim] + PhotoSize.all.filter { $0 > maxDim }
            var image = await Self.fromDisk(url, sizes: sizes, maxDim: maxDim, root: root)
            if image == nil { image = await fetch(url, maxDim: maxDim, root: root) }
            if let image { store(cacheKey, image) }
            return image
        }
        underWay[cacheKey] = work
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// `loadSmaller` — a copy smaller than `PhotoSize.page` that is already on the phone, for until
    /// that one arrives.
    func loadSmaller(_ url: String) async -> UIImage? {
        guard let root = diskRoot else { return nil }
        let sizes = Array(PhotoSize.all.filter { $0 < PhotoSize.page }.reversed())
        return await Self.fromDisk(url, sizes: sizes, maxDim: PhotoSize.page, root: root)
    }

    // MARK: - Cache internals (Kotlin's `keep`/`sizeOf`, `fileFor`, `fromDisk`, `fetch`, `prune`)

    private func store(_ cacheKey: String, _ image: UIImage) {
        // One that would push most other pictures out by itself is not kept.
        guard pixelSize(image) <= Self.memoryBudgetBytes / 3 else { return }
        if let existing = memory[cacheKey] {
            memoryBytes -= pixelSize(existing)
            if let idx = memoryOrder.firstIndex(of: cacheKey) {
                memoryOrder.remove(at: idx)
            }
        }
        memoryOrder.append(cacheKey)
        memory[cacheKey] = image
        memoryBytes += pixelSize(image)
        while memoryBytes > Self.memoryBudgetBytes, !memoryOrder.isEmpty {
            let oldest = memoryOrder.removeFirst()
            if let evicted = memory.removeValue(forKey: oldest) {
                memoryBytes -= pixelSize(evicted)
            }
        }
    }

    private func pixelSize(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    /// `fileFor` — files are named after the address they came from: sizes that share one share the file.
    nonisolated private static func cacheFile(_ url: String, size: Int, in root: URL) -> URL {
        var address = sizedUrl(url, maxDim: size)
        let digest = address.withUTF8 { SHA256.hash(data: $0) }
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
    }

    /// `fromDisk` — the first of `sizes` that is on the phone.
    nonisolated private static func fromDisk(_ url: String, sizes: [Int], maxDim: Int, root: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            var tried = Set<URL>()
            for size in sizes {
                let file = Self.cacheFile(url, size: size, in: root)
                guard tried.insert(file).inserted,
                      let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                      let image = Self.decode(data, maxDim: maxDim)
                else { continue }
                return image
            }
            return nil
        }.value
    }

    /// `fetch` — download, enforce the byte cap, decode off main thread, write cache + prune asynchronously.
    private func fetch(_ url: String, maxDim: Int, root: URL) async -> UIImage? {
        let sized = Self.sizedUrl(url, maxDim: maxDim)
        // The photo as it was uploaded, should the site not have it at this size.
        for address in sized == url ? [url] : [sized, url] {
            guard let target = URL(string: address) else { continue }
            var req = URLRequest(url: target)
            req.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) SlicePilot/1.0 AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
            // Without an answer, the original won't come through either.
            guard let (data, resp) = try? await session.data(for: req, delegate: SizeLimit()) else { return nil }
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count <= Self.maxDownloadBytes
            else { continue }
            let image = await Task.detached(priority: .userInitiated) { Self.decode(data, maxDim: maxDim) }.value
            guard let image else { continue }
            let file = Self.cacheFile(url, size: maxDim, in: root)
            Self.diskQueue.async {
                guard (try? data.write(to: file, options: .atomic)) != nil else { return }
                Self.prune(root, added: data.count)
            }
            return image
        }
        return nil
    }

    /// `decode(data, maxDim)` — nonisolated so ImageIO thumbnail decoding never blocks MainActor.
    nonisolated private static func decode(_ data: Data, maxDim: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(maxDim, 64), PhotoSize.detail),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return UIImage(data: data) }
        return UIImage(cgImage: image)
    }

    /// What the cache folder holds, counted once and then kept up to date. Only touched on `diskQueue`.
    nonisolated(unsafe) private static var diskBytes: Int?

    /// `prune` — once the folder is over `maxDiskBytes`, drop the oldest files, a quarter of it at a time.
    nonisolated private static func prune(_ root: URL, added: Int) {
        if let known = diskBytes, known + added <= maxDiskBytes {
            diskBytes = known + added
            return
        }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }
        var entries = files.map { url -> (url: URL, date: Date, size: Int) in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        if total > maxDiskBytes {
            entries.sort { $0.date < $1.date }
            for entry in entries where total > maxDiskBytes * 3 / 4 {
                if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.size }
            }
        }
        diskBytes = total
    }
}

/// Stops a download as soon as the site says that it is too big, instead of after all of it.
private final class SizeLimit: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private var watch: NSKeyValueObservation?

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        watch = task.observe(\.countOfBytesExpectedToReceive) { task, _ in
            if task.countOfBytesExpectedToReceive > Int64(RemoteImageEngine.maxDownloadBytes) { task.cancel() }
        }
    }
}

/// `RemoteImage.kt RemoteImage` — "Shows [url] at [maxDimPx], with any copy already in memory standing
/// in until it arrives, so an upgrade from a thumbnail to a full-size photo never flashes empty."
///
/// The `Box(… .background(colorScheme.surfaceVariant))` around the image is the same here: an
/// unbilled tile reads as a hole in the layout without it.
public struct RemoteImage: View {
    let url: String?
    var maxDimPx: Int = 192
    var background: Color?

    @Environment(\.appColorScheme) private var colors
    @State private var loaded: (key: TaskKey, image: UIImage)?

    public init(url: String?, maxDimPx: Int = 192, background: Color? = nil) {
        self.url = url
        self.maxDimPx = maxDimPx
        self.background = background
    }

    public var body: some View {
        let key = TaskKey(url: url, maxDim: maxDimPx)
        // A colour and not nothing where there is no picture yet: it keeps the tile's frame and fires `.task`.
        Color.clear
            .overlay {
                if let shown = (loaded?.key.url == url ? loaded?.image : nil) ?? RemoteImageEngine.shared.peekAny(url) {
                    Image(uiImage: shown)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .background(background ?? colors.surfaceVariant)
            .task(id: key) {
                guard loaded?.key != key else { return }
                let image = await RemoteImageEngine.shared.load(url, maxDim: maxDimPx)
                if let image, !Task.isCancelled { loaded = (key, image) }
            }
            // The pages of a carousel keep their state: forty photos would be 300 MB.
            .onDisappear { if maxDimPx > PhotoSize.tile { loaded = nil } }
    }

    /// `.task(id:)` needs one value for both inputs, the way `LaunchedEffect(url, maxDimPx)` takes
    /// two keys.
    private struct TaskKey: Hashable { let url: String?; let maxDim: Int }
}
