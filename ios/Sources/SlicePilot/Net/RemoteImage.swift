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

/// `RemoteImage.kt:41 ImageEngine` — the shared loader (Kotlin's singleton `object`, here a
/// `@MainActor` singleton because every caller is a view).
@MainActor
public final class RemoteImageEngine {
    @MainActor public static let shared = RemoteImageEngine()

    /// `MAX_DOWNLOAD_BYTES` — "Refuse absurd responses outright; an unbounded readBytes() once
    /// OOMed the app."
    static let maxDownloadBytes = 8 * 1024 * 1024

    /// `MAX_DISK_BYTES` — "Total on-disk budget before the oldest cached images are dropped."
    nonisolated static let maxDiskBytes = 64 * 1024 * 1024

    /// `MAX_DECODE_DIM` — "Hard pixel cap on either edge so no remote image can ever exceed
    /// Android's 100 MB Canvas limit." iOS has no Canvas limit, but capping the decode is still
    /// what keeps a 12 MP photo from costing 64 MB of RAM in a 90 pt tile, so the cap stays.
    nonisolated static let maxDecodeDim = 1600

    /// `memory = LruCache(minOf(maxMemory / 8, 32 MB))` — see the header note on the budget.
    static let memoryBudgetBytes = 32 * 1024 * 1024

    /// `LruCache` + its `sizeOf = width * height * 4`. Swift has no LRUCache, so recency is an
    /// explicit order array beside the dictionary — the same bookkeeping, visible instead of
    /// inherited.
    private var memory: [String: UIImage] = [:]
    private var memoryOrder: [String] = []
    private var memoryBytes = 0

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

    /// `sizedUrl` — "Ask the CDN for the pixel size we actually want instead of the original
    /// photo." MakerWorld serves from an OSS-style bucket (`*.bblmw.com`) that resizes on
    /// `x-oss-process`; every other host is used as given, "because an unknown parameter on those
    /// yields the original anyway".
    public static func sizedUrl(_ url: String, maxDim: Int) -> String {
        let width = min(max(maxDim, 64), 2048)
        if url.contains("x-oss-process=") { return url }
        if url.contains("bblmw.com") {
            let sep = url.contains("?") ? "&" : "?"
            return "\(url)\(sep)x-oss-process=image/resize,m_lfit,w_\(width)"
        }
        return url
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

    /// `load` — memory, then the byte cache on disk (off main thread), then the network.
    public func load(_ url: String?, maxDim: Int) async -> UIImage? {
        guard let url, let root = diskRoot else { return nil }
        if let hit = peek(url, maxDim: maxDim) { return hit }
        let cacheKey = Self.key(url, maxDim: maxDim)
        let file = root.appendingPathComponent(fileName(for: cacheKey))
        let diskImage: UIImage? = await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            return Self.decode(data, maxDim: maxDim)
        }.value
        if let diskImage {
            store(cacheKey, diskImage)
            return diskImage
        }
        return await fetch(url, maxDim: maxDim, cacheFile: file, diskRoot: root)
    }

    // MARK: - Cache internals (Kotlin's `get`/`put`/`sizeOf`, `decodeFile`, `fetch`, `pruneDisk`)

    private func store(_ cacheKey: String, _ image: UIImage) {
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

    private func fileName(for cacheKey: String) -> String {
        String(SHA256.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    /// `fetch` — download, enforce the byte cap, decode off main thread, write cache + prune asynchronously.
    private func fetch(_ url: String, maxDim: Int, cacheFile: URL, diskRoot: URL) async -> UIImage? {
        let cacheKey = Self.key(url, maxDim: maxDim)
        let cappedDim = min(max(maxDim, 64), Self.maxDecodeDim)
        let primary = Self.sizedUrl(url, maxDim: cappedDim)
        let candidates = primary == url ? [url] : [primary, url]

        for candidate in candidates {
            guard let target = URL(string: candidate) else { continue }
            var req = URLRequest(url: target)
            req.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) SlicePilot/1.0 AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count <= Self.maxDownloadBytes
            else { continue }
            let image: UIImage? = await Task.detached(priority: .utility) {
                Self.decode(data, maxDim: maxDim)
            }.value
            guard let image else { continue }
            Self.diskQueue.async {
                try? data.write(to: cacheFile, options: .atomic)
                Self.pruneDisk(root: diskRoot)
            }
            store(cacheKey, image)
            return image
        }
        return nil
    }

    /// `decode(data, maxDim)` — nonisolated so ImageIO thumbnail decoding never blocks MainActor.
    nonisolated private static func decode(_ data: Data, maxDim: Int) -> UIImage? {
        let cap = min(max(maxDim, 64), maxDecodeDim)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: cap,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return UIImage(data: data) }
        return UIImage(cgImage: image)
    }

    /// `pruneDisk` — drop the oldest cached files until the on-disk total fits `MAX_DISK_BYTES`.
    nonisolated private static func pruneDisk(root: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int)? in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        entries.sort { $0.1 > $1.1 }
        var total = 0
        for (url, _, size) in entries {
            total += size
            if total > maxDiskBytes {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// `RemoteImage.kt:296 RemoteImage` — "Shows [url] at [maxDimPx], keeping [placeholder] on screen
/// until it arrives so an upgrade from a thumbnail to a full-size photo never flashes empty."
///
/// The `Box(… .background(colorScheme.surfaceVariant))` around the image is the same here: an
/// unbilled tile reads as a hole in the layout without it.
public struct RemoteImage: View {
    let url: String?
    var contentMode: ContentMode = .fill
    var maxDimPx: Int = 192
    var placeholder: UIImage?
    var size: CGSize? = nil

    @Environment(\.appColorScheme) private var colors

    /// `cachedImage(url, maxDim)` — the @Composable helper of the same name, which is a plain
    /// peek() exposed for callers that want the cached rendition before building the view.
    public init(
        url: String?,
        contentMode: ContentMode = .fill,
        maxDimPx: Int = 192,
        placeholder: UIImage? = nil,
        size: CGSize? = nil
    ) {
        self.url = url
        self.contentMode = contentMode
        self.maxDimPx = maxDimPx
        // Kotlin defaults the placeholder to the 192 px rendition of the same URL, so a detail
        // photo can appear crisp from the card's thumbnail without ever showing empty.
        self.placeholder = placeholder ?? RemoteImageEngine.shared.peek(url, maxDim: 192)
        self.size = size
    }

    @State private var image: UIImage?
    @State private var loadedKey: TaskKey?

    public var body: some View {
        let currentKey = TaskKey(url: url, maxDim: maxDimPx)
        content
            .background(colors.surfaceVariant)
            .task(id: currentKey) {
                if loadedKey == currentKey, image != nil { return }
                let cached = RemoteImageEngine.shared.peek(url, maxDim: maxDimPx)
                if let cached {
                    image = cached
                    loadedKey = currentKey
                    return
                }
                if loadedKey?.url != url {
                    image = nil
                }
                let fetched = await RemoteImageEngine.shared.load(url, maxDim: maxDimPx)
                guard !Task.isCancelled else { return }
                image = fetched
                loadedKey = currentKey
            }
    }

    @ViewBuilder private var content: some View {
        let rendered = Group {
            if let display = image ?? placeholder {
                if contentMode == .fill {
                    Color.clear.overlay {
                        Image(uiImage: display)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
                    .contentShape(Rectangle())
                } else {
                    Image(uiImage: display)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            } else {
                // Non-empty placeholder so SwiftUI preserves the tile's frame and fires `.task(id:)`.
                Color.clear
            }
        }
        if let size {
            rendered.frame(width: size.width, height: size.height)
        } else {
            rendered.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// `.task(id:)` needs one value for both inputs, the way `LaunchedEffect(url, maxDimPx)` takes
    /// two keys.
    private struct TaskKey: Hashable { let url: String?; let maxDim: Int }
}

/// `RemoteImage.kt:288 cachedImage` — the peek helper, named as Kotlin names it.
///
/// `@MainActor` because the cache it peeks is main-actor-isolated; in Compose the same function is
/// only ever called from composition, which is the main thread too, so the isolation matches the
/// original without narrowing what a view can do with it.
@MainActor
public func cachedImage(_ url: String?, maxDim: Int) -> UIImage? {
    RemoteImageEngine.shared.peek(url, maxDim: maxDim)
}
