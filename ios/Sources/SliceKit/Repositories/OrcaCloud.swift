//
//  OrcaCloud.swift
//
//  Port of Android `repo/OrcaCloud.kt`: the user's own profiles from Orca Cloud, where OrcaSlicer 2.4 and
//  later keeps them. Uses the sign-in of OrcaSlicer itself (`OrcaCloudServiceAgent.cpp`): Orca's login page in
//  a web view, which talks to the app through the `wx` message handler, and for Google, Apple and GitHub the
//  browser, which ends on our own `localhost` page.
//
//  That sign-in could also change and delete profiles. This only ever reads them.
//

import CryptoKit
import Foundation
import Security

public actor OrcaCloud {
    public struct Session: Codable, Sendable, Equatable {
        public var access: String
        public var refresh: String
        /// Empty when the account has none.
        public var name: String
    }

    /// One profile as Orca Cloud keeps it: `json` is what OrcaSlicer would have saved as a preset file.
    public struct Profile: Sendable {
        public let name: String
        public let json: Data
    }

    public enum Problem: Error, Equatable {
        /// The sign-in is over: taken back, or not used for too long.
        case signedOut
        case http(Int)
        case unexpectedAnswer
    }

    /// One attempt to sign in. The answer has to carry its `state`, and only its `verifier` makes the code worth anything.
    public struct Attempt: Sendable, Identifiable {
        public let id = UUID()
        let verifier = OrcaCloud.randomText(32)
        let state = OrcaCloud.randomText(16)

        public init() {}

        /// What the login page asks for with `get_login_cmd`.
        public func loginConfig(port: UInt16) -> String {
            let config: [String: Any] = [
                "action": "login_config",
                "backend_url": OrcaCloud.authURL,
                "apikey": OrcaCloud.publicKey,
                "pkce": [
                    "code_challenge": OrcaCloud.encode(Data(SHA256.hash(data: Data(verifier.utf8)))),
                    "code_challenge_method": "S256",
                    "state": state,
                    "redirect_uri": "http://localhost:\(port)/callback",
                    "loopback_port": Int(port),
                ] as [String: Any],
            ]
            return (try? JSONSerialization.data(withJSONObject: config)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }

        /// Reads the browser's request to our `localhost` page; nil when it is not the answer.
        public func parseCallback(_ target: String) -> BambuCallbackResult? {
            guard let parts = URLComponents(string: "http://localhost\(target)"), parts.path == "/callback" else { return nil }
            func value(_ name: String) -> String? {
                parts.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
            }
            if let error = value("error_description") ?? value("error") { return .error(error) }
            guard value("orca_state") ?? value("state") == state, let code = value("code") else { return nil }
            return .ticket(code)
        }

        /// The session in the page's `user_login` message, after a sign-in with email and password.
        public func parseLogin(_ data: [String: Any]) -> Session? {
            guard data["state"] as? String == state,
                  let access = data["token"] as? String, !access.isEmpty,
                  let refresh = data["refresh_token"] as? String, !refresh.isEmpty
            else { return nil }
            return Session(access: access, refresh: refresh, name: OrcaCloud.firstText(data, "nickname", "name", "username"))
        }
    }

    public static let loginURL = URL(string: "https://cloud.orcaslicer.com/orcaslicer-login")!
    /// The port OrcaSlicer itself asks for first.
    public static let loginPort: UInt16 = 41172
    private static let authURL = "https://auth.orcaslicer.com"
    private static let apiURL = "https://api.orcaslicer.com"
    /// Names the project at the login server; the same in every copy of OrcaSlicer, and no secret.
    private static let publicKey = "sb_publishable_lvVe_whOi80SU9BPSxM1kA_tbt9AbR_"
    /// Where a printer is and how to get into it. Nothing for slicing, so it stays out of the app.
    private static let connectionKeys = ["print_host", "printhost_"]

    private let auth: String
    private let api: String
    private let keychainService: String
    private var loaded: Session??
    /// Requests that use the refresh token wait for each other: it works once.
    private var refreshing: Task<Session, Error>?

    public init() {
        self.init(auth: Self.authURL, api: Self.apiURL, keychainService: "slicepilot.orca-cloud")
    }

    init(auth: String, api: String, keychainService: String) {
        self.auth = auth
        self.api = api
        self.keychainService = keychainService
    }

    // MARK: Session

    public var session: Session? {
        if let loaded { return loaded }
        let stored = readKeychain()
        loaded = .some(stored)
        return stored
    }

    public func save(_ session: Session?) {
        loaded = .some(session)
        SecItemDelete(keychainQuery as CFDictionary)
        guard let session, let data = try? JSONEncoder().encode(session) else { return }
        var item = keychainQuery
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        // The session still lasts until the app is closed.
        if status != errSecSuccess { NSLog("[OrcaCloud] session not stored (\(status))") }
    }

    private var keychainQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: "session"]
    }

    private func readKeychain() -> Session? {
        var request = keychainQuery
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    /// Trades the code from the browser for a session, and keeps it.
    public func signIn(code: String, attempt: Attempt) async throws {
        let body = ["auth_code": code, "code_verifier": attempt.verifier]
        var tries: UInt64 = 0
        while true {
            do {
                let answer = try await request("POST", "\(auth)/auth/v1/token?grant_type=pkce", body: body)
                save(try Self.parseTokens(answer, fallbackName: ""))
                return
            } catch let error as URLError where tries < 4 && error.code != .cancelled {
                // Right after the browser closes, the network can still be away for a moment.
                tries += 1
                try await Task.sleep(nanoseconds: tries * 500_000_000)
            }
        }
    }

    /// Forgets the sign-in here, and tells Orca Cloud when it can be reached. Other devices stay signed in.
    public func signOut() async {
        guard let old = session else { return }
        save(nil)
        _ = try? await request("POST", "\(auth)/auth/v1/logout?scope=local", token: old.access, body: [:])
    }

    // MARK: Profiles

    /// Every profile of the account.
    public func profiles() async throws -> [Profile] {
        guard var current = session else { throw Problem.signedOut }
        if Self.expiresSoon(current.access) { current = try await refreshed(current) }
        let url = "\(api)/api/v1/sync/pull"
        do {
            return try Self.parseProfiles(await request("GET", url, token: current.access))
        } catch Problem.http(401) {
            current = try await refreshed(current)
            return try Self.parseProfiles(await request("GET", url, token: current.access))
        }
    }

    private func refreshed(_ old: Session) async throws -> Session {
        if let refreshing { return try await refreshing.value }
        let task = Task { try await self.refresh(old) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    /// The new pair is saved before anything else happens.
    private func refresh(_ old: Session) async throws -> Session {
        do {
            let answer = try await request(
                "POST", "\(auth)/auth/v1/token?grant_type=refresh_token", body: ["refresh_token": old.refresh]
            )
            let new = try Self.parseTokens(answer, fallbackName: old.name)
            // Signed out while this was on its way: stay signed out.
            guard session == old else { throw Problem.signedOut }
            save(new)
            return new
        } catch Problem.http(let code) where [400, 401, 403].contains(code) {
            if session == old { save(nil) }
            throw Problem.signedOut
        }
    }

    static func expiresSoon(_ token: String, now: Date = Date()) -> Bool {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return false }
        var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expires = (json["exp"] as? NSNumber)?.doubleValue
        else { return false }
        return now.timeIntervalSince1970 > expires - 60
    }

    static func parseProfiles(_ answer: Data) throws -> [Profile] {
        guard let json = try? JSONSerialization.jsonObject(with: answer) as? [String: Any] else { throw Problem.unexpectedAnswer }
        return (json["upserts"] as? [[String: Any]] ?? []).compactMap { row in
            guard var content = row["content"] as? [String: Any] else { return nil }
            let name = firstText(content, "name").isEmpty ? firstText(row, "name") : firstText(content, "name")
            guard !name.isEmpty else { return nil }
            content["name"] = name
            content = content.filter { item in !connectionKeys.contains { item.key.hasPrefix($0) } }
            return (try? JSONSerialization.data(withJSONObject: content)).map { Profile(name: name, json: $0) }
        }
    }

    private static func parseTokens(_ answer: Data, fallbackName: String) throws -> Session {
        guard let json = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty,
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty
        else { throw Problem.unexpectedAnswer }
        let about = (json["user"] as? [String: Any])?["user_metadata"] as? [String: Any] ?? [:]
        let name = firstText(about, "display_name", "nickname", "full_name", "name", "username")
        return Session(access: access, refresh: refresh, name: name.isEmpty ? fallbackName : name)
    }

    // MARK: Requests

    private func request(_ method: String, _ url: String, token: String? = nil, body: [String: String]? = nil) async throws -> Data {
        guard let url = URL(string: url) else { throw Problem.unexpectedAnswer }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        req.setValue("SlicePilot/\(version)-ios", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.publicKey, forHTTPHeaderField: "apikey")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        // No cache: this is the user's account.
        let (data, answer) = try await Self.web.data(for: req)
        let code = (answer as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ... 299).contains(code) else { throw Problem.http(code) }
        return data
    }

    private static let web = URLSession(configuration: .ephemeral)

    // MARK: Pages

    /// True for an address on Orca's login page, the only page that may talk to the app.
    public static func isLoginPage(_ url: URL?) -> Bool { origin(url) == origin(loginURL) }

    /// True for the address that starts a sign-in with Google, Apple or GitHub.
    public static func isBrowserSignIn(_ url: URL?) -> Bool {
        origin(url) == authURL && url?.path == "/auth/v1/authorize"
    }

    private static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host, url.user == nil, url.port == nil else { return nil }
        return "\(scheme)://\(host)"
    }

    private static func firstText(_ json: [String: Any], _ keys: String...) -> String {
        for key in keys {
            if let text = json[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return ""
    }

    private static func randomText(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return encode(Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
