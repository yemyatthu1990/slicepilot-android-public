//
//  PrintNotificationManager.swift
//
//  iOS counterpart of Android's `PrintForegroundService.kt` + `PrintNotificationTracker`:
//  - Tracks active print sessions across Cloud/LAN/Demo status ticks with the same 45 s start
//    grace window.
//  - Delivers local UserNotifications for print completion, stop, and printer errors (with sound
//    and banner), plus a silent one with Pause / Resume / Stop actions while backgrounded. iOS pauses
//    the app seconds after it is left, so that one says when the print will be done, not how far it is.
//

import Foundation
import UIKit
import UserNotifications

public enum PrintNotificationAction: String, Sendable {
    case pause = "SLICEPILOT_ACTION_PAUSE"
    case resume = "SLICEPILOT_ACTION_RESUME"
    case stop = "SLICEPILOT_ACTION_STOP"
}

private final class PrintNotificationDelegateProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let printerKey = "printer"

    let resultId: String
    var onAction: (@Sendable (PrintNotificationAction, _ printerKey: String, _ title: String, _ handled: @escaping @Sendable () -> Void) -> Void)?

    init(resultId: String) {
        self.resultId = resultId
    }

    /// C++ interop imports the options as `Int`. The selector turns a mismatch into an error; without it Swift only
    /// warns, and iOS drops "Print completed" while the app is open.
    @objc(userNotificationCenter:willPresentNotification:withCompletionHandler:)
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (Int) -> Void
    ) {
        let options: UNNotificationPresentationOptions = notification.request.identifier == resultId ? [.banner, .sound, .list] : []
        completionHandler(Int(options.rawValue))
    }

    @objc(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let content = response.notification.request.content
        if let onAction, let action = PrintNotificationAction(rawValue: response.actionIdentifier),
           let printerKey = content.userInfo[Self.printerKey] as? String {
            onAction(action, printerKey, content.title, completionHandler)
        } else {
            completionHandler()
        }
    }
}

@MainActor
public final class PrintNotificationManager {
    private nonisolated static let progressNotificationId = "slicepilot.print.progress"
    private nonisolated static let resultNotificationId = "slicepilot.print.result"
    private static let activeCategoryId = "SLICEPILOT_PRINT_ACTIVE"
    private static let pausedCategoryId = "SLICEPILOT_PRINT_PAUSED"
    private static let graceSeconds: TimeInterval = 45

    /// Carries a button out on the printer with this key. Returns the state it was in, nil when it did not answer.
    public var onControlAction: ((PrintNotificationAction, _ printerKey: String) async -> PrintJobState?)?

    private let delegateProxy = PrintNotificationDelegateProxy(resultId: PrintNotificationManager.resultNotificationId)
    private var active: Bool = false
    private var justStarted: Bool = false
    private var startedAt: Date = .distantPast
    /// What the printer said last, whether or not a print is being followed.
    private var lastReport: (printerKey: String, state: PrintJobState)? = nil
    private var sawActiveState: Bool = false
    private var lastActive: (printerKey: String, printerName: String, status: PrintStatus)? = nil
    private var expectedEnd: Date? = nil
    private var postedText: String? = nil
    private var isCarryingOut: Bool = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var categoriesRegistered: Bool = false
    private var authorizationRequested: Bool = false

    public init() {
        delegateProxy.onAction = { [weak self] action, printerKey, title, handled in
            Task { @MainActor [weak self] in
                self?.beginBackgroundTask()
                handled()  // from here on only the background task keeps iOS from pausing the app
                await self?.carryOut(action, printerKey: printerKey, title: title)
                self?.endBackgroundTask()
            }
        }
        setupCategoriesIfNeeded()
        // Left over when iOS or the user closed the app during a print.
        removeProgress()
    }

    private func setupCategoriesIfNeeded() {
        guard !categoriesRegistered else { return }
        categoriesRegistered = true
        let center = UNUserNotificationCenter.current()
        center.delegate = delegateProxy

        let pauseAction = UNNotificationAction(
            identifier: PrintNotificationAction.pause.rawValue,
            title: String(localized: "Pause"),
            options: []
        )
        let resumeAction = UNNotificationAction(
            identifier: PrintNotificationAction.resume.rawValue,
            title: String(localized: "Resume"),
            options: []
        )
        let stopAction = UNNotificationAction(
            identifier: PrintNotificationAction.stop.rawValue,
            title: String(localized: "Stop"),
            options: [.destructive]
        )

        let activeCat = UNNotificationCategory(
            identifier: Self.activeCategoryId,
            actions: [pauseAction, stopAction],
            intentIdentifiers: [],
            options: []
        )
        let pausedCat = UNNotificationCategory(
            identifier: Self.pausedCategoryId,
            actions: [resumeAction, stopAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([activeCat, pausedCat])
    }

    public func requestAuthorizationIfNeeded() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    public func begin(justStarted: Bool) {
        setupCategoriesIfNeeded()
        requestAuthorizationIfNeeded()
        active = true
        self.justStarted = justStarted
        startedAt = Date()
        sawActiveState = false
        lastActive = nil
        expectedEnd = nil
    }

    public func reset(clearDelivered: Bool = false) {
        active = false
        justStarted = false
        startedAt = .distantPast
        sawActiveState = false
        lastActive = nil
        expectedEnd = nil
        if clearDelivered { removeProgress() }
    }

    public func onAppBackgrounded() {
        postProgress()
    }

    public func onAppForegrounded() {
        removeProgress()
    }

    public func onStatus(printerKey: String, printerName: String, status: PrintStatus) {
        let state = status.state
        let previous = lastReport
        if state != .connecting { lastReport = (printerKey, state) }

        // Auto-arm tracking when an active print is discovered on a connected printer.
        if !active && status.live && (state == .printing || state == .paused || state == .pausing || state == .resuming || state == .stopping) {
            begin(justStarted: false)
        }
        guard active else { return }

        if state.isTerminal {
            // Until the new print runs, a printer may go on reporting how the one before it ended.
            if justStarted, previous == nil || previous!.printerKey != printerKey || previous!.state == state {
                if Date().timeIntervalSince(startedAt) >= Self.graceSeconds { reset(clearDelivered: true) }
                return
            }
            reset(clearDelivered: true)
            postResult(title: String(localized: "Printing on \(printerName)"), body: resultText(state))
            return
        }

        if state == .idle {
            guard status.live else { return }
            if sawActiveState {
                let text = resultText(lastActive?.status.state == .stopping ? .stopped : .completed)
                reset(clearDelivered: true)
                postResult(title: String(localized: "Printing on \(printerName)"), body: text)
            } else if !justStarted || Date().timeIntervalSince(startedAt) >= Self.graceSeconds {
                reset(clearDelivered: true)
            }
            return
        }

        if state == .connecting { return }

        // Active print states: printing, paused, pausing, resuming, stopping.
        sawActiveState = true
        justStarted = false
        lastActive = (printerKey, printerName, status)
        if status.live {
            expectedEnd = status.remainingSec.flatMap { $0 > 0 ? Date().addingTimeInterval(TimeInterval($0)) : nil }
        }
        postProgressInBackground()
    }

    private func carryOut(_ action: PrintNotificationAction, printerKey: String, title: String) async {
        postedText = nil  // iOS removes a notification when one of its buttons is tapped
        isCarryingOut = true
        let wasFollowing = active
        let state = await onControlAction?(action, printerKey)
        isCarryingOut = false
        guard let state else {
            postResult(title: title, body: String(localized: "The printer didn't answer. Open the app and try again."))
            return
        }
        if !state.isInProgress, !wasFollowing {
            postResult(title: title, body: resultText(state))  // the print ended while the app was closed
        } else {
            postProgressInBackground()
        }
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "PrintNotificationAction") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func postProgressInBackground() {
        if !isCarryingOut, UIApplication.shared.applicationState == .background { postProgress() }
    }

    /// Stays as it is until the app is opened again, so it only says what is still true hours later.
    private func postProgress() {
        guard let (printerKey, printerName, status) = lastActive, let text = progressText(status) else {
            removeProgress()
            return
        }
        guard text != postedText else { return }
        postedText = text

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Printing on \(printerName)")
        content.body = text
        content.categoryIdentifier = status.state.isPaused ? Self.pausedCategoryId : Self.activeCategoryId
        content.userInfo = [PrintNotificationDelegateProxy.printerKey: printerKey]
        content.interruptionLevel = .passive

        let req = UNNotificationRequest(
            identifier: Self.progressNotificationId,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func removeProgress() {
        postedText = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.progressNotificationId])
    }

    private func postResult(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .active

        let req = UNNotificationRequest(
            identifier: Self.resultNotificationId,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func resultText(_ state: PrintJobState) -> String {
        switch state {
        case .stopping, .stopped: String(localized: "Print stopped")
        case .error: String(localized: "Printer reported an error")
        default: String(localized: "Print completed")
        }
    }

    private func progressText(_ status: PrintStatus) -> String? {
        if status.state.isPaused { return "\(String(localized: "Paused")) · \(status.progress)%" }
        guard status.state != .stopping, let expectedEnd, expectedEnd > Date() else { return nil }
        let time = Date.FormatStyle.dateTime.hour().minute()
        let isToday = Calendar.current.isDateInToday(expectedEnd)
        return String(localized: "Done around \(expectedEnd.formatted(isToday ? time : time.weekday()))")
    }
}
