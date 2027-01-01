import UIKit

/// Keeps the phone from locking itself while work runs that needs the app: iOS suspends the app when the phone
/// locks, and closes a big one to free its memory.
@MainActor
public enum ScreenAwake {
    /// Slices and sends running now, which may overlap.
    private static var running = 0 {
        didSet { UIApplication.shared.isIdleTimerDisabled = running > 0 }
    }

    public static func begin() { running += 1 }

    public static func end() { running -= 1 }
}

/// Lets the app run on for about 30 s after it is left, until `end()`.
@MainActor
final class BackgroundTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
