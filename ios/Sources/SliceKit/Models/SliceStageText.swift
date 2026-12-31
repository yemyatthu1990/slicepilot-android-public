import Foundation

/// The engine reports progress with English OrcaSlicer stage text ("Generating infill toolpath 136 / 150",
/// "Generating G-code: seam occlusion raycast", ...). Map it onto a handful of user-facing phases in the
/// app language; unknown text passes through unchanged. The "n / m" counters are left out: they start over with every
/// step of every part, which looks like a loop. The percent shows the progress.
public enum SliceStageText {
    private static let rules: [(prefixes: [String], phase: @Sendable () -> String)] = [
        (["Loading model"], { String(localized: "Loading model") }),
        (["Shifted model to fit prime tower"], { String(localized: "Moved model to fit the prime tower") }),
        (["Generating G-code"], { String(localized: "Generating G-code") }),
        (["Generating support", "Support:", "Checking support necessity"], { String(localized: "Generating supports") }),
        (["Detect overhangs"], { String(localized: "Detecting overhangs") }),
        (["Generating skirt"], { String(localized: "Generating skirt and brim") }),
        (["Generating infill"], { String(localized: "Generating infill") }),
        (["Generating walls"], { String(localized: "Generating walls") }),
        (["Optimizing toolpath", "Finalizing layers"], { String(localized: "Optimizing toolpaths") }),
        (["Slicing", "Assigning regions", "Segmenting", "Merging colour regions", "Applying colour regions", "Z contour"], { String(localized: "Slicing model") }),
    ]

    public static func localize(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let rule = rules.first(where: { $0.prefixes.contains(where: { text.hasPrefix($0) }) }) else { return raw }
        return rule.phase()
    }
}

/// The engine's errors are English sentences too. Those a user can do something about have a text of their own.
public enum SliceErrorText {
    public static func localize(_ raw: String) -> String {
        switch raw {
        case "Not enough memory":
            String(localized: "This device doesn't have enough memory to slice this. Try fewer models at once or a larger layer height.")
        default:
            raw
        }
    }
}
