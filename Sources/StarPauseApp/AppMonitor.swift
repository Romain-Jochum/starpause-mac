import AppKit
import Foundation
import StarPauseCore

@MainActor
public final class AppMonitor {
    private let daemonClient: DaemonClient
    private let onIntercept: (RuleTarget, BlockStatus, String?) -> Void
    private var observers: [NSObjectProtocol] = []
    private var sweepTimer: Timer?
    private var lastPromptedAt: [String: Date] = [:]

    public init(
        daemonClient: DaemonClient,
        onIntercept: @escaping (RuleTarget, BlockStatus, String?) -> Void
    ) {
        self.daemonClient = daemonClient
        self.onIntercept = onIntercept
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
    }

    private func sweepRunningApps() {
        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated, !app.isHidden else { continue }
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
        case .blockedBySchedule, .dailyLimitReached:
            app.hide()
            app.terminate()
            if showOverlay {
                triggerOverlayIfNeeded(target: target, status: status, now: now)
            }
        case .requiresPause:
            app.hide()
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

    public func terminateApp(bundleIdentifier: String) {
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleIdentifier && !app.isTerminated {
            app.hide()
            app.terminate()
        }
    }

    public func activateApp(bundleIdentifier: String) {
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleIdentifier }) {
            running.unhide()
            running.activate(options: [.activateAllWindows])
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }
}
