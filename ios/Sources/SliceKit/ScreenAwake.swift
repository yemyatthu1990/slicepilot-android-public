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
