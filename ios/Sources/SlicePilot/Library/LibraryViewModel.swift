import Combine
import Foundation
import SliceKit

/// The slice of Android's `AppViewModel` that `ui/LibraryScreen.kt` reads and calls.
@MainActor
final class LibraryViewModel: ObservableObject {
    let home: HomeViewModel
    let favorites: FavoritesStore
    let gcodeHistory: GcodeHistoryStore

    @Published public var libraryTab: LibraryTab = .models
    @Published public var photos: [CameraPhoto] = []
    @Published public var savedTimelapses: [SavedTimelapse] = []

    /// Callback invoked when the user opens a saved model so `RootView` switches to Print setup.
    var onOpenModel: ((String) -> Void)?
    /// Callback invoked when the user opens an archived G-code so `RootView` presents G-code preview.
    var onOpenGcode: ((GcodeHistoryEntry) -> Void)?

    private var cancellables: Set<AnyCancellable> = []

    init(
        home: HomeViewModel,
        favorites: FavoritesStore = FavoritesStore(),
        gcodeHistory: GcodeHistoryStore = GcodeHistoryStore()
    ) {
        self.home = home
        self.favorites = favorites
        self.gcodeHistory = gcodeHistory

        favorites.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        gcodeHistory.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        home.browser.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        home.printer.$cloudLoggedIn
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        home.printer.$bambuCloudLoggedIn
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        home.printer.$capturedPhotoCount
            .dropFirst()
            .sink { [weak self] _ in self?.refreshPhotos() }
            .store(in: &cancellables)
        home.printer.$savedTimelapseCount
            .dropFirst()
            .sink { [weak self] _ in self?.refreshSavedTimelapses() }
            .store(in: &cancellables)
        home.printer.$timelapseCapabilities
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        refreshPhotos()
        refreshSavedTimelapses()
        gcodeHistory.renderMissingThumbs()
    }

    /// Signed-in model sites whose remote saved / shortlisted / favorited models are shown in Files.
    var signedInSources: [ModelSource] {
        var out: [ModelSource] = []
        let st = home.browser.state
        if (st.bambuSignedIn || home.printer.bambuCloudLoggedIn), !home.browser.currentBambuToken.isEmpty {
            out.append(.makerWorld)
        }
        if st.printablesSignedIn {
            out.append(.printables)
        }
        if home.browser.hasNexprintSession {
            out.append(.nexprint)
        }
        if st.cultsSignedIn {
            out.append(.cults3d)
        }
        return out
    }

    var savedModelsBySource: [ModelSource: SavedSourceState] {
        home.browser.state.savedModels
    }

    func loadSavedModelsIfNeeded(force: Bool = false) {
        home.browser.loadSavedModels(sources: signedInSources, force: force)
    }

    func refreshSavedSource(_ source: ModelSource) {
        home.browser.refreshSavedSource(source)
    }

    func openRemoteModel(_ listing: ModelListing) {
        home.browser.openDetail(listing)
    }

    func cultsCheckForSaved() {
        home.browser.cultsCheckForSaved()
    }

    /// `AppViewModel.kt:1247 selectLibraryTab` — "if (tab == LibraryTab.PHOTOS) refreshPhotos()",
    /// then publish the selection.
    func selectLibraryTab(_ tab: LibraryTab) {
        if tab == .photos {
            refreshPhotos()
            refreshSavedTimelapses()
        }
        libraryTab = tab
    }

    /// `AppViewModel.kt:1245 openPhotos()` — `selectLibraryTab(LibraryTab.PHOTOS)`, the entry point
    /// the print flow uses to show the camera roll.
    func openPhotos() {
        selectLibraryTab(.photos)
    }

    /// Scans `Documents/PrinterPhotos` (where `PrinterViewModel.captureCameraSnapshot` saves
    /// snapshots) into `photos`, newest first.
    func refreshPhotos() {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            photos = []
            return
        }
        let dir = docs.appendingPathComponent("PrinterPhotos", isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            photos = []
            return
        }
        let allowedExts: Set<String> = ["jpg", "jpeg", "png", "heic"]
        let items: [CameraPhoto] = urls
            .filter { allowedExts.contains($0.pathExtension.lowercased()) }
            .compactMap { url in
                let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                let takenMs = Int64((attrs?.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000)
                return CameraPhoto(
                    name: url.lastPathComponent,
                    takenAt: takenMs,
                    filePath: url.path
                )
            }
            .sorted { $0.takenAt > $1.takenAt }
        photos = items
    }

    func deletePhoto(_ photo: CameraPhoto) {
        if let path = photo.filePath {
            try? FileManager.default.removeItem(atPath: path)
        }
        refreshPhotos()
        home.printer.refreshPhotoCount()
    }

    /// Scans `Documents/Timelapses` (and legacy `Caches/timelapses`) for downloaded videos, newest first.
    func refreshSavedTimelapses() {
        let fm = FileManager.default
        let videoExts: Set<String> = ["mp4", "avi", "mov", "m4v", "mkv", "webm", "mpg", "mpeg"]
        var found: [URL] = []
        var seenNames: Set<String> = []
        func scan(root: URL) {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for case let url as URL in enumerator {
                guard videoExts.contains(url.pathExtension.lowercased()) else { continue }
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true, (vals?.fileSize ?? 0) > 0 else { continue }
                if seenNames.insert(url.lastPathComponent).inserted {
                    found.append(url)
                }
            }
        }
        scan(root: PrinterViewModel.timelapseStorageRoot())
        scan(root: PrinterViewModel.legacyTimelapseCacheRoot())
        savedTimelapses = found
            .compactMap { url -> SavedTimelapse? in
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let size = Int64(vals?.fileSize ?? 0)
                guard size > 0 else { return nil }
                let savedMs = Int64((vals?.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000)
                let filename = url.lastPathComponent
                let stem = url.deletingPathExtension().lastPathComponent
                return SavedTimelapse(
                    url: url,
                    filename: filename,
                    title: stem.isEmpty ? filename : stem,
                    sizeBytes: size,
                    savedAt: savedMs
                )
            }
            .sorted { $0.savedAt > $1.savedAt }
    }

    func deleteSavedTimelapse(_ item: SavedTimelapse) {
        try? FileManager.default.removeItem(at: item.url)
        home.printer.onLocalTimelapseDeleted(url: item.url)
        refreshSavedTimelapses()
    }

    func openModel(path: String) {
        if let onOpenModel {
            onOpenModel(path)
        } else {
            home.selectModel(at: URL(fileURLWithPath: path))
        }
    }

    /// Reopens the archived G-code directly in G-code preview (instead of feeding it into STL/3MF parsing).
    @discardableResult
    func openGcode(_ entry: GcodeHistoryEntry) -> Bool {
        guard FileManager.default.fileExists(atPath: entry.gcodePath) else { return false }
        if let onOpenGcode {
            onOpenGcode(entry)
            return true
        }
        return false
    }

    /// `AppViewModel.kt:1268 deleteGcodeFromHistory` — `gcodeHistory.remove(entry.id)`.
    func deleteGcode(_ entry: GcodeHistoryEntry) {
        gcodeHistory.remove(entry.id)
    }

    /// The Models shelf's destructive action: `favorites.remove(removing.id)` in Compose.
    func removeFavorite(_ id: String) {
        favorites.remove(id)
    }

    /// `LibraryScreen.kt:103 counts` — the per-shelf numbers the segmented control renders,
    /// "so the tab says what is inside — before and after — without a second heading repeating it
    /// per shelf."
    var counts: [LibraryTab: Int] {
        let remoteCount = signedInSources.reduce(0) { acc, src in
            acc + (savedModelsBySource[src]?.models.count ?? 0)
        }
        return [
            .models: favorites.entries.count + remoteCount,
            .gcode: gcodeHistory.entries.count,
            .photos: photos.count + savedTimelapses.count,
        ]
    }
}
