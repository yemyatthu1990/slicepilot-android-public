//
//  ZipArchiveReader.swift
//
//  Lightweight read-only ZIP archive reader backed by Apple's built-in `Compression` framework
//  (supports STORED method 0 and DEFLATE method 8). Used to inspect `.3mf` archives for
//  multi-plate definitions (`Metadata/model_settings.config`, `3D/3dmodel.model`) and embedded
//  slicer settings (`Metadata/project_settings.config`) without external dependencies.
//

import Compression
import Foundation

public struct ZipArchiveReader: Sendable {
    public struct Entry: Sendable {
        public let name: String
        public let method: UInt16
        public let compressedSize: Int
        public let uncompressedSize: Int
        public let localHeaderOffset: Int
    }

    private let data: Data
    public let entries: [Entry]

    public init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        self.init(data: data)
    }

    public init?(data: Data) {
        guard data.count >= 22 else { return nil }
        // Locate End of Central Directory (0x06054b50) within the last 65,557 bytes.
        let minOffset = max(0, data.count - 65_557)
        var eocdOffset = -1
        for i in stride(from: data.count - 22, through: minOffset, by: -1) {
            if data[i] == 0x50 && data[i + 1] == 0x4B && data[i + 2] == 0x05 && data[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { return nil }

        let totalEntries = Int(Self.u16(data, eocdOffset + 10))
        let cdSize = Int(Self.u32(data, eocdOffset + 12))
        let cdOffset = Int(Self.u32(data, eocdOffset + 16))
        guard cdOffset >= 0, cdOffset + cdSize <= data.count else { return nil }

        var parsed: [Entry] = []
        parsed.reserveCapacity(totalEntries)
        var pos = cdOffset
        let end = cdOffset + cdSize
        while pos + 46 <= end {
            guard Self.u32(data, pos) == 0x02014B50 else { break }
            let method = Self.u16(data, pos + 10)
            let compSize = Int(Self.u32(data, pos + 20))
            let uncompSize = Int(Self.u32(data, pos + 24))
            let nameLen = Int(Self.u16(data, pos + 28))
            let extraLen = Int(Self.u16(data, pos + 30))
            let commentLen = Int(Self.u16(data, pos + 32))
            let localOff = Int(Self.u32(data, pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLen <= end else { break }
            let name = String(data: data[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            parsed.append(Entry(
                name: name,
                method: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOff
            ))
            pos = nameStart + nameLen + extraLen + commentLen
        }
        self.data = data
        self.entries = parsed
    }

    public static func normalizePath(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }

    public func entry(named path: String) -> Entry? {
        let norm = Self.normalizePath(path)
        if let exact = entries.first(where: { Self.normalizePath($0.name) == norm }) {
            return exact
        }
        return entries.first(where: { Self.normalizePath($0.name).caseInsensitiveCompare(norm) == .orderedSame })
    }

    public func extract(_ entry: Entry, maxBytes: Int = 32 * 1024 * 1024) -> Data? {
        let off = entry.localHeaderOffset
        guard off >= 0, off + 30 <= data.count else { return nil }
        guard Self.u32(data, off) == 0x04034B50 else { return nil }
        let nameLen = Int(Self.u16(data, off + 26))
        let extraLen = Int(Self.u16(data, off + 28))
        let payloadStart = off + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else { return nil }
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxBytes else { return nil }

        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        if entry.method == 0 {
            return compressed
        }
        guard entry.method == 8 else { return nil }
        if entry.uncompressedSize == 0 { return Data() }

        let dstCap = max(entry.uncompressedSize, 64)
        var out = Data(count: dstCap)
        let decodedSize: Int = out.withUnsafeMutableBytes { dstBuf in
            compressed.withUnsafeBytes { srcBuf in
                guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                      let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    dstPtr,
                    dstCap,
                    srcPtr,
                    compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize > 0 else { return nil }
        out.count = decodedSize
        return out
    }

    public static func stripUtf8Bom(_ raw: Data) -> Data {
        if raw.count >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF {
            return raw.subdata(in: 3..<raw.count)
        }
        return raw
    }

    private static func u16(_ d: Data, _ i: Int) -> UInt16 {
        UInt16(d[i]) | (UInt16(d[i + 1]) << 8)
    }

    private static func u32(_ d: Data, _ i: Int) -> UInt32 {
        UInt32(d[i]) | (UInt32(d[i + 1]) << 8) | (UInt32(d[i + 2]) << 16) | (UInt32(d[i + 3]) << 24)
    }
}
