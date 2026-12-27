import Foundation

/// Which of a printer's slicer presets the Draft, Standard and Quality levels stand for.
public enum QualityTiers {
    /// Standard is the "Standard" preset closest to the one the printer's maker starts with
    /// (`makerDefault`, which not every list offers), Draft the next coarser and Quality the next
    /// finer preset. A printer without such a step uses its Standard preset there too.
    public static func pick(tier: String, presets: [String], makerDefault: String?, nozzle: Float) -> String? {
        let maker = String((makerDefault ?? "").prefix { $0 != ";" })
        let own = presets.first { $0 == maker } ?? presets.first { title($0) == title(maker) }
        let makerHeight = height(own ?? maker)
        let wanted = makerHeight > 0 && (own != nil || makerHeight < nozzle * 0.8 - 0.001) ? makerHeight : nozzle / 2

        func closest(_ from: [String]) -> String? {
            func distance(_ preset: String) -> (Int, Int, Float) {
                (Int((abs(height(preset) - wanted) * 1000).rounded()), preset == own ? 0 : 1, -height(preset))
            }
            return from.min { distance($0) < distance($1) }
        }
        guard let standard = closest(named("Standard", in: presets)) ?? own ?? closest(presets) else { return nil }

        func preferring(_ word: String, _ steps: [String]) -> [String] {
            let fitting = named(word, in: steps)
            return fitting.isEmpty ? steps : fitting
        }
        switch tier {
        case "Draft":
            return preferring("Draft", presets.filter { height($0) > height(standard) })
                .min { height($0) < height($1) } ?? standard
        case "Quality":
            return preferring("Optimal", presets.filter { height($0) > 0 && height($0) < height(standard) })
                .reduce(nil) { best, next in best.map { height($0) >= height(next) } == true ? best : next } ?? standard
        default:
            return standard
        }
    }

    private static func named(_ word: String, in presets: [String]) -> [String] {
        presets.filter { $0.range(of: word, options: .caseInsensitive) != nil }
    }

    /// Presets are called after their layer height: "0.20mm Standard @…", "0.24 Draft @…".
    private static func height(_ preset: String) -> Float {
        let number = preset.drop { $0 == " " }.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        return number.contains(".") ? Float(number) ?? 0 : 0
    }

    private static func title(_ preset: String) -> String {
        preset.prefix { $0 != "@" }.trimmingCharacters(in: .whitespaces)
    }
}
