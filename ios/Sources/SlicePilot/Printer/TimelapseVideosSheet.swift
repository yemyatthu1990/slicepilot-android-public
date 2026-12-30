import AVFoundation
import AVKit
import SliceKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@MainActor
private enum TimelapseThumbCache {
    static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        return c
    }()

    static func load(localURL: URL?, remoteURL: String?, apiKey: String) async -> UIImage? {
        let key = ((localURL?.path ?? "") + "|" + (remoteURL ?? "")) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image: UIImage? = await Task.detached(priority: .utility) {
            if let localURL, FileManager.default.fileExists(atPath: localURL.path),
               let img = Self.extractLocalFrame(localURL)
            {
                return img
            }
            if let remoteURL, !remoteURL.isEmpty, let url = URL(string: remoteURL),
               let img = await Self.fetchRemoteImage(url: url, apiKey: apiKey)
            {
                return img
            }
            return nil
        }.value
        if let image {
            cache.setObject(image, forKey: key)
        }
        return image
    }

    private nonisolated static func extractLocalFrame(_ url: URL) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 240)
        let times = [CMTime(seconds: 0.5, preferredTimescale: 600), .zero]
        for t in times {
            if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
        }
        return nil
    }

    private nonisolated static func fetchRemoteImage(url: URL, apiKey: String) async -> UIImage? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let img = UIImage(data: data)
        else { return nil }
        return img
    }
}

struct VideoThumbnailTile: View {
    var localURL: URL? = nil
    var remoteURL: String? = nil
    var apiKey: String = ""
    var size: CGFloat = 52
    var showPlayOverlay: Bool = false
    var accentTint: Color? = nil

    @Environment(\.appColorScheme) private var colors
    @State private var image: UIImage? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
                if showPlayOverlay {
                    Circle()
                        .fill(Color.black.opacity(0.5))
                        .frame(width: 24, height: 24)
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        )
                }
            } else {
                Image(systemName: showPlayOverlay ? "play.fill" : "film")
                    .font(.system(size: size >= 58 ? 22 : 18))
                    .foregroundStyle(accentTint ?? colors.primary)
            }
        }
        .frame(width: size, height: size)
        .background(colors.surfaceVariant)
        .clipShape(shape)
        .task(id: "\(localURL?.path ?? "")|\(remoteURL ?? "")") {
            image = await TimelapseThumbCache.load(localURL: localURL, remoteURL: remoteURL, apiKey: apiKey)
        }
    }
}

struct TimelapseVideosSheet: View {
    @ObservedObject var vm: PrinterViewModel
    let onDismiss: () -> Void

    @Environment(\.appColorScheme) private var colors

    @State private var pendingDelete: TimelapseVideo? = nil
    @State private var playingURL: URL? = nil

    private var showBusyDownloadNotice: Bool {
        guard vm.printStatus?.printing == true,
              let proto = vm.selectedPrinter?.localProtocol
        else { return false }
        return proto == .cc2Mqtt || proto == .cc1Sdcp
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    if showBusyDownloadNotice {
                        infoBanner(String(localized: "Downloads are available after the current print finishes."))
                    }

                    if !vm.timelapseCapabilities.canDownload && vm.timelapseCapabilities.canList {
                        infoBanner(String(localized: "This printer does not support video downloads over Wi-Fi. Export videos via USB or the Anycubic app."))
                    }

                    if let msg = vm.timelapseMessage {
                        HStack(spacing: 10) {
                            Text(msg)
                                .font(.system(size: 12))
                                .foregroundStyle(colors.onSurface)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("OK") { vm.clearTimelapseMessage() }
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(colors.primary)
                                .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(colors.surfaceVariant.opacity(0.7), in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                                .strokeBorder(Color.LanternGold.opacity(0.3), lineWidth: 1)
                        )
                    }

                    if vm.timelapseCapabilities.cloudModeOnly || vm.selectedPrinter?.isLocal == false {
                        BrandCard {
                            VStack(spacing: 8) {
                                Image(systemName: "wifi")
                                    .font(.system(size: 24))
                                    .foregroundStyle(colors.primary)
                                Text("Time-lapses require Wi-Fi (LAN) mode")
                                    .font(.system(size: 15, weight: .semibold))
                                    .multilineTextAlignment(.center)
                                Text("Cloud connections do not expose time-lapse recordings. Connect your printer on local Wi-Fi (LAN) in Manage to record, browse, and download time-lapse videos.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(colors.onSurfaceVariant)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                    } else if vm.timelapseLoading && vm.timelapseVideos.isEmpty {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("Loading time-lapse videos…")
                                .font(.system(size: 13))
                                .foregroundStyle(colors.onSurfaceVariant)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else if let err = vm.timelapseError, vm.timelapseVideos.isEmpty {
                        BrandCard {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(err)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.red)
                                BrandButton(
                                    text: String(localized: "Try again"),
                                    onClick: { vm.refreshTimelapseVideos() },
                                    role: .Secondary,
                                    height: ButtonSize.Medium
                                )
                            }
                        }
                    } else if vm.timelapseVideos.isEmpty {
                        BrandCard {
                            VStack(spacing: 8) {
                                Image(systemName: "video.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(colors.onSurfaceVariant)
                                Text("No time-lapse videos yet")
                                    .font(.system(size: 15, weight: .semibold))
                                Text("Turn on Time-lapse before starting a print to record one.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(colors.onSurfaceVariant)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                    } else {
                        ForEach(vm.timelapseVideos) { video in
                            videoRow(video)
                        }
                    }
                }
                .padding(.horizontal, Space.lg)
                .padding(.vertical, Space.md)
            }
            .navigationTitle("Time-lapses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !vm.timelapseCapabilities.cloudModeOnly {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            vm.refreshTimelapseVideos()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(vm.timelapseLoading || vm.timelapseBusyId != nil)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { onDismiss() }
                }
            }
        }
        .task {
            vm.clearTimelapseMessage()
            if vm.selectedPrinter?.isLocal == true {
                vm.refreshTimelapseVideos()
            }
        }
        .alert(
            "Delete time-lapse?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let target = pendingDelete {
                    pendingDelete = nil
                    vm.deleteTimelapseVideo(target)
                }
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Remove \"\(pendingDelete?.title ?? "")\" from the printer?")
        }
        .sheet(isPresented: Binding(
            get: { playingURL != nil },
            set: { if !$0 { playingURL = nil } }
        )) {
            if let url = playingURL {
                TimelapsePlayerSheet(url: url)
            }
        }
    }

    private func infoBanner(_ text: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 15))
                .foregroundStyle(colors.onSurfaceVariant)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(colors.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.surfaceVariant.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                .strokeBorder(Color.LanternGold.opacity(0.25), lineWidth: 1)
        )
    }

    private func videoRow(_ video: TimelapseVideo) -> some View {
        let isBusy = vm.timelapseBusyId == video.id
        let anyBusy = vm.timelapseBusyId != nil
        let localURL = vm.timelapseLocalFiles[video.id]
        let isDownloaded = localURL != nil
        let thumbApiKey = vm.timelapseThumbnailApiKey()

        return BrandCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    VideoThumbnailTile(
                        localURL: localURL,
                        remoteURL: video.thumbnailUrl,
                        apiKey: thumbApiKey,
                        size: 52,
                        showPlayOverlay: isDownloaded,
                        accentTint: isDownloaded ? Color.MossGreen : colors.primary
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(colors.onSurface)
                            .lineLimit(1)
                        if let dateText = formatTimestamp(video.timestampSec) {
                            Text(dateText)
                                .font(.system(size: 11))
                                .foregroundStyle(colors.onSurfaceVariant)
                                .lineLimit(1)
                        }
                        let meta = metadataLine(video: video, isDownloaded: isDownloaded)
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 12))
                                .foregroundStyle(colors.onSurfaceVariant)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if video.canDelete {
                        Button {
                            pendingDelete = video
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 15))
                                .foregroundStyle(colors.onSurfaceVariant)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .disabled(anyBusy)
                        .buttonStyle(.plain)
                    }
                }

                if isBusy {
                    if let progress = vm.timelapseDownloadProgress {
                        ProgressView(value: progress, total: 1.0)
                            .tint(colors.primary)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(colors.primary)
                    }
                }

                HStack(spacing: 10) {
                    switch video.state {
                    case .needsRender:
                        Button {
                            vm.renderTimelapseVideo(video)
                        } label: {
                            Text(isBusy ? "Rendering…" : "Render MP4")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(colors.surfaceVariant, in: Capsule())
                        }
                        .disabled(anyBusy)
                        .buttonStyle(.plain)

                    case .rendering:
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.75)
                            Text("Rendering…")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.onSurfaceVariant)
                        }

                    case .printerOnly:
                        EmptyView()

                    case .ready:
                        if let localURL {
                            if canPlayInline(localURL) {
                                Button {
                                    playingURL = localURL
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(colors.surfaceVariant, in: Capsule())
                                }
                                .disabled(anyBusy)
                                .buttonStyle(.plain)
                            }
                            Button {
                                presentTimelapseShareSheet(url: localURL)
                            } label: {
                                Label("Save / Share", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(colors.surfaceVariant, in: Capsule())
                            }
                            .disabled(anyBusy)
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                vm.downloadTimelapseVideo(video)
                            } label: {
                                Label(isBusy ? "Downloading…" : "Download", systemImage: "arrow.down.circle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(colors.surfaceVariant, in: Capsule())
                            }
                            .disabled(anyBusy)
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func canPlayInline(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "mp4" || ext == "mov" || ext == "m4v"
    }

    private func metadataLine(video: TimelapseVideo, isDownloaded: Bool) -> String {
        var parts: [String] = []
        if let bytes = video.sizeBytes {
            parts.append(formatBytes(bytes))
        }
        if let dur = video.durationSec {
            parts.append(String(format: "%d:%02d", dur / 60, dur % 60))
        }
        if let printDur = video.printDurationSec, printDur > 0 {
            let formatted = formatPrintDuration(printDur)
            parts.append(String(format: String(localized: "Print %@"), formatted))
        }
        if isDownloaded {
            parts.append(String(localized: "Downloaded"))
        } else {
            switch video.state {
            case .needsRender: parts.append(String(localized: "Needs render"))
            case .rendering: parts.append(String(localized: "Rendering…"))
            case .printerOnly: parts.append(String(localized: "On printer"))
            case .ready: break
            }
        }
        return parts.joined(separator: " · ")
    }

    private func formatTimestamp(_ sec: Int64?) -> String? {
        guard let sec, sec >= 1_000_000_000 else { return nil }
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df.string(from: Date(timeIntervalSince1970: TimeInterval(sec)))
    }

    private func formatPrintDuration(_ sec: Int) -> String {
        let h = sec / 3600
        let m = (sec % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(sec)s"
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
        if bytes >= 1_000_000 { return String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        if bytes >= 1_000 { return String(format: "%.0f KB", Double(bytes) / 1_000) }
        return "\(bytes) B"
    }
}

struct TimelapsePlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer? = nil

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(url.deletingPathExtension().lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        presentTimelapseShareSheet(url: url)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                let p = AVPlayer(url: url)
                player = p
                p.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }
}

@MainActor
func presentTimelapseShareSheet(url: URL) {
    #if canImport(UIKit)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
          let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
    else { return }
    var presenter = root
    while let presented = presenter.presentedViewController {
        presenter = presented
    }
    if let pop = activity.popoverPresentationController {
        pop.sourceView = presenter.view
        pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
    }
    presenter.present(activity, animated: true)
    #endif
}
