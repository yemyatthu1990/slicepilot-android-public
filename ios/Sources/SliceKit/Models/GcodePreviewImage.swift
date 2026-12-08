//
//  GcodePreviewImage.swift
//
//  Port of `GcodeThumbnail.kt` + `GcodePreviewImage.kt`:
//  1. Reads an embedded `; thumbnail begin WxH N` PNG block from the G-code header if present.
//  2. Otherwise rasterises the parsed `GcodeToolpath` onto a 192x192 PNG in a crisp 3/4 isometric
//     view using CoreGraphics so every saved G-code row in Files has a real thumbnail.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum GcodePreviewImage {
    public static let maxPx: Int = 192
    private static let headerScanLines = 400
    private static let maxEncodedChars = 6 * 1024 * 1024
    private static let maxLayersToDraw = 180

    /// Extracts an embedded slicer PNG (`; thumbnail begin ...`) from the top of `url`, if present.
    public static func embeddedPng(url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Read up to 256 KB from the top of the file where slicer thumbnails live.
        guard let headData = try? handle.read(upToCount: 256 * 1024),
              let text = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1)
        else { return nil }

        let lines = text.split(whereSeparator: \.isNewline)
        var i = 0
        let limit = min(lines.count, headerScanLines)
        var declaredLen = 0
        while i < limit {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            i += 1
            if line.hasPrefix(";") {
                let body = line.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
                if body.hasPrefix("thumbnail begin ") || body.hasPrefix("thumbnail ") {
                    let parts = body.split(separator: " ")
                    if let last = parts.last, let n = Int(last), n > 0, n <= maxEncodedChars {
                        declaredLen = n
                        break
                    }
                }
            }
        }
        guard declaredLen > 0 else { return nil }

        var encoded = ""
        encoded.reserveCapacity(declaredLen)
        while i < lines.count && encoded.count < declaredLen {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            i += 1
            if !line.hasPrefix(";") { break }
            let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if body.lowercased().hasPrefix("thumbnail end") { break }
            encoded.append(body)
        }
        guard let raw = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
              looksLikePng(raw)
        else { return nil }
        return raw
    }

    /// Generates a PNG thumbnail (up to `maxPx` on its longest edge) for `url`.
    public static func renderPng(url: URL, maxPx: Int = maxPx) -> Data? {
        if let embedded = embeddedPng(url: url),
           let scaled = downscalePng(embedded, maxPx: maxPx)
        {
            return scaled
        }
        let toolpath = GcodeToolpathParser.parse(url: url)
        return renderToolpaths(toolpath, maxPx: maxPx)
    }

    private static func looksLikePng(_ data: Data) -> Bool {
        data.count > 8 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47
    }

    private static func downscalePng(_ data: Data, maxPx: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPx,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return encodePng(cg)
    }

    public static func renderToolpaths(_ toolpath: GcodeToolpath, maxPx: Int) -> Data? {
        guard !toolpath.layers.isEmpty else { return nil }
        let dx = toolpath.maxX - toolpath.minX
        let dy = toolpath.maxY - toolpath.minY
        guard dx > 0.01 || dy > 0.01 else { return nil }

        let cx = toolpath.centerX
        let cy = toolpath.centerY
        let cz = toolpath.centerZ

        // 3/4 isometric projection (yaw 45°, pitch 32°) matching the 3D preview look.
        let cosYaw: Float = 0.70710678
        let sinYaw: Float = 0.70710678
        let cosPitch: Float = 0.8480481
        let sinPitch: Float = 0.5299193

        func project(_ x: Float, _ y: Float, _ z: Float) -> (Float, Float) {
            let rx = (x - cx) * cosYaw - (y - cy) * sinYaw
            let ry = (x - cx) * sinYaw + (y - cy) * cosYaw
            let px = rx
            let py = ry * sinPitch - (z - cz) * cosPitch
            return (px, py)
        }

        let minZ = toolpath.layers.first?.z ?? 0
        // Compute projected 2D bounds across the bounding box corners.
        let xs = [toolpath.minX, toolpath.maxX]
        let ys = [toolpath.minY, toolpath.maxY]
        let zs = [minZ, toolpath.maxZ]
        var pMinX = Float.greatestFiniteMagnitude
        var pMaxX = -Float.greatestFiniteMagnitude
        var pMinY = Float.greatestFiniteMagnitude
        var pMaxY = -Float.greatestFiniteMagnitude
        for x in xs {
            for y in ys {
                for z in zs {
                    let (px, py) = project(x, y, z)
                    pMinX = min(pMinX, px); pMaxX = max(pMaxX, px)
                    pMinY = min(pMinY, py); pMaxY = max(pMaxY, py)
                }
            }
        }
        let spanX = max(pMaxX - pMinX, 1)
        let spanY = max(pMaxY - pMinY, 1)

        let size = max(32, maxPx)
        let pad = Float(size) * 0.12
        let scale = min((Float(size) - pad * 2) / spanX, (Float(size) - pad * 2) / spanY)
        let offX = (Float(size) - spanX * scale) * 0.5 - pMinX * scale
        let offY = (Float(size) - spanY * scale) * 0.5 - pMinY * scale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Flip to top-left origin so Y increases downward.
        ctx.translateBy(x: 0, y: CGFloat(size))
        ctx.scaleBy(x: 1, y: -1)

        // Subtle warm slate background matching the 3D preview plate aesthetic.
        ctx.setFillColor(CGColor(red: 0.13, green: 0.15, blue: 0.18, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

        // Subtle plate footprint outline at minZ.
        let p0 = project(toolpath.minX, toolpath.minY, minZ)
        let p1 = project(toolpath.maxX, toolpath.minY, minZ)
        let p2 = project(toolpath.maxX, toolpath.maxY, minZ)
        let p3 = project(toolpath.minX, toolpath.maxY, minZ)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        ctx.setLineWidth(1.0)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: CGFloat(p0.0 * scale + offX), y: CGFloat(p0.1 * scale + offY)))
        ctx.addLine(to: CGPoint(x: CGFloat(p1.0 * scale + offX), y: CGFloat(p1.1 * scale + offY)))
        ctx.addLine(to: CGPoint(x: CGFloat(p2.0 * scale + offX), y: CGFloat(p2.1 * scale + offY)))
        ctx.addLine(to: CGPoint(x: CGFloat(p3.0 * scale + offX), y: CGFloat(p3.1 * scale + offY)))
        ctx.closePath()
        ctx.strokePath()

        let palette: [(CGFloat, CGFloat, CGFloat)] = toolpath.filamentColors.map { parseHexRGB($0) }
        let defaultRGB: (CGFloat, CGFloat, CGFloat) = (0.91, 0.45, 0.24)

        let layerCount = toolpath.layers.count
        let strideStep = max(1, layerCount / maxLayersToDraw)
        ctx.setLineWidth(max(0.8, CGFloat(size) / 160.0))
        ctx.setLineCap(.round)

        var drawnAny = false
        for idx in Swift.stride(from: 0, to: layerCount, by: strideStep) {
            let layer = toolpath.layers[idx]
            guard !layer.segments.isEmpty else { continue }
            // Shade gently from darker bottom layers to brighter top layers for instant 3D depth.
            let t = layerCount > 1 ? CGFloat(idx) / CGFloat(layerCount - 1) : 1.0
            let shade = 0.62 + 0.38 * t
            let segStride = max(1, layer.segments.count / 240)

            var s = 0
            while s < layer.segments.count {
                let seg = layer.segments[s]
                s += segStride
                let rgb: (CGFloat, CGFloat, CGFloat) = {
                    let ti = Int(seg.tool)
                    if !palette.isEmpty {
                        let c = palette[min(ti, palette.count - 1)]
                        // Avoid white-on-white or near-black invisibility on dark slate.
                        return c
                    }
                    return defaultRGB
                }()
                let a = project(seg.x0, seg.y0, seg.z0)
                let b = project(seg.x1, seg.y1, seg.z1)
                ctx.setStrokeColor(CGColor(
                    red: min(1, rgb.0 * shade),
                    green: min(1, rgb.1 * shade),
                    blue: min(1, rgb.2 * shade),
                    alpha: 0.92
                ))
                ctx.beginPath()
                ctx.move(to: CGPoint(x: CGFloat(a.0 * scale + offX), y: CGFloat(a.1 * scale + offY)))
                ctx.addLine(to: CGPoint(x: CGFloat(b.0 * scale + offX), y: CGFloat(b.1 * scale + offY)))
                ctx.strokePath()
                drawnAny = true
            }
        }

        guard drawnAny, let cg = ctx.makeImage() else { return nil }
        return encodePng(cg)
    }

    private static func parseHexRGB(_ hex: String) -> (CGFloat, CGFloat, CGFloat) {
        let s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = s.hasPrefix("#") ? String(s.dropFirst()) : s
        let six = raw.count == 8 ? String(raw.dropFirst(2)) : raw
        guard six.count == 6, let v = UInt32(six, radix: 16) else {
            return (0.91, 0.45, 0.24)
        }
        return (
            CGFloat((v >> 16) & 0xFF) / 255.0,
            CGFloat((v >> 8) & 0xFF) / 255.0,
            CGFloat(v & 0xFF) / 255.0
        )
    }

    private static func encodePng(_ cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - G-code Header Thumbnail Injection (`GcodeThumbnail.kt`)

    private static let marker = "THUMBNAIL_BLOCK_START"
    private static let anchor = "; EXECUTABLE_BLOCK_START"
    private static let rowLength = 78

    /// Builds the standard Prusa/Orca/Bambu/Elegoo `; thumbnail begin WxH LEN` comment block.
    public static func buildThumbnailBlock(png: Data, width: Int, height: Int) -> String {
        let encoded = png.base64EncodedString()
        var out = "\n\n; \(marker)\n\n;\n; thumbnail begin \(width)x\(height) \(encoded.count)\n"
        var idx = encoded.startIndex
        while idx < encoded.endIndex {
            let end = encoded.index(idx, offsetBy: rowLength, limitedBy: encoded.endIndex) ?? encoded.endIndex
            out += "; \(encoded[idx..<end])\n"
            idx = end
        }
        out += "; thumbnail end\n; THUMBNAIL_BLOCK_END\n\n"
        return out
    }

    /// Returns true if the G-code file already embeds a thumbnail block in its header.
    public static func hasEmbeddedThumbnail(url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let chunk = (try? fh.read(upToCount: 48 * 1024)) ?? Data()
        guard let header = String(data: chunk, encoding: .utf8) ?? String(data: chunk, encoding: .isoLatin1) else {
            return false
        }
        return header.contains(marker) || header.lowercased().contains("; thumbnail begin ")
    }

    /// Injects a PNG thumbnail block into `url` (just before `; EXECUTABLE_BLOCK_START`, or at
    /// the top of the file if no anchor exists). No-op if the file already has a thumbnail.
    @discardableResult
    public static func injectThumbnail(fileURL: URL, png: Data, width: Int = 220, height: Int = 220) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber, size.int64Value > 0,
              !hasEmbeddedThumbnail(url: fileURL),
              let blockData = buildThumbnailBlock(png: png, width: width, height: height).data(using: .ascii)
        else { return false }

        let tmpURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(fileURL.lastPathComponent + ".thumb.tmp")
        try? FileManager.default.removeItem(at: tmpURL)
        guard FileManager.default.createFile(atPath: tmpURL.path, contents: nil),
              let src = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
              let out = try? FileHandle(forWritingTo: tmpURL)
        else {
            try? FileManager.default.removeItem(at: tmpURL)
            return false
        }

        defer { try? out.close() }
        let anchorBytes = Data(anchor.utf8)
        if let anchorRange = src.range(of: anchorBytes) {
            try? out.write(contentsOf: src[..<anchorRange.lowerBound])
            try? out.write(contentsOf: blockData)
            try? out.write(contentsOf: src[anchorRange.lowerBound...])
        } else {
            try? out.write(contentsOf: blockData)
            try? out.write(contentsOf: src)
        }
        try? out.synchronize()
        try? out.close()

        do {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            return false
        }
    }
}
