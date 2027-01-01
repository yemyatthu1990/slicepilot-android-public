import Foundation

/// Port of Android `update/WhatsNewCatalog.kt`. iOS keys entries by marketing version
/// (`CFBundleShortVersionString`) instead of Android's integer `versionCode`, because the iOS
/// build number is the CI run number and says nothing about features. A later TestFlight build of
/// the same version adds its build number as a fourth part ("1.22.1.42"), so testers who already
/// opened that version still see what the new build brought.
public struct WhatsNewEntry: Equatable, Sendable {
    public let version: String
    public let title: String
    public let description: String
    /// SF Symbol name.
    public let symbol: String
    public let badge: String?

    public init(version: String, title: String, description: String, symbol: String, badge: String? = nil) {
        self.version = version
        self.title = title
        self.description = description
        self.symbol = symbol
        self.badge = badge
    }
}

public struct WhatsNewPresentation: Equatable, Sendable {
    public let currentVersion: String
    public let previousVersion: String?
    public let entries: [WhatsNewEntry]
}

public enum WhatsNewCatalog {
    /// Newest first.
    public static let entries: [WhatsNewEntry] = [
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Creality SPARKX i7"),
            description: String(localized: "The SPARKX i7 now has its own slicer profiles for all four nozzle sizes, picked by themselves when you connect it over Wi-Fi. Its camera and the spools in its filament unit show up in the app too."),
            symbol: "printer",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Import OrcaSlicer Profiles"),
            description: String(localized: "Bring your own printer, filament and process profiles from OrcaSlicer. In Print setup, open the printer list and tap Import OrcaSlicer profiles. It takes .json files and the bundles OrcaSlicer exports."),
            symbol: "tray.and.arrow.down",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "See When Your Printer Is Offline"),
            description: String(localized: "If a Wi-Fi printer can't be reached, the app now says so instead of showing its last values. The notice goes away by itself when the printer answers again."),
            symbol: "wifi.slash",
            badge: String(localized: "IMPROVED")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Print Notifications"),
            description: String(localized: "When you leave the app, the notification now tells you when the print should be done, not an old percentage. Its buttons work with the app closed, and you also hear about a finished print while the app is open."),
            symbol: "bell.badge",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Centauri Carbon 2 Accepts More Files"),
            description: String(localized: "Printing over Wi-Fi no longer fails with error 1021 when the file name has letters like ü or ’ or Chinese characters, or when the upload was interrupted."),
            symbol: "paperplane",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Bed Leveling and Nozzle Temperature"),
            description: String(localized: "The bed leveling switch now works on Creality printers, and the Snapmaker U1 shows the temperature of the nozzle in use, not always the first one."),
            symbol: "ruler",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.24.1",
            title: String(localized: "Slicing Progress"),
            description: String(localized: "On plates with several parts, the progress no longer starts over with every part. The percentage only goes up."),
            symbol: "gauge.with.dots.needle.67percent",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Time-lapse Videos"),
            description: String(localized: "Turn on Time-lapse before you print and your printer records a video. Browse, download and share the videos from the Printer tab or Files > Media. It works over Wi-Fi only, and some printers can record but not send their videos."),
            symbol: "timelapse",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Your Saved Models in Files"),
            description: String(localized: "Signed in to MakerWorld, Printables, Nexprint or Cults3D? The models you saved or liked there now show up in Files, next to the ones on your device."),
            symbol: "bookmark",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Save the Model File"),
            description: String(localized: "A new button next to Edit 3D in Print setup saves the original model file to your device. Changes you made in the app are not part of it."),
            symbol: "square.and.arrow.down",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Klipper Printers Update Live"),
            description: String(localized: "Klipper printers and the Snapmaker U1 now report changes within about a second, and the app reconnects by itself after a dropped connection."),
            symbol: "bolt.horizontal",
            badge: String(localized: "IMPROVED")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Snapmaker U1 Spool Colours"),
            description: String(localized: "The Snapmaker U1 now shows the colours of its spools. Spools you enter by hand no longer disappear, and stay until the printer reports a new one in that slot."),
            symbol: "paintpalette",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.24.0",
            title: String(localized: "Centauri Carbon 2 over Wi-Fi"),
            description: String(localized: "Status and camera now connect as soon as you switch the printer to Wi-Fi or enter its access code, without restarting the app."),
            symbol: "wifi",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Skip a Part on the Centauri Carbon 2"),
            description: String(localized: "One part came loose? Skip it and let the rest finish, over Wi-Fi or Elegoo Cloud, in multicolour prints too. It needs a print of 2 to 10 parts sliced with this version, and it is still a test feature."),
            symbol: "xmark.square",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Several Models on One Plate"),
            description: String(localized: "Add another model to the plate, pick several files at once, or make copies of a model or part. You can move, turn and remove each one."),
            symbol: "square.grid.2x2",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "A Colour for Each Part"),
            description: String(localized: "Tap a part, a copy or an added model in Print setup and pick which of your printer's spools it prints from."),
            symbol: "paintpalette",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Model Photos in Full Screen"),
            description: String(localized: "Tap a photo of a model or a comment to see it full screen and zoom in, or open all photos as a grid."),
            symbol: "photo.on.rectangle.angled",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Reinforce Prime Tower"),
            description: String(localized: "Printing supports in another material? A new switch in the support settings keeps the tower's outer wall in one material, so it is less likely to split."),
            symbol: "building.2",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Standard Quality Has Changed"),
            description: String(localized: "Standard now uses the layer height your printer's maker recommends. On some printers, prints will look different and take more or less time than before. Only layer heights your nozzle can print are offered."),
            symbol: "ruler",
            badge: String(localized: "IMPROVED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Big Models Slice Better"),
            description: String(localized: "Large, detailed models need far less memory and slice faster, so the app no longer closes on many of them. The screen stays on while slicing."),
            symbol: "gauge.with.dots.needle.67percent",
            badge: String(localized: "IMPROVED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "The Right Spools and Temperatures"),
            description: String(localized: "Each material prints with its own temperature, flow and speed limit. Sliced files print from the spools they were made for, and Klipper printers load the spools you picked."),
            symbol: "slider.horizontal.3",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Fewer Failed Slices"),
            description: String(localized: "Fixed crashes with tree supports and damaged files, and models with narrow walls that were refused. PrusaSlicer projects keep their cut-outs and support blockers, and a project no longer replaces your own settings."),
            symbol: "wrench.and.screwdriver",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Steadier Cloud Printing"),
            description: String(localized: "Cloud printers show as online again once they are back, and slow printer downloads no longer stop a print. A print that is still being sent is no longer shown as failed."),
            symbol: "icloud.and.arrow.up",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "Centauri Carbon 2 Fixes"),
            description: String(localized: "The time left no longer jumps, the number of layers shows when you join a running print, and Wi-Fi prints without a Canvas no longer pause before the first layer."),
            symbol: "printer",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.23.0",
            title: String(localized: "G-code Preview & More"),
            description: String(localized: "The preview shows the right layers, speeds and long print times. Models packed in a ZIP open, a Wi-Fi camera left open no longer fills the memory, and signing in through the browser no longer closes the app."),
            symbol: "square.stack.3d.up",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.22.1.42",
            title: String(localized: "Cults3D & PrintPal Models"),
            description: String(localized: "Browse and download models from Cults3D and PrintPal right in the app. PrintPal needs no account, Cults3D asks for a free one when you download."),
            symbol: "magnifyingglass",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.22.1.42",
            title: String(localized: "SlicePilot in Your Language"),
            description: String(localized: "The app now speaks German, French, Spanish, Italian and Russian. Switch any time with the gear on Home."),
            symbol: "globe",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.22.1.41",
            title: String(localized: "Anycubic LAN Mode Fixed"),
            description: String(localized: "Kobra 3, S1 and X printers are found on your Wi-Fi again, with camera, temperatures and printing working in LAN mode. The false nozzle heating warning is gone too."),
            symbol: "wifi",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.22.1",
            title: String(localized: "Slicing Progress & Prime Tower Fixes"),
            description: String(localized: "Added live progress updates while slicing large multi-colour models instead of pausing at 5%, and improved prime tower sizing and automatic placement inside the printable area."),
            symbol: "gauge.with.dots.needle.67percent",
            badge: String(localized: "FIX")
        ),
        WhatsNewEntry(
            version: "1.22.0",
            title: String(localized: "OrcaSlicer 2.5 Engine"),
            description: String(localized: "The slicing engine moved to OrcaSlicer 2.5.4, adding Bambu Lab H2C, H2D Pro, A2L and X2D profiles and a sturdier prime tower for multi-colour prints."),
            symbol: "cpu",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.4",
            title: String(localized: "Printables Browser Sign-In"),
            description: String(localized: "Added a Sign in via browser option for Printables, so you can sign in through your browser with email, 2FA, Apple, Google, or SSO just like MakerWorld."),
            symbol: "safari",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.4",
            title: String(localized: "Live 3D Customizer Preview"),
            description: String(localized: "Preview your customized MakerWorld model in interactive 3D with filament colours right above the form, then reuse it to slice in one tap."),
            symbol: "cube.transparent",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.4",
            title: String(localized: "MakerWorld Customizer & Fusion Support"),
            description: String(localized: "Fixed customization errors, stale multi-file templates, and sign-in/source handoff in the web editor. Fusion (.f3d) designs now open in a native form."),
            symbol: "wand.and.stars",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.1.3",
            title: String(localized: "Pick Your Filament Profile"),
            description: String(localized: "When your printer reports its spools, a new Filament profile row lets you choose the exact preset for each one - Rapid PETG, PETG HF, Silk PLA and more - in single- and multi-colour prints. Your pick is remembered per slot."),
            symbol: "slider.horizontal.3",
            badge: String(localized: "FIXED")
        ),
        WhatsNewEntry(
            version: "1.1.3",
            title: String(localized: "Clearer Cloud Printing"),
            description: String(localized: "Elegoo Cloud uploads now show real progress. Bambu Cloud prints send the filaments they really use, and if the cloud refuses a job you can export it as a .gcode.3mf instead."),
            symbol: "icloud.and.arrow.up",
            badge: String(localized: "IMPROVED")
        ),
        WhatsNewEntry(
            version: "1.1.0",
            title: String(localized: "Cleaner Colour Changes"),
            description: String(localized: "Dark filament bleeding into light colours? In Advanced settings \u{2192} Colour changes, raise the flush multiplier or set how much to purge between any two colours."),
            symbol: "paintpalette",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.0",
            title: String(localized: "3D Text Engraving & Embossing"),
            description: String(localized: "Carve or raise your own text on any face in Edit 3D. Text wraps onto curved surfaces, and SlicePilot warns you before slicing if it hangs off an edge, cuts through a thin wall or would print badly."),
            symbol: "textformat",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.0",
            title: String(localized: "Slice Without a Printer"),
            description: String(localized: "No printer connected yet? Open a model, slice it and save the G-code. Tell us which printer you have and slicing is set up for it."),
            symbol: "scissors",
            badge: String(localized: "NEW")
        ),
        WhatsNewEntry(
            version: "1.1.0",
            title: String(localized: "Steadier Printer Connections"),
            description: String(localized: "Centauri Carbon monitoring keeps reconnecting when the printer goes offline, and signing back in to Elegoo Cloud with Google takes one tap."),
            symbol: "wifi",
            badge: String(localized: "IMPROVED")
        ),
    ]

    /// The version the catalog is resolved against: "1.22.1" build "42" becomes "1.22.1.42".
    public static func releaseID(version: String, build: String?) -> String {
        guard let build, Int(build) != nil else { return version }
        let parts = version.split(separator: ".").map(String.init)
        return (parts + Array(repeating: "0", count: max(0, 3 - parts.count)) + [build]).joined(separator: ".")
    }

    /// A release id without its build part, as shown to people.
    public static func displayVersion(_ releaseID: String) -> String {
        releaseID.split(separator: ".").prefix(3).joined(separator: ".")
    }

    /// Numeric dotted-version comparison ("1.10.0" > "1.9.2"); non-numeric parts count as 0.
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// - Known previous version: every entry newer than it, up to and including the current one.
    /// - No stored version but the app was used before (tracking arrived in 1.1.0): every entry
    ///   up to the current version.
    /// - Fresh install: nil.
    public static func resolve(
        currentVersion: String,
        previousVersion: String?,
        usedBefore: Bool,
        catalog: [WhatsNewEntry] = entries
    ) -> WhatsNewPresentation? {
        let notNewer = catalog.filter { compare($0.version, currentVersion) != .orderedDescending }
        if let previousVersion, !previousVersion.isEmpty {
            guard compare(previousVersion, currentVersion) == .orderedAscending else { return nil }
            let delta = notNewer.filter { compare($0.version, previousVersion) == .orderedDescending }
            return delta.isEmpty ? nil : WhatsNewPresentation(
                currentVersion: currentVersion, previousVersion: previousVersion, entries: delta
            )
        }
        guard usedBefore, !notNewer.isEmpty else { return nil }
        return WhatsNewPresentation(currentVersion: currentVersion, previousVersion: nil, entries: notNewer)
    }
}

/// Android `WhatsNewStore`: remembers the last version the user saw.
public struct WhatsNewStore {
    public static let lastVersionKey = "slicepilot.whats_new_last_version"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// What to show on this launch. Fresh installs (and launches with nothing new) are stamped
    /// silently so the next update knows exactly which version it came from.
    public func checkForLaunch(currentVersion: String) -> WhatsNewPresentation? {
        let previous = defaults.string(forKey: Self.lastVersionKey)
        let presentation = WhatsNewCatalog.resolve(
            currentVersion: currentVersion,
            previousVersion: previous,
            usedBefore: previous == nil && hasPriorUserDefaults()
        )
        if presentation == nil && previous != currentVersion {
            markSeen(currentVersion)
        }
        return presentation
    }

    public func markSeen(_ version: String) {
        defaults.set(version, forKey: Self.lastVersionKey)
    }

    /// Any of the app's own settings means 1.0.0 ran here before tracking existed.
    private func hasPriorUserDefaults() -> Bool {
        defaults.dictionaryRepresentation().keys.contains { key in
            key.hasPrefix("slicepilot.") && key != Self.lastVersionKey
                || key.hasPrefix("elegoo_cloud.")
        }
    }
}
