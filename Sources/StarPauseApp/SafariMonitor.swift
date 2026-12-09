import AppKit
import Foundation
import StarPauseCore

@MainActor
public final class SafariMonitor: ObservableObject {
    @Published public private(set) var automationPermissionDenied: Bool = false

    private let daemonClient: DaemonClient
    private let onIntercept: (RuleTarget, BlockStatus, String?) -> Void
    private var timer: Timer?
    private let listTabsScript: NSAppleScript?
    private var lastPromptedAt: [String: Date] = [:]

    private static let listTabsSource = """
    tell application "Safari"
        set output to ""
        repeat with w in windows
            repeat with t in tabs of w
                try
                    set u to URL of t
                    if u is not missing value then
                        set output to output & u & linefeed
                    end if
                end try
            end repeat
        end repeat
        return output
    end tell
    """

    public init(
        daemonClient: DaemonClient,
        onIntercept: @escaping (RuleTarget, BlockStatus, String?) -> Void
    ) {
        self.daemonClient = daemonClient
        self.onIntercept = onIntercept
        self.listTabsScript = NSAppleScript(source: Self.listTabsSource)
        _ = self.listTabsScript?.compileAndReturnError(nil)
    }

    public func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollSafari()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func isSafariRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.Safari" && !$0.isTerminated
        }
    }

    private var hasWatchedWebsites: Bool {
        let config = daemonClient.state.config
        if config.limits.contains(where: { $0.isEnabled && $0.target.kind == .website }) {
            return true
        }
        return config.schedules.contains { schedule in
            schedule.isEnabled && schedule.targets.contains(where: { $0.kind == .website })
        }
    }

    private func pollSafari() {
        guard hasWatchedWebsites else { return }
        guard isSafariRunning() else { return }
        guard let script = listTabsScript else { return }

        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if let err = errorInfo {
            let errNum = err[NSAppleScript.errorNumber] as? Int ?? 0
            if errNum == -1743, !automationPermissionDenied {
                automationPermissionDenied = true
            }
            return
        }
        if automationPermissionDenied {
            automationPermissionDenied = false
        }

        guard let raw = result.stringValue, !raw.isEmpty else { return }
        let urls = raw.split(separator: "\n").map(String.init)
        let now = Date()

        var domainsToRedirect = Set<String>()
        var firstIntercept: (RuleTarget, BlockStatus, String)?

        for urlString in urls {
            guard let url = URL(string: urlString), let host = url.host else { continue }
            let normalizedHost = RuleTarget.normalizeDomain(host)
            guard let matchedTarget = matchWatchedWebsite(normalizedHost: normalizedHost) else { continue }

            let status = daemonClient.blockStatus(for: matchedTarget, at: now)
            switch status {
            case .allowed, .activeSession:
                continue
            case .blockedBySchedule, .dailyLimitReached, .requiresPause:
                domainsToRedirect.insert(matchedTarget.identifier)
                if firstIntercept == nil {
                    firstIntercept = (matchedTarget, status, urlString)
                }
            }
        }

        if !domainsToRedirect.isEmpty {
            redirectTabs(matchingDomains: domainsToRedirect)
        }

        if let (target, status, originalURL) = firstIntercept {
            let last = lastPromptedAt[target.identifier] ?? .distantPast
            if now.timeIntervalSince(last) >= 3.0 {
                lastPromptedAt[target.identifier] = now
                onIntercept(target, status, originalURL)
            }
        }
    }

    private func matchWatchedWebsite(normalizedHost: String) -> RuleTarget? {
        let config = daemonClient.state.config
        for rule in config.limits where rule.isEnabled && rule.target.kind == .website {
            if Self.domainMatches(host: normalizedHost, ruleDomain: rule.target.identifier) {
                return rule.target
            }
        }
        for schedule in config.schedules where schedule.isEnabled {
            for target in schedule.targets where target.kind == .website {
                if Self.domainMatches(host: normalizedHost, ruleDomain: target.identifier) {
                    return target
                }
            }
        }
        return nil
    }

    private static func domainMatches(host: String, ruleDomain: String) -> Bool {
        let h = RuleTarget.normalizeDomain(host)
        let r = RuleTarget.normalizeDomain(ruleDomain)
        return h == r || h.hasSuffix("." + r)
    }

    private static let blockedPageDataURL = "data:text/html;charset=utf-8,%3C!doctype%20html%3E%3Chtml%3E%3Chead%3E%3Cmeta%20charset%3D%22utf-8%22%3E%3Ctitle%3EStarPause%3C%2Ftitle%3E%3Cstyle%3Ehtml%2Cbody%7Bmargin%3A0%3Bheight%3A100%25%3Bbackground%3A%230B0D14%3Bcolor%3A%238E92A4%3Bfont-family%3A-apple-system%2Csans-serif%3Bdisplay%3Aflex%3Balign-items%3Acenter%3Bjustify-content%3Acenter%3B%7D%3C%2Fstyle%3E%3C%2Fhead%3E%3Cbody%3E%3Cdiv%3EStarPause%20%E2%80%94%20Page%20Blocked%3C%2Fdiv%3E%3C%2Fbody%3E%3C%2Fhtml%3E"

    private func redirectTabs(matchingDomains domains: Set<String>) {
        guard isSafariRunning() else { return }
        let escapedList = domains
            .sorted()
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"" }
            .joined(separator: ", ")

        let source = """
        set blockedList to {\(escapedList)}
        tell application "Safari"
            repeat with w in windows
                repeat with t in tabs of w
                    try
                        set u to URL of t
                        if u is not missing value then
                            repeat with d in blockedList
                                if u contains d then
                                    set URL of t to "\(Self.blockedPageDataURL)"
                                    exit repeat
                                end if
                            end repeat
                        end if
                    end try
                end repeat
            end repeat
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&err)
    }

    public func closeBlockedTabs(forDomain domain: String) {
        guard isSafariRunning() else { return }
        let cleanDomain = RuleTarget.normalizeDomain(domain).replacingOccurrences(of: "\"", with: "")
        let source = """
        tell application "Safari"
            repeat with w in windows
                try
                    set tabCount to count of tabs of w
                    repeat with i from tabCount to 1 by -1
                        try
                            set t to tab i of w
                            set u to URL of t
                            if u is not missing value then
                                if (u contains "\(cleanDomain)") or (u starts with "data:text/html;charset=utf-8," and u contains "StarPause") then
                                    close t
                                end if
                            end if
                        end try
                    end repeat
                end try
            end repeat
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&err)
    }

    public func openURLInSafari(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        if let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: config)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}
