//
//  BambuPrintFile.swift
//
//  Packs G-code the way Bambu Lab printers print it (Android `ensureBambu3mf`).
//

import CryptoKit
import Foundation
import zlib

/// A `.gcode.3mf` with nothing but the G-code, compressed: some of these printers take only 75 KB a second.
struct BambuPrintFile {
    let url: URL
    let md5: String
    private let isTemporary: Bool

    init(gcode: URL) throws {
        isTemporary = !gcode.lastPathComponent.lowercased().hasSuffix(".3mf")
        url = isTemporary
            ? FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gcode.3mf")
            : gcode
        do {
            if isTemporary { try Self.pack(gcode, as: "Metadata/plate_1.gcode", into: url) }
            md5 = try Self.md5(of: url)
        } catch {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    func remove() {
        if isTemporary { try? FileManager.default.removeItem(at: url) }
    }

    private static func pieces(of file: URL, _ take: (Data) throws -> Void) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while try autoreleasepool(invoking: {
            guard let piece = try input.read(upToCount: 256 * 1024), !piece.isEmpty else { return false }
            try take(piece)
            return true
        }) {}
    }

    private static func md5(of file: URL) throws -> String {
        var md5 = Insecure.MD5()
        try pieces(of: file) { md5.update(data: $0) }
        return md5.finalize().map { String(format: "%02X", $0) }.joined()
    }

    /// A ZIP archive with one file, piece by piece: a big print has more than 100 MB of G-code.
    private static func pack(_ source: URL, as name: String, into target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        let nameBytes = Data(name.utf8)
        // The sizes are filled in at the end.
        try output.write(contentsOf: header(0x0403_4B50, crc: 0, packed: 0, size: 0, name: nameBytes) + nameBytes)

        var stream = z_stream()
        guard deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { deflateEnd(&stream) }
        var crc = zlib.crc32(0, nil, 0)
        var size = 0
        var packed = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        func deflatePiece(_ piece: Data, flush: Int32) throws {
            try piece.withUnsafeBytes { bytes in
                stream.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(piece.count)
                repeat {
                    let count = try buffer.withUnsafeMutableBufferPointer { room in
                        stream.next_out = room.baseAddress
                        stream.avail_out = uInt(room.count)
                        guard deflate(&stream, flush) != Z_STREAM_ERROR else { throw CocoaError(.fileWriteUnknown) }
                        return room.count - Int(stream.avail_out)
                    }
                    packed += count
                    try output.write(contentsOf: Data(buffer[..<count]))
                } while stream.avail_out == 0
            }
        }
        try pieces(of: source) { piece in
            crc = piece.withUnsafeBytes { zlib.crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt(piece.count)) }
            size += piece.count
            try deflatePiece(piece, flush: Z_NO_FLUSH)
        }
        guard size > 0 else { throw LanPrinterError.message(String(localized: "Sliced G-code file is empty.")) }
        try deflatePiece(Data(), flush: Z_FINISH)

        let directory = header(0x0201_4B50, crc: UInt32(crc), packed: packed, size: size, name: nameBytes) + nameBytes
        let end = littleEndian([
            (0x0605_4B50, 4), (0, 4), (1, 2), (1, 2), (directory.count, 4), (30 + nameBytes.count + packed, 4), (0, 2),
        ])
        try output.write(contentsOf: directory + end)
        try output.seek(toOffset: 0)
        try output.write(contentsOf: header(0x0403_4B50, crc: UInt32(crc), packed: packed, size: size, name: nameBytes))
    }

    /// The header of the file in the archive (`0x04034B50`), or its entry in the directory at the end (`0x02014B50`).
    private static func header(_ signature: Int, crc: UInt32, packed: Int, size: Int, name: Data) -> Data {
        let isDirectory = signature == 0x0201_4B50
        var fields = [(signature, 4)]
        if isDirectory { fields.append((20, 2)) }
        // 0x21 is 1 January 1980, the first day a ZIP archive knows.
        fields += [
            (20, 2), (0, 2), (Int(Z_DEFLATED), 2), (0, 2), (0x21, 2),
            (Int(crc), 4), (packed, 4), (size, 4), (name.count, 2), (0, 2),
        ]
        if isDirectory { fields += [(0, 6), (0, 4), (0, 4)] }
        return littleEndian(fields)
    }

    private static func littleEndian(_ fields: [(value: Int, bytes: Int)]) -> Data {
        var data = Data()
        for field in fields {
            for byte in 0..<field.bytes { data.append(UInt8(truncatingIfNeeded: field.value >> (byte * 8))) }
        }
        return data
    }
}
