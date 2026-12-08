//
//  CameraStreamClient.swift
//
//  Phase 5.3 port of `android/app/src/main/java/world/yemyat/slicepilot/cloud/CameraStream.kt`.
//  Reads `multipart/x-mixed-replace` or single-frame JPEG LAN camera streams (Elegoo CC2 :8080,
//  CC1 :3031, OpenCentauri COSMOS uStreamer :8080/stream) by scanning JPEG SOI (0xFF 0xD8) and
//  EOI (0xFF 0xD9) markers and emitting raw JPEG frames over an `AsyncThrowingStream<Data, Error>`.
//

import Foundation

public enum CameraStreamError: LocalizedError, Sendable {
    case invalidURL(String)
    case httpError(Int, String)
    case unsupportedContentType(String)
    case eofNoFrames
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid camera stream URL (\(raw))."
        case .httpError(let code, let detail):
            return detail.isEmpty ? "Camera returned HTTP \(code)." : "Camera HTTP \(code): \(detail)"
        case .unsupportedContentType(let ct):
            return "Unsupported camera format (\(ct))."
        case .eofNoFrames:
            return "Camera stream closed before sending any frames."
        case .connectionFailed(let msg):
            return msg
        }
    }
}

public enum CameraStreamClient {
    /// Safety cap on a single JPEG frame buffer (4 MiB), matching `CameraStream.kt:30`.
    private static let maxFrameBytes = 4 * 1024 * 1024

    public static func isLikelyImageContentType(_ contentType: String?) -> Bool {
        let ct = contentType?.lowercased() ?? ""
        return ct.isEmpty
            || ct.contains("multipart/")
            || ct.contains("image/jpeg")
            || ct.contains("image/jpg")
            || ct.contains("application/octet-stream")
    }

    /// Streams decoded JPEG byte frames from an MJPEG HTTP endpoint.
    public static func frames(from urlString: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                guard let url = URL(string: urlString) else {
                    continuation.finish(throwing: CameraStreamError.invalidURL(urlString))
                    return
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 12
                config.timeoutIntervalForResource = 0
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }

                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
                req.setValue("multipart/x-mixed-replace, image/jpeg, */*", forHTTPHeaderField: "Accept")

                var framesEmitted = 0
                do {
                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        continuation.finish(throwing: CameraStreamError.connectionFailed("No HTTP response from camera."))
                        return
                    }
                    guard (200...299).contains(http.statusCode) else {
                        continuation.finish(throwing: CameraStreamError.httpError(http.statusCode, ""))
                        return
                    }
                    let ct = http.value(forHTTPHeaderField: "Content-Type")
                    guard isLikelyImageContentType(ct) else {
                        continuation.finish(throwing: CameraStreamError.unsupportedContentType(ct ?? "unknown"))
                        return
                    }

                    var frameBuf = Data()
                    frameBuf.reserveCapacity(128 * 1024)
                    var prev: UInt8 = 0
                    var inFrame = false

                    for try await b in bytes {
                        if Task.isCancelled { break }
                        if !inFrame {
                            if prev == 0xFF && b == 0xD8 {
                                frameBuf.removeAll(keepingCapacity: true)
                                frameBuf.append(0xFF)
                                frameBuf.append(0xD8)
                                inFrame = true
                            }
                        } else {
                            if frameBuf.count >= maxFrameBytes {
                                inFrame = false
                                frameBuf.removeAll(keepingCapacity: true)
                            } else {
                                frameBuf.append(b)
                                if prev == 0xFF && b == 0xD9 {
                                    inFrame = false
                                    let jpeg = frameBuf
                                    framesEmitted += 1
                                    continuation.yield(jpeg)
                                }
                            }
                        }
                        prev = b
                    }

                    if !Task.isCancelled && framesEmitted == 0 {
                        continuation.finish(throwing: CameraStreamError.eofNoFrames)
                    } else {
                        continuation.finish()
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: CameraStreamError.connectionFailed(error.localizedDescription))
                    }
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
