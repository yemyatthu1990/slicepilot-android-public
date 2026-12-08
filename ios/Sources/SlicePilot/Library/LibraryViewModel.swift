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
        home.printer.$capturedPhotoCount
            .dropFirst()
            .sink { [weak self] _ in self?.refreshPhotos() }
            .store(in: &cancellables)
        refreshPhotos()
        gcodeHistory.renderMissingThumbs()
    }

    /// `AppViewModel.kt:1247 selectLibraryTab` — "if (tab == LibraryTab.PHOTOS) refreshPhotos()",
    /// then publish the selection.
    func selectLibraryTab(_ tab: LibraryTab) {
        if tab == .photos { refreshPhotos() }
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
        [
            .models: favorites.entries.count,
            .gcode: gcodeHistory.entries.count,
            .photos: photos.count,
        ]
    }
}
