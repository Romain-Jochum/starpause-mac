import AppKit
import Combine
import StarPauseCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var mainWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    private let daemonClient: DaemonClient
    private let openWindowOnLaunch: Bool
    private let notchController = NotchCountdownController()
    private var safariMonitor: SafariMonitor!
    private var appMonitor: AppMonitor!
    private var overlayController: PauseOverlayController!

    init(socketPath: String, openWindowOnLaunch: Bool) {
        self.daemonClient = DaemonClient(socketPath: socketPath)
        self.openWindowOnLaunch = openWindowOnLaunch
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        overlayController = PauseOverlayController(
            daemonClient: daemonClient,
            onUnlock: { [weak self] target, originalURL in
                guard let self else { return }
                switch target.kind {
                case .website:
                    if let url = originalURL {
                        self.safariMonitor.openURLInSafari(url)
                    }
                case .app:
                    self.appMonitor.activateApp(bundleIdentifier: target.identifier)
                }
            },
            onCloseTarget: { [weak self] target in
                guard let self else { return }
                switch target.kind {
                case .website:
                    self.safariMonitor.closeBlockedTabs(forDomain: target.identifier)
                case .app:
                    self.appMonitor.hideApp(bundleIdentifier: target.identifier)
                }
            }
        )

        let handleIntercept: (RuleTarget, BlockStatus, String?) -> Void = { [weak self] target, status, url in
            self?.overlayController.show(target: target, status: status, originalURL: url)
        }

        safariMonitor = SafariMonitor(daemonClient: daemonClient, onIntercept: handleIntercept)
        appMonitor = AppMonitor(daemonClient: daemonClient, onIntercept: handleIntercept)

        setupStatusItem()
        bindMenuBarCountdown()

        daemonClient.start()
        safariMonitor.start()
        appMonitor.start()

        if openWindowOnLaunch {
            openMainWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        notchController.hide()
        safariMonitor.stop()
        appMonitor.stop()
        daemonClient.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return true
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "StarPause")
            button.imagePosition = .imageLeading
            button.title = ""
            button.target = self
            button.action = #selector(openMainWindow)
        }
        self.statusItem = item
    }

    private func bindMenuBarCountdown() {
        daemonClient.nowSubject
            .combineLatest(daemonClient.$state)
            .sink { [weak self] now, _ in
                guard let self, let button = self.statusItem?.button else { return }
                let session = self.daemonClient.soonestActiveSession(at: now)
                self.notchController.update(session: session, now: now)
                let newTitle: String
                if let session {
                    let secs = session.remainingSeconds(at: now)
                    let m = secs / 60
                    let s = secs % 60
                    newTitle = String(format: " %d:%02d", m, s)
                } else {
                    newTitle = ""
                }
                if button.title != newTitle {
                    button.title = newTitle
                }
            }
            .store(in: &cancellables)
    }

    @objc private func openMainWindow() {
        appMonitor.refreshAccessibilityPermission()
        if mainWindow == nil {
            let contentView = MainWindowView(
                daemonClient: daemonClient,
                safariMonitor: safariMonitor,
                appMonitor: appMonitor
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "StarPause"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.minSize = NSSize(width: 500, height: 540)
            window.contentView = NSHostingView(rootView: contentView)
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow {
            mainWindow?.delegate = nil
            mainWindow?.contentView = nil
            mainWindow = nil
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    var socketPath = ProcessInfo.processInfo.environment["STARPAUSE_SOCKET_PATH"] ?? DaemonClient.defaultSocketPath
    var openWindowOnLaunch = false
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        if args[i] == "--socket-path", i + 1 < args.count {
            socketPath = args[i + 1]
            i += 2
        } else if args[i] == "--open-window" {
            openWindowOnLaunch = true
            i += 1
        } else {
            i += 1
        }
    }

    let app = NSApplication.shared
    let delegate = AppDelegate(socketPath: socketPath, openWindowOnLaunch: openWindowOnLaunch)
    app.delegate = delegate
    app.run()
}
