//
//  GcodeLines.swift
//

import Foundation

/// The lines of a G-code file, one after the other. The file is mapped, not loaded: a detailed model makes more
/// than 150 MB of G-code, which the app reads right after the slice, when it already uses the most memory.
struct GcodeLines {
    private let data: Data

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        self.data = data
    }

    var byteCount: Int { data.count }

    func forEach(_ body: (String) -> Void) {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count {
                // Foundation's string functions leave temporary objects behind, which add up over millions of lines.
                autoreleasepool {
                    for _ in 0..<1000 where start < bytes.count {
                        let end = memchr(base + start, 0x0A, bytes.count - start).map { base.distance(to: $0) } ?? bytes.count
                        let hasReturn = end > start && bytes[end - 1] == 0x0D
                        body(String(decoding: bytes[start..<(hasReturn ? end - 1 : end)], as: UTF8.self))
                        start = end + 1
                    }
                }
            }
        }
    }
}
