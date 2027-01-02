//
//  BambuFtps.swift
//
//  Files to and from Bambu Lab printers over implicit FTPS (:990), in the order curl and ftplib use.
//
//  X1C, P2S and H2D run vsFTPd. It answers the TLS handshake of a data connection only after the command that
//  needs the connection, and it wants the TLS session of the control connection there ("522 session reuse
//  required"). Network.framework can't use a session again on another port, Secure Transport can (`SSLSetPeerID`).
//

import Darwin
import Foundation
import Security

enum BambuFtps {
    static let port: UInt16 = 990

    /// Printers that announced TLS for the data connection and then did not get it going, as an A1 may.
    private static let plainDataHosts = LockedBox<Set<String>>([])

    /// Sends `file` and returns when the printer has all of it. A broken-off upload starts over.
    static func upload(
        _ file: URL,
        as name: String,
        host: String,
        accessCode: String,
        watch: TransferWatch,
        onPercent: @escaping @Sendable (Int) -> Void
    ) async throws {
        try await retrying(host: host, limit: 3) { plainData in
            try await run(watch) {
                let session = try FtpsSession(host: host, accessCode: accessCode, plainData: plainData, watch: watch)
                defer { session.close() }
                do {
                    let size = try fileSize(file)
                    if try !session.store(file, size: size, as: name, onPercent: onPercent) {
                        try waitForWholeFile(name, size: size, session: session, accessCode: accessCode, watch: watch)
                    }
                } catch is CancellationError {
                    session.removeCancelled(name)
                    throw CancellationError()
                }
            }
        }
    }

    static func list(_ folder: String, host: String, accessCode: String) async throws -> String {
        let watch = TransferWatch()
        return try await retrying(host: host, limit: 1) { plainData in
            try await run(watch) {
                let session = try FtpsSession(host: host, accessCode: accessCode, plainData: plainData, watch: watch)
                defer { session.close() }
                return try session.list(folder)
            }
        }
    }

    static func download(
        _ path: String,
        to target: URL,
        host: String,
        accessCode: String,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let watch = TransferWatch()
        try await retrying(host: host, limit: 1) { plainData in
            try await run(watch) {
                let session = try FtpsSession(host: host, accessCode: accessCode, plainData: plainData, watch: watch)
                defer { session.close() }
                try session.retrieve(path, to: target, onBytes: onBytes)
            }
        }
    }

    static func delete(_ path: String, host: String, accessCode: String) async throws {
        let watch = TransferWatch()
        try await run(watch) {
            let session = try FtpsSession(host: host, accessCode: accessCode, plainData: false, watch: watch)
            defer { session.close() }
            let (code, _) = try session.command("DELE \(path)")
            guard (200...299).contains(code) else {
                throw LanPrinterError.message(String(localized: "Bambu FTPS delete failed (\(code))."))
            }
        }
    }

    /// Tries again after a lost connection, up to `limit` times in all, and without TLS on the data connection
    /// for a printer that can't do it.
    private static func retrying<T: Sendable>(
        host: String,
        limit: Int,
        _ work: (_ plainData: Bool) async throws -> T
    ) async throws -> T {
        var plainData = plainDataHosts.get().contains(host)
        var failures = 0
        var backBy: ContinuousClock.Instant?
        while true {
            var away = false
            do {
                let result = try await work(plainData)
                if plainData { plainDataHosts.update { $0.insert(host) } }
                return result
            } catch let lost as FtpsSession.Lost {
                if lost.stage == .dataTLS { plainData.toggle() }
                // Once the printer has answered, the phone may just need a while to be back on the Wi-Fi.
                if lost.stage == .connect, let backBy { away = ContinuousClock.now < backBy }
                if lost.stage != .connect { backBy = .now + .seconds(45) }
                if !away, lost.stage != .dataTLS || !plainData {
                    // A printer that does not answer at all is asked only twice, each time takes 10 s.
                    failures += lost.stage == .connect && (lost.reason as? POSIXError)?.code == .ETIMEDOUT ? 2 : 1
                    guard failures < limit else {
                        FirebaseTelemetry.logEvent("lan_bambu_ftps_lost", parameters: [
                            "stage": "\(lost.stage)", "code": "\(lost.code ?? 0)", "reason": "\(lost.reason)", "platform": "ios",
                        ])
                        throw LanPrinterError.message(lost.message(host: host))
                    }
                }
            }
            try await Task.sleep(for: .seconds(away ? 2 : failures < 2 ? 1 : 10))
        }
    }

    /// The printer has not confirmed the upload. An A1 may still be writing the file out and some never say so.
    private static func waitForWholeFile(
        _ name: String,
        size: Int64,
        session: FtpsSession,
        accessCode: String,
        watch: TransferWatch
    ) throws {
        let end = ContinuousClock.now + .seconds(120)
        while true {
            // The first connection is still waiting for its answer.
            let second: FtpsSession
            do {
                second = try FtpsSession(host: session.host, accessCode: accessCode, plainData: false, watch: watch)
            } catch let lost as FtpsSession.Lost {
                throw FtpsSession.Lost(stage: .transfer, reason: lost.reason, code: lost.code)
            }
            defer { second.close() }
            switch try second.size(of: name) {
            case .bytes(size), .unknown: return
            case .missing: throw FtpsSession.Lost(stage: .transfer, reason: POSIXError(.ECONNABORTED))
            case .bytes: break
            }
            let next = ContinuousClock.now + .seconds(5)
            guard next < end else { throw FtpsSession.Lost(stage: .transfer, reason: POSIXError(.ETIMEDOUT)) }
            if try session.confirms(name, size: size, seconds: 5) { return }
            while ContinuousClock.now < next {
                try watch.check()
                usleep(200_000)
            }
        }
    }

    /// Runs blocking work away from Swift's own threads; cancelling the task stops it at the next wait.
    static func run<T: Sendable>(_ watch: TransferWatch, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try work() })
                }
            }
        } onCancel: {
            watch.cancel()
        }
    }

    static func fileSize(_ file: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// Shared by everything one transfer does, so that it stops when the user cancels or, before a print, the app was
/// suspended for long.
final class TransferWatch: @unchecked Sendable {
    private let beforePrint: Bool
    private let lock = NSLock()
    private var cancelled = false
    private var last = ContinuousClock.now

    init(beforePrint: Bool = false) { self.beforePrint = beforePrint }

    func cancel() { lock.withLock { cancelled = true } }

    /// Called at least every few seconds while the app runs.
    func check() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            let gap = last.duration(to: .now)
            last = .now
            // iOS may have suspended the app for hours. A print must not start that late, there may be another one on the bed.
            if beforePrint, gap > .seconds(600) {
                throw LanPrinterError.message(String(localized: "The app was in the background too long, so the print wasn't started. Please try again."))
            }
        }
    }
}

/// One login at the printer's file service. Everything here blocks.
private final class FtpsSession {
    enum Stage { case connect, dataTLS, transfer }

    /// The connection failed or broke off, so another try may work.
    struct Lost: Error {
        let stage: Stage
        let reason: Error
        /// What the printer said about it, if anything.
        var code: Int?

        func message(host: String) -> String {
            // Too many open connections, maybe from another app.
            if stage == .connect, code == 421 {
                return String(localized: "Printer is busy — wait for the current operation to finish.")
            }
            if let code { return String(localized: "Bambu FTPS transfer failed (\(code)).") }
            return stage == .connect ? LanPrinterClient.unreachableMessage(ip: host) : LanPrinterClient.slowWifiMessage
        }
    }

    enum RemoteSize { case bytes(Int64), missing, unknown }

    let host: String
    private let watch: TransferWatch
    private let control: LanStream
    private var received = Data()
    private var protectsData = true
    /// The name under which Secure Transport keeps the TLS session for the data connections.
    private let tlsSession = UUID().uuidString

    init(host: String, accessCode: String, plainData: Bool, watch: TransferWatch) throws {
        self.host = host
        self.watch = watch
        do {
            control = try LanStream(host: host, port: BambuFtps.port, watch: watch)
        } catch let reason as POSIXError {
            throw Lost(stage: .connect, reason: reason)
        }
        do {
            try control.startTLS(session: tlsSession, seconds: 15)
        } catch let reason as POSIXError {
            // "421 There are too many connections" comes without TLS.
            throw Lost(stage: .connect, reason: reason, code: Int(String(decoding: control.firstBytes.prefix(3), as: UTF8.self)))
        }
        let (greeting, _) = try reply()
        guard (200...299).contains(greeting) else {
            throw LanPrinterError.message(String(localized: "Bambu FTPS greeting failed (\(greeting))."))
        }
        _ = try command("USER bblp")
        let (login, _) = try command("PASS \(accessCode)")
        guard (200...299).contains(login) else {
            throw LanPrinterError.message(String(localized: "Bambu FTPS rejected Access Code (\(login))."))
        }
        _ = try command("PBSZ 0")
        if plainData {
            protectsData = false
        } else {
            protectsData = (200...299).contains(try command("PROT P").code)
        }
        if !protectsData { _ = try command("PROT C") }
        _ = try command("TYPE I")
    }

    func close() {
        try? control.write(Data("QUIT\r\n".utf8), seconds: 2)
        control.finish()
        control.close()
    }

    // MARK: Commands

    func command(_ line: String, seconds: Double = 30) throws -> (code: Int, text: String) {
        do {
            try control.write(Data((line + "\r\n").utf8), seconds: 30)
        } catch let reason as POSIXError {
            throw Lost(stage: .transfer, reason: reason)
        }
        return try reply(seconds: seconds)
    }

    private func reply(seconds: Double = 30) throws -> (code: Int, text: String) {
        let first = try line(seconds: seconds)
        let code = Int(first.prefix(3)) ?? 0
        if first.dropFirst(3).hasPrefix("-") {
            while try !line(seconds: seconds).hasPrefix("\(code) ") {}
        }
        return (code, first)
    }

    private func line(seconds: Double) throws -> String {
        while true {
            if let end = received.firstIndex(of: 0x0A) {
                let text = String(decoding: received[..<end], as: UTF8.self)
                received = Data(received[received.index(after: end)...])
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            do {
                let more = try control.read(seconds: seconds)
                guard !more.isEmpty else { throw POSIXError(.ECONNRESET) }
                received.append(more)
            } catch let reason as POSIXError {
                throw Lost(stage: .transfer, reason: reason)
            }
        }
    }

    /// The answer to something that failed on the data connection, which often names the cause.
    private func code(for lost: Lost) -> Lost {
        guard let code = try? reply(seconds: 3).code, code >= 400 else { return lost }
        return Lost(stage: lost.stage, reason: lost.reason, code: code)
    }

    // MARK: Transfers

    /// Opens a data connection for `line`: TCP first, then the command, then TLS.
    private func open(_ line: String) throws -> (data: LanStream?, code: Int) {
        let (passive, text) = try command("PASV")
        guard passive == 227, let port = Self.passivePort(text) else {
            throw LanPrinterError.message(String(localized: "Bambu FTPS PASV failed (\(passive))."))
        }
        let data: LanStream
        do {
            data = try LanStream(host: host, port: port, watch: watch)
            try control.write(Data((line + "\r\n").utf8), seconds: 30)
        } catch let reason as POSIXError {
            throw Lost(stage: .transfer, reason: reason)
        }
        var isSecure = !protectsData
        func secure() throws {
            guard !isSecure else { return }
            isSecure = true
            do {
                try data.startTLS(session: tlsSession, seconds: 20)
            } catch let reason as POSIXError {
                throw code(for: Lost(stage: .dataTLS, reason: reason))
            }
        }
        let answer: Int
        do {
            answer = try reply(seconds: protectsData ? 8 : 30).code
        } catch let lost as Lost where protectsData && (lost.reason as? POSIXError)?.code == .ETIMEDOUT {
            // Perhaps this printer answers only after the handshake.
            try secure()
            answer = try reply().code
        }
        guard (100...199).contains(answer) else {
            data.close()
            if answer == 522, !protectsData {
                // This printer does want TLS here, so the try before only had a bad connection.
                throw Lost(stage: .dataTLS, reason: POSIXError(.ECONNABORTED), code: answer)
            }
            return (nil, answer)
        }
        try secure()
        return (data, answer)
    }

    private static func passivePort(_ text: String) -> UInt16? {
        let numbers = text.dropFirst(4).split { !$0.isNumber }.compactMap { Int($0) }
        guard numbers.count >= 6 else { return nil }
        return UInt16(exactly: numbers[4] * 256 + numbers[5])
    }

    /// Sends the file; false when the printer has not said within 25 s that it has all of it.
    func store(_ file: URL, size: Int64, as name: String, onPercent: (Int) -> Void) throws -> Bool {
        // After a lost connection the printer may still hold the try before open, for minutes. Both would write into
        // one file, or this one would have to wait (vsFTPd).
        _ = try command("DELE /\(name)")
        let (data, answer) = try open("STOR /\(name)")
        guard let data else {
            throw LanPrinterError.message(String(localized: "Bambu FTPS STOR failed (\(answer)). Check SD card."))
        }
        defer { data.close() }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var sent: Int64 = 0
        var shown = -1
        do {
            while true {
                let count = try autoreleasepool {
                    let piece = try input.read(upToCount: 64 * 1024) ?? Data()
                    try data.write(piece, seconds: 30)
                    return piece.count
                }
                guard count > 0 else { break }
                sent += Int64(count)
                let percent = Int(sent * 100 / max(size, 1))
                if percent != shown {
                    shown = percent
                    onPercent(percent)
                }
            }
        } catch is CancellationError {
            data.abort()
            throw CancellationError()
        } catch let reason as POSIXError {
            let lost = code(for: Lost(stage: .transfer, reason: reason))
            throw Self.storageProblem(lost.code) ?? lost
        }
        data.finish()
        // The data connection stays open until the answer: closing it could throw away what is still on its way.
        return try confirms(name, size: size, seconds: 25)
    }

    /// Whether the printer says that it has the whole file; false when it says nothing for `seconds`.
    func confirms(_ name: String, size: Int64, seconds: Double) throws -> Bool {
        let code: Int
        do {
            code = try reply(seconds: seconds).code
        } catch is Lost {
            return false
        }
        if (200...299).contains(code) { return true }
        if let problem = Self.storageProblem(code) { throw problem }
        // Some printers answer 426 although the file is complete.
        do {
            if case .bytes(size) = try self.size(of: name) { return true }
        } catch is Lost {}
        throw Lost(stage: .transfer, reason: POSIXError(.ECONNABORTED), code: code)
    }

    private static func storageProblem(_ code: Int?) -> LanPrinterError? {
        guard let code, [452, 552, 553].contains(code) else { return nil }
        return .message(String(localized: "Bambu FTPS STOR failed (\(code)). Check SD card."))
    }

    /// Leaves no half file behind that could be started at the printer.
    func removeCancelled(_ name: String) {
        control.ignoresCancel = true
        _ = try? reply(seconds: 3)
        _ = try? command("DELE /\(name)", seconds: 3)
    }

    func size(of name: String) throws -> RemoteSize {
        let (code, text) = try command("SIZE /\(name)")
        if code == 213, let bytes = Int64(text.dropFirst(4).trimmingCharacters(in: .whitespaces)) { return .bytes(bytes) }
        return code == 550 ? .missing : .unknown
    }

    func list(_ folder: String) throws -> String {
        let (data, answer) = try open("LIST \(folder)")
        guard let data else {
            if answer == 550 { return "" }
            throw LanPrinterError.message(String(localized: "Bambu FTPS LIST failed (\(answer))."))
        }
        defer { data.close() }
        var listing = Data()
        try receive(data) { listing.append($0) }
        _ = try? reply(seconds: 5)
        return String(decoding: listing, as: UTF8.self)
    }

    func retrieve(_ path: String, to target: URL, onBytes: (Int64) -> Void) throws {
        let (data, answer) = try open("RETR \(path)")
        guard let data else {
            throw LanPrinterError.message(String(localized: "Bambu FTPS transfer failed (\(answer))."))
        }
        defer { data.close() }
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = target.appendingPathExtension("part")
        fm.createFile(atPath: part.path, contents: nil)
        do {
            let output = try FileHandle(forWritingTo: part)
            defer { try? output.close() }
            var written: Int64 = 0
            try receive(data) {
                try output.write(contentsOf: $0)
                written += Int64($0.count)
                onBytes(written)
            }
            let done = try reply().code
            guard (200...299).contains(done), written > 0 else {
                throw LanPrinterError.message(String(localized: "Bambu FTPS transfer failed (\(done))."))
            }
        } catch {
            try? fm.removeItem(at: part)
            throw error
        }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: part, to: target)
    }

    private func receive(_ data: LanStream, _ take: (Data) throws -> Void) throws {
        do {
            while true {
                let more = try data.read(seconds: 30)
                if more.isEmpty { return }
                try autoreleasepool { try take(more) }
            }
        } catch let reason as POSIXError {
            throw code(for: Lost(stage: .transfer, reason: reason))
        }
    }
}

/// A TCP connection with a time limit for every wait, and TLS 1.2 on top after `startTLS`.
private final class LanStream {
    private var fd: Int32 = -1
    private var tls: SSLContext?
    private let watch: TransferWatch
    private var writeSeconds = 30.0
    /// What went wrong below TLS; Secure Transport itself only says "closed".
    private var problem: Error?
    private(set) var firstBytes = Data()
    var ignoresCancel = false

    init(host: String, port: UInt16, watch: TransferWatch) throws {
        self.watch = watch
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let found else { throw POSIXError(.EHOSTUNREACH) }
        defer { freeaddrinfo(found) }
        var reason: Error = POSIXError(.EHOSTUNREACH)
        for address in sequence(first: found, next: { $0.pointee.ai_next }) {
            do {
                try connect(address.pointee)
                return
            } catch {
                close()
                guard error is POSIXError else { throw error }
                reason = error
            }
        }
        throw reason
    }

    deinit { close() }

    private func connect(_ address: addrinfo) throws {
        fd = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
        guard fd >= 0 else { throw Self.lastError() }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        // iOS would buffer megabytes, and the percentage would be at 100 long before the printer has them.
        var buffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        if Darwin.connect(fd, address.ai_addr, address.ai_addrlen) == 0 { return }
        guard errno == EINPROGRESS else { throw Self.lastError() }
        try wait(for: POLLOUT, seconds: 10)
        var code: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length)
        if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }

    private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func wait(for event: Int32, seconds: Double) throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while true {
            if !ignoresCancel { try watch.check() }
            var entry = pollfd(fd: fd, events: Int16(event), revents: 0)
            let ready = poll(&entry, 1, 200)
            if ready > 0 { return }
            if ready < 0, errno != EINTR { throw Self.lastError() }
            if ready == 0, ContinuousClock.now >= end { throw POSIXError(.ETIMEDOUT) }
        }
    }

    // MARK: TLS

    /// `session` names the TLS session: a second connection with the same name uses it again.
    func startTLS(session: String, seconds: Double) throws {
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else { throw POSIXError(.ENOMEM) }
        SSLSetIOFuncs(
            context,
            { Unmanaged<LanStream>.fromOpaque($0).takeUnretainedValue().receiveForTLS($1, $2) },
            { Unmanaged<LanStream>.fromOpaque($0).takeUnretainedValue().sendForTLS($1, $2) }
        )
        SSLSetConnection(context, Unmanaged.passUnretained(self).toOpaque())
        SSLSetProtocolVersionMin(context, .tlsProtocol12)
        SSLSetProtocolVersionMax(context, .tlsProtocol12)
        // Bambu Lab printers sign their own certificates.
        SSLSetSessionOption(context, .breakOnServerAuth, true)
        let name = Array(session.utf8)
        SSLSetPeerID(context, name, name.count)
        tls = context
        writeSeconds = seconds
        while true {
            switch SSLHandshake(context) {
            case errSecSuccess: return
            case errSSLPeerAuthCompleted: continue
            case errSSLWouldBlock: try wait(for: POLLIN, seconds: seconds)
            default: throw problem ?? POSIXError(.ECONNRESET)
            }
        }
    }

    private func receiveForTLS(_ target: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        let wanted = length.pointee
        var got = 0
        defer { length.pointee = got }
        while got < wanted {
            let count = recv(fd, target + got, wanted - got, 0)
            if count > 0 {
                if firstBytes.count < 8 { firstBytes.append(Data(bytes: target + got, count: min(count, 8))) }
                got += count
            } else if count == 0 {
                return got == 0 ? errSSLClosedGraceful : errSSLClosedAbort
            } else if errno == EAGAIN {
                return errSSLWouldBlock
            } else if errno != EINTR {
                problem = Self.lastError()
                return errSSLClosedAbort
            }
        }
        return errSecSuccess
    }

    private func sendForTLS(_ source: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        do {
            try sendAll(UnsafeRawBufferPointer(start: source, count: length.pointee))
            return errSecSuccess
        } catch {
            problem = error
            length.pointee = 0
            return errSSLClosedAbort
        }
    }

    private func sendAll(_ bytes: UnsafeRawBufferPointer) throws {
        var sent = 0
        while sent < bytes.count {
            let count = send(fd, bytes.baseAddress! + sent, bytes.count - sent, 0)
            if count > 0 {
                sent += count
            } else if errno == EAGAIN {
                try wait(for: POLLOUT, seconds: writeSeconds)
            } else if errno != EINTR {
                throw Self.lastError()
            }
        }
    }

    // MARK: Reading and writing

    /// Writes everything; `seconds` is how long the other side may take nothing at all.
    func write(_ data: Data, seconds: Double) throws {
        if !ignoresCancel { try watch.check() }
        guard !data.isEmpty else { return }
        writeSeconds = seconds
        try data.withUnsafeBytes { bytes in
            guard let tls else { return try sendAll(bytes) }
            var sent = 0
            while sent < bytes.count {
                var count = 0
                let status = SSLWrite(tls, bytes.baseAddress! + sent, bytes.count - sent, &count)
                sent += count
                guard status == errSecSuccess else { throw problem ?? POSIXError(.ECONNRESET) }
            }
        }
    }

    /// What has arrived, at most 16 KB; empty at the end.
    func read(seconds: Double) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            var count = 0
            if let tls {
                let status = SSLRead(tls, &buffer, buffer.count, &count)
                if count == 0 {
                    switch status {
                    case errSecSuccess, errSSLWouldBlock: break
                    case errSSLClosedGraceful, errSSLClosedNoNotify: return Data()
                    default: throw problem ?? POSIXError(.ECONNRESET)
                    }
                }
            } else {
                count = recv(fd, &buffer, buffer.count, 0)
                if count == 0 { return Data() }
                if count < 0, errno != EAGAIN, errno != EINTR { throw Self.lastError() }
            }
            if count > 0 { return Data(buffer[..<count]) }
            try wait(for: POLLIN, seconds: seconds)
        }
    }

    /// Tells the other side that nothing more comes, so that it sees the end of the file and not a broken connection.
    func finish() {
        if let tls { SSLClose(tls) }
        shutdown(fd, SHUT_WR)
    }

    /// Throws away what has not been sent yet.
    func abort() {
        var now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
        close()
    }

    func close() {
        tls = nil
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }
}
