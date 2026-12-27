/// Layer heights to pick from, as far as the nozzle can print them.
public enum LayerHeights {
    private static let all: [Float] = [0.08, 0.10, 0.12, 0.16, 0.20, 0.24, 0.28, 0.32]

    /// A layer above 80% of the nozzle doesn't hold on to the one below. The slicer lowers it to that (slicepilot_fit_settings).
    public static func fits(_ height: Float, nozzle: Float) -> Bool {
        height <= nozzle * 0.8 + 0.001
    }

    public static func forNozzle(_ nozzle: Float) -> [Float] {
        let fitting = all.filter { fits($0, nozzle: nozzle) }
        return fitting.isEmpty ? [all[0]] : fitting
    }
}
