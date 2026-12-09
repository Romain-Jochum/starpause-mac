import AppKit
import ApplicationServices
import Combine
import Foundation
import StarPauseCore

@MainActor
public final class AppMonitor: ObservableObject {
    private static let fullScreenAttribute: CFString = "AXFullScreen" as CFString

    @Published public private(set) var accessibilityPermissionGranted: Bool = AXIsProcessTrusted()

    private let daemonClient: DaemonClient
    private let onIntercept: (RuleTarget, BlockStatus, String?) -> Void
    private var observers: [NSObjectProtocol] = []
    private var sweepTimer: Timer?
    private var lastPromptedAt: [String: Date] = [:]
    private var reduceTasks: [String: Task<Void, Never>] = [:]

    public init(
        daemonClient: DaemonClient,
        onIntercept: @escaping (RuleTarget, BlockStatus, String?) -> Void
    ) {
        self.daemonClient = daemonClient
        self.onIntercept = onIntercept
    }

    public func refreshAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        if accessibilityPermissionGranted != trusted {
            accessibilityPermissionGranted = trusted
        }
    }

    public func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if accessibilityPermissionGranted != trusted {
            accessibilityPermissionGranted = trusted
        }
        if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func start() {
        stop()
        let nc = NSWorkspace.shared.notificationCenter

        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.evaluate(app: app, showOverlay: true)
            }
        }

        let activateObs = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.evaluate(app: app, showOverlay: true)
            }
        }

        observers = [launchObs, activateObs]

        sweepTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sweepRunningApps()
            }
        }
    }

    public func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in observers {
            nc.removeObserver(obs)
        }
        observers.removeAll()
        sweepTimer?.invalidate()
        sweepTimer = nil
        for task in reduceTasks.values {
            task.cancel()
        }
        reduceTasks.removeAll()
    }

    private var hasWatchedAppRules: Bool {
        let config = daemonClient.state.config
        if config.limits.contains(where: { $0.isEnabled && $0.target.kind == .app }) {
            return true
        }
        return config.schedules.contains(where: { $0.isEnabled && $0.targets.contains(where: { $0.kind == .app }) })
    }

    private func sweepRunningApps() {
        guard hasWatchedAppRules else { return }
        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated, !app.isHidden else { continue }
            if let bundleId = app.bundleIdentifier, reduceTasks[bundleId] != nil {
                continue
            }
            evaluate(app: app, showOverlay: app.isActive)
        }
    }

    private func evaluate(app: NSRunningApplication, showOverlay: Bool) {
        guard let bundleId = app.bundleIdentifier, bundleId != "com.starpause.app" else { return }
        guard let target = matchWatchedApp(bundleId: bundleId) else { return }

        let now = Date()
        let status = daemonClient.blockStatus(for: target, at: now)

        switch status {
        case .allowed, .activeSession:
            return
        case .blockedBySchedule, .dailyLimitReached, .requiresPause:
            reduceApp(app)
            if showOverlay {
                triggerOverlayIfNeeded(target: target, status: status, now: now)
            }
        }
    }

    private func triggerOverlayIfNeeded(target: RuleTarget, status: BlockStatus, now: Date) {
        let last = lastPromptedAt[target.identifier] ?? .distantPast
        if now.timeIntervalSince(last) >= 3.0 {
            lastPromptedAt[target.identifier] = now
            onIntercept(target, status, nil)
        }
    }

    private func matchWatchedApp(bundleId: String) -> RuleTarget? {
        let config = daemonClient.state.config
        for rule in config.limits where rule.isEnabled && rule.target.kind == .app {
            if rule.target.identifier == bundleId {
                return rule.target
            }
        }
        for schedule in config.schedules where schedule.isEnabled {
            for target in schedule.targets where target.kind == .app {
                if target.identifier == bundleId {
                    return target
                }
            }
        }
        return nil
    }

    public func reduceApp(_ app: NSRunningApplication) {
        guard let bundleId = app.bundleIdentifier, !app.isTerminated else { return }
        if reduceTasks[bundleId] != nil {
            return
        }

        guard AXIsProcessTrusted() else {
            app.hide()
            return
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.5)

        let windows = axWindows(for: axApp)
        var fullScreenWindows: [AXUIElement] = []

        for window in windows {
            if axBoolAttribute(window, attribute: Self.fullScreenAttribute) == true {
                AXUIElementSetAttributeValue(window, Self.fullScreenAttribute, kCFBooleanFalse)
                fullScreenWindows.append(window)
            } else if axBoolAttribute(window, attribute: kAXMinimizedAttribute as CFString) != true {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        }

        if fullScreenWindows.isEmpty {
            app.hide()
            return
        }

        let task = Task { @MainActor [weak self] in
            defer {
                self?.reduceTasks.removeValue(forKey: bundleId)
            }

            for _ in 0..<18 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
                if Task.isCancelled { return }
                let anyStillFullScreen = fullScreenWindows.contains { window in
                    self?.axBoolAttribute(window, attribute: Self.fullScreenAttribute) == true
                }
                if !anyStillFullScreen {
                    break
                }
            }

            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled, let self else { return }

            let target = RuleTarget(kind: .app, identifier: bundleId)
            let currentStatus = self.daemonClient.blockStatus(for: target, at: Date())
            switch currentStatus {
            case .allowed, .activeSession:
                return
            case .blockedBySchedule, .dailyLimitReached, .requiresPause:
                break
            }

            for window in fullScreenWindows {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
            for window in self.axWindows(for: axApp) {
                if self.axBoolAttribute(window, attribute: kAXMinimizedAttribute as CFString) != true {
                    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                }
            }

            if !app.isTerminated {
                app.hide()
            }
        }
        reduceTasks[bundleId] = task
    }

    public func reduceApp(bundleIdentifier: String) {
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleIdentifier && !app.isTerminated {
            reduceApp(app)
        }
    }

    public func hideApp(bundleIdentifier: String) {
        reduceApp(bundleIdentifier: bundleIdentifier)
    }

    public func activateApp(bundleIdentifier: String) {
        if let existingTask = reduceTasks.removeValue(forKey: bundleIdentifier) {
            existingTask.cancel()
        }

        let matching = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == bundleIdentifier && !$0.isTerminated
        }
        if !matching.isEmpty {
            let trusted = AXIsProcessTrusted()
            for running in matching {
                if trusted {
                    let axApp = AXUIElementCreateApplication(running.processIdentifier)
                    AXUIElementSetMessagingTimeout(axApp, 0.5)
                    for window in axWindows(for: axApp) {
                        if axBoolAttribute(window, attribute: kAXMinimizedAttribute as CFString) == true {
                            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                        }
                    }
                }
                running.unhide()
                running.activate(options: [.activateAllWindows])
            }
            return
        }

        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }

    private func axWindows(for axApp: AXUIElement) -> [AXUIElement] {
        var windowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
        guard err == .success, let windows = windowsRef as? [AXUIElement] else {
            return []
        }
        return windows
    }

    private func axBoolAttribute(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &valueRef)
        guard err == .success else { return nil }
        if let boolValue = valueRef as? Bool {
            return boolValue
        }
        if let numberValue = valueRef as? NSNumber {
            return numberValue.boolValue
        }
        return nil
    }
}
