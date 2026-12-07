import Darwin
import Foundation
import StarPauseCore

struct DaemonOptions {
    var dataDir: String = "/Library/Application Support/StarPause"
    var socketPath: String = "/var/run/starpause.sock"
    var hostsPath: String = "/etc/hosts"
    var hostsTempPath: String? = nil
    var dnsFlushEnabled: Bool = true

    var resolvedHostsTempPath: String {
        if let custom = hostsTempPath {
            return custom
        }
        if hostsPath == "/etc/hosts" {
            return "/etc/.hosts.starpause.tmp"
        }
        let url = URL(fileURLWithPath: hostsPath)
        return url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).starpause.tmp")
            .path
    }

    static func parse(arguments: [String]) -> DaemonOptions {
        var options = DaemonOptions()
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--data-dir":
                if index + 1 < arguments.count {
                    options.dataDir = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--socket-path":
                if index + 1 < arguments.count {
                    options.socketPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--hosts-path":
                if index + 1 < arguments.count {
                    options.hostsPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--hosts-temp-path":
                if index + 1 < arguments.count {
                    options.hostsTempPath = arguments[index + 1]
                    index += 2
                    continue
                }
            case "--no-dns-flush":
                options.dnsFlushEnabled = false
            default:
                break
            }
            index += 1
        }
        return options
    }
}

final class StarPauseDaemonController {
    private let stateQueue = DispatchQueue(label: "com.starpause.daemon.state")
    private let store: StateStore
    private let engine: RuleEngine
    private let hostsManager: HostsManager
    private let dnsFlusher: DNSFlusher
    private var state: DaemonState
    private var lastAppliedDomains: Set<String>?
    private var timer: DispatchSourceTimer?

    init(options: DaemonOptions) {
        self.store = StateStore(dataDir: options.dataDir)
        self.engine = RuleEngine()
        self.hostsManager = HostsManager(
            hostsPath: options.hostsPath,
            tempPath: options.resolvedHostsTempPath
        )
        self.dnsFlusher = DNSFlusher(enabled: options.dnsFlushEnabled)
        self.state = store.loadState(now: Date())
    }

    func startReconciliationLoop() {
        stateQueue.sync {
            reconcileAndApplyLocked(now: Date(), forceSave: true)
        }

        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.reconcileAndApplyLocked(now: Date(), forceSave: false)
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func handleRequest(_ request: IPCRequest) -> IPCResponse {
        stateQueue.sync {
            let now = Date()
            switch request {
            case .status:
                reconcileAndApplyLocked(now: now, forceSave: false)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                return IPCResponse(ok: true, state: state, blockedDomains: blocked)

            case .heartbeat:
                state.lastHeartbeatAt = now
                reconcileAndApplyLocked(now: now, forceSave: true)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                return IPCResponse(ok: true, state: state, blockedDomains: blocked)

            case .requestSession(let target, let durationMinutes):
                engine.reconcile(state: &state, at: now)
                let result = engine.requestSession(
                    state: &state,
                    target: target,
                    durationMinutes: durationMinutes,
                    at: now
                )
                applyHostsIfNeededLocked(now: now)
                persistLocked(saveConfig: false)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                switch result {
                case .granted(let session):
                    return IPCResponse(
                        ok: true,
                        message: "Session granted",
                        state: state,
                        session: session,
                        blockedDomains: blocked
                    )
                case .deniedBySchedule(let schedule):
                    return IPCResponse(
                        ok: false,
                        message: "Blocked by schedule: \(schedule.name)",
                        state: state,
                        blockedDomains: blocked
                    )
                case .deniedDailyLimitReached:
                    return IPCResponse(
                        ok: false,
                        message: "Daily limit reached",
                        state: state,
                        blockedDomains: blocked
                    )
                case .deniedInvalidDuration:
                    return IPCResponse(
                        ok: false,
                        message: "Invalid session duration",
                        state: state,
                        blockedDomains: blocked
                    )
                }

            case .endSession(let targetIdentifier):
                let normalized = RuleTarget.normalizeDomain(targetIdentifier)
                state.activeSessions.removeAll {
                    $0.target.identifier == targetIdentifier || $0.target.identifier == normalized
                }
                reconcileAndApplyLocked(now: now, forceSave: true)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                return IPCResponse(ok: true, message: "Session ended", state: state, blockedDomains: blocked)

            case .updateConfig(let newConfig):
                engine.reconcile(state: &state, at: now)
                let changeResult = engine.applyOrQueueConfigChange(state: &state, newConfig: newConfig, at: now)
                applyHostsIfNeededLocked(now: now)
                persistLocked(saveConfig: changeResult == .appliedImmediately)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                let ok = changeResult != .rejectedDuringSchedule
                let msg: String
                switch changeResult {
                case .appliedImmediately:
                    msg = "Configuration updated"
                case .queuedWithCooldown:
                    msg = "Weakening change queued with cooldown"
                case .rejectedDuringSchedule:
                    msg = "Cannot weaken rules during an active schedule"
                }
                return IPCResponse(
                    ok: ok,
                    message: msg,
                    state: state,
                    configChangeStatus: changeResult,
                    blockedDomains: blocked
                )

            case .cancelPendingConfig:
                state.pendingConfigChange = nil
                reconcileAndApplyLocked(now: now, forceSave: true)
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                return IPCResponse(ok: true, message: "Pending config change cancelled", state: state, blockedDomains: blocked)

            case .confirmPendingConfig:
                engine.reconcile(state: &state, at: now)
                let confirmed = engine.confirmPendingConfig(state: &state, at: now)
                let fullyApplied = confirmed && state.pendingConfigChange == nil
                applyHostsIfNeededLocked(now: now)
                if confirmed {
                    persistLocked(saveConfig: fullyApplied)
                }
                let blocked = Array(engine.effectiveBlockedDomains(state: state, at: now)).sorted()
                let msg: String
                let status: ConfigChangeResult?
                if fullyApplied {
                    msg = "Pending config change confirmed"
                    status = .appliedImmediately
                } else if confirmed, let pending = state.pendingConfigChange {
                    msg = "Confirmation \(pending.confirmationsDone)/\(pending.requiredConfirmations) recorded"
                    status = .queuedWithCooldown
                } else {
                    msg = "Pending config change not ready or none pending"
                    status = nil
                }
                return IPCResponse(
                    ok: confirmed,
                    message: msg,
                    state: state,
                    configChangeStatus: status,
                    blockedDomains: blocked
                )
            }
        }
    }

    private func reconcileAndApplyLocked(now: Date, forceSave: Bool) {
        let previousState = state
        engine.reconcile(state: &state, at: now)
        applyHostsIfNeededLocked(now: now)
        let configChanged = previousState.config != state.config
        if forceSave || previousState != state {
            persistLocked(saveConfig: configChanged)
        }
    }

    private func applyHostsIfNeededLocked(now: Date) {
        let blocked = engine.effectiveBlockedDomains(state: state, at: now)
        if lastAppliedDomains == blocked {
            return
        }
        do {
            let changed = try hostsManager.apply(blockedDomains: blocked)
            lastAppliedDomains = blocked
            if changed {
                dnsFlusher.flush()
            }
        } catch {
            fputs("starpause-daemon: failed to update hosts file: \(error)\n", stderr)
        }
    }

    private func persistLocked(saveConfig: Bool) {
        do {
            if saveConfig {
                try store.saveConfig(state.config)
            }
            try store.saveState(state)
        } catch {
            fputs("starpause-daemon: failed to persist state: \(error)\n", stderr)
        }
    }
}

// MARK: - Entry Point

signal(SIGPIPE, SIG_IGN)

let options = DaemonOptions.parse(arguments: CommandLine.arguments)
let controller = StarPauseDaemonController(options: options)
let server = SocketServer(socketPath: options.socketPath) { request in
    controller.handleRequest(request)
}

do {
    try server.start()
} catch {
    fputs("starpause-daemon: failed to start socket server: \(error)\n", stderr)
    exit(1)
}

controller.startReconciliationLoop()

// Graceful shutdown on SIGINT / SIGTERM
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)

let shutdownHandler: () -> Void = {
    controller.stop()
    server.stop()
    exit(0)
}

let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler(handler: shutdownHandler)
sigintSource.resume()

let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler(handler: shutdownHandler)
sigtermSource.resume()

dispatchMain()
