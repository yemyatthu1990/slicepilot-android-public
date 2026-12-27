/// The whole number of a value that comes from a file or a printer. `Int(_:)` ends the app when that is NaN, infinite or
/// huge; this gives 0 for NaN and stops at the largest 32-bit numbers, as Kotlin's `toInt()` does.
extension Double {
    public var wholeNumber: Int { isNaN ? 0 : Int(min(max(self, Double(Int32.min)), Double(Int32.max))) }
}

extension Float {
    public var wholeNumber: Int { Double(self).wholeNumber }
}
