//
//  FirebaseTelemetry.swift
//
//  Firebase Analytics, Crashlytics, and Remote Config integration for SlicePilot iOS.
//  Mirrors Android `CrashlyticsEventTracker.kt` and `CloudRemoteConfig.kt`:
//  - Safe no-op when `GoogleService-Info.plist` is absent (e.g. clean open-source builds).
//  - Loads config from `Bundle.main` (Xcode / App Store) or `Bundle.module` (xtool SwiftPM).
//  - Exposes Elegoo Cloud runtime Remote Config overrides with strict regex sanitization.
//

import Foundation

#if canImport(FirebaseCore)
import FirebaseCore
#endif
#if canImport(FirebaseAnalytics)
import FirebaseAnalytics
#endif
#if canImport(FirebaseCrashlytics)
import FirebaseCrashlytics
#endif
#if canImport(FirebaseRemoteConfig)
import FirebaseRemoteConfig
#endif

public enum FirebaseTelemetry {
    public static let keyElegooClientId = "elegoo_cloud_client_id"
    public static let keyElegooMqttPrefix = "elegoo_cloud_mqtt_prefix"
    public static let keyElegooAgoraSource = "elegoo_cloud_agora_source"

    public static let defaultMqttPrefix = "elegooslicer_ios_"
    public static let defaultAgoraSource = "slicer"

    private static let lock = NSLock()
    private static nonisolated(unsafe) var configured = false
    private static nonisolated(unsafe) var lastEmergencyFetchAt: Date = .distantPast
    private static let emergencyRefreshCooldown: TimeInterval = 5 * 60

    private static let safeClientIdRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,64}$")
    private static let safeMqttPrefixRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,48}$")
    private static let safeAgoraSourceRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,32}$")

    /// Configures Firebase once at app startup if `GoogleService-Info.plist` is bundled.
    public static func configure() {
        let shouldInit = lock.withLock { () -> Bool in
            if configured { return false }
            configured = true
            return true
        }
        guard shouldInit else { return }

        #if canImport(FirebaseCore)
        if FirebaseApp.app() == nil {
            if let mainPath = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
               let options = FirebaseOptions(contentsOfFile: mainPath)
            {
                FirebaseApp.configure(options: options)
            } else if let modPath = Bundle.module.path(forResource: "GoogleService-Info", ofType: "plist", inDirectory: "config"),
                      let options = FirebaseOptions(contentsOfFile: modPath)
            {
                FirebaseApp.configure(options: options)
            } else {
                // Clean checkout without secrets/GoogleService-Info.plist — stay a safe no-op.
                return
            }
        }
        #endif

        #if canImport(FirebaseCrashlytics)
        Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(true)
        #endif

        #if canImport(FirebaseRemoteConfig)
        let rc = RemoteConfig.remoteConfig()
        let settings = RemoteConfigSettings()
        #if DEBUG
        settings.minimumFetchInterval = 60
        #else
        settings.minimumFetchInterval = 3600
        #endif
        rc.configSettings = settings
        rc.setDefaults([
            keyElegooClientId: "" as NSObject,
            keyElegooMqttPrefix: "" as NSObject,
            keyElegooAgoraSource: "" as NSObject,
        ])
        rc.fetchAndActivate { _, _ in }
        #endif
    }

    /// Logs an analytics event (and Crashlytics breadcrumb) with PII-safe string/number properties.
    public static func logEvent(_ name: String, parameters: [String: String] = [:]) {
        #if canImport(FirebaseCore)
        guard FirebaseApp.app() != nil else { return }
        #else
        return
        #endif

        #if canImport(FirebaseAnalytics)
        var cleanParams: [String: Any] = [:]
        for (k, v) in parameters {
            cleanParams[k] = String(v.prefix(100))
        }
        Analytics.logEvent(name, parameters: cleanParams.isEmpty ? nil : cleanParams)
        #endif

        #if canImport(FirebaseCrashlytics)
        Crashlytics.crashlytics().log("event \(name) \(parameters)")
        #endif
    }

    /// Records a non-fatal error in Crashlytics with custom metadata keys.
    public static func recordError(_ name: String, message: String, properties: [String: String] = [:]) {
        #if canImport(FirebaseCore)
        guard FirebaseApp.app() != nil else { return }
        #else
        return
        #endif

        #if canImport(FirebaseCrashlytics)
        let crashlytics = Crashlytics.crashlytics()
        for (k, v) in properties {
            crashlytics.setCustomValue(String(v.prefix(100)), forKey: k)
        }
        let err = NSError(
            domain: "world.yemyat.slicepilot.\(name)",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
        crashlytics.record(error: err)
        #endif
    }

    public static func elegooClientId(default buildDefault: String) -> String {
        let remote = remoteString(forKey: keyElegooClientId)
        if matches(remote, regex: safeClientIdRegex) {
            return remote
        }
        return buildDefault
    }

    public static func elegooMqttPrefix(default defaultPrefix: String = defaultMqttPrefix) -> String {
        let remote = remoteString(forKey: keyElegooMqttPrefix)
        // Only apply a Remote Config override if it isn't Android-specific (e.g. `elegooslicer_android_`).
        if matches(remote, regex: safeMqttPrefixRegex), !remote.lowercased().contains("android") {
            return remote
        }
        return defaultPrefix
    }

    public static func elegooAgoraSource(default defaultSource: String = defaultAgoraSource) -> String {
        let remote = remoteString(forKey: keyElegooAgoraSource)
        if matches(remote, regex: safeAgoraSourceRegex) {
            return remote
        }
        return defaultSource
    }

    /// Throttled non-blocking fetch (at most once every 5 minutes) when an auth error occurs.
    public static func refreshRemoteConfigSoon() {
        #if canImport(FirebaseCore) && canImport(FirebaseRemoteConfig)
        guard FirebaseApp.app() != nil else { return }
        let shouldFetch = lock.withLock { () -> Bool in
            let now = Date()
            guard now.timeIntervalSince(lastEmergencyFetchAt) >= emergencyRefreshCooldown else { return false }
            lastEmergencyFetchAt = now
            return true
        }
        guard shouldFetch else { return }
        let rc = RemoteConfig.remoteConfig()
        rc.fetch(withExpirationDuration: 0) { status, _ in
            if status == .success {
                rc.activate { _, _ in }
            }
        }
        #endif
    }

    private static func remoteString(forKey key: String) -> String {
        #if canImport(FirebaseCore) && canImport(FirebaseRemoteConfig)
        guard FirebaseApp.app() != nil else { return "" }
        return RemoteConfig.remoteConfig().configValue(forKey: key).stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        return ""
        #endif
    }

    private static func matches(_ value: String, regex: NSRegularExpression) -> Bool {
        guard !value.isEmpty else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }
}
