import Combine
import Darwin
import Foundation
import StarPauseCore

@MainActor
public final class DaemonClient: ObservableObject {
    public nonisolated static let defaultSocketPath = "/var/run/starpause.sock"

    public let socketPath: String
    private let engine = RuleEngine()
    private var heartbeatTimer: Timer?
    private var uiTickTimer: Timer?

    @Published public private(set) var state: DaemonState = .initial()
    @Published public private(set) var blockedDomains: [String] = []
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var lastError: String?
    public let nowSubject = CurrentValueSubject<Date, Never>(Date())

    public var now: Date {
        nowSubject.value
    }

    public init(socketPath: String = DaemonClient.defaultSocketPath) {
        self.socketPath = socketPath
    }

    public func start() {
        sendHeartbeat()
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendHeartbeat()
            }
        }
        syncTickTimer()
    }

    public func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        uiTickTimer?.invalidate()
        uiTickTimer = nil
    }

    private func syncTickTimer() {
        if state.activeSessions.isEmpty {
            uiTickTimer?.invalidate()
            uiTickTimer = nil
        } else if uiTickTimer == nil {
            uiTickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.nowSubject.send(Date())
                }
            }
        }
    }

    public func refreshStatus() {
        performRequest(.status)
    }

    public func sendHeartbeat() {
        performRequest(.heartbeat)
    }

    @discardableResult
    public func requestSession(target: RuleTarget, durationMinutes: Int) async -> IPCResponse? {
        await sendAsync(.requestSession(target: target, durationMinutes: durationMinutes))
    }

    @discardableResult
    public func endSession(targetIdentifier: String) async -> IPCResponse? {
        await sendAsync(.endSession(targetIdentifier: targetIdentifier))
    }

    @discardableResult
    public func updateConfig(_ config: RuleConfig) async -> IPCResponse? {
        await sendAsync(.updateConfig(config))
    }

    @discardableResult
    public func cancelPendingConfig() async -> IPCResponse? {
        await sendAsync(.cancelPendingConfig)
    }

    @discardableResult
    public func confirmPendingConfig() async -> IPCResponse? {
        await sendAsync(.confirmPendingConfig)
    }

    public func blockStatus(for target: RuleTarget, at date: Date = Date()) -> BlockStatus {
        engine.blockStatus(for: target, state: state, at: date)
    }

    public var soonestActiveSession: ActiveSession? {
        soonestActiveSession(at: nowSubject.value)
    }

    public func soonestActiveSession(at date: Date) -> ActiveSession? {
        state.activeSessions
            .filter { $0.isActive(at: date) }
            .sorted { $0.expiresAt < $1.expiresAt }
            .first
    }

    private func performRequest(_ request: IPCRequest) {
        Task { [weak self] in
            _ = await self?.sendAsync(request)
        }
    }

    private func sendAsync(_ request: IPCRequest) async -> IPCResponse? {
        let path = self.socketPath
        let result: Result<IPCResponse, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let response = try Self.sendSync(request, socketPath: path)
                return .success(response)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let response):
            if !self.isConnected {
                self.isConnected = true
            }
            let newError = response.ok ? nil : response.message
            if self.lastError != newError {
                self.lastError = newError
            }
            if let newState = response.state {
                if !newState.activeSessions.isEmpty {
                    self.nowSubject.send(Date())
                }
                if !self.state.isUIEquivalent(to: newState) {
                    self.state = newState
                }
                self.syncTickTimer()
            }
            if let domains = response.blockedDomains, self.blockedDomains != domains {
                self.blockedDomains = domains
            }
            return response
        case .failure(let error):
            if self.isConnected {
                self.isConnected = false
            }
            let newError = error.localizedDescription
            if self.lastError != newError {
                self.lastError = newError
            }
            return nil
        }
    }

    private nonisolated static func sendSync(_ request: IPCRequest, socketPath: String) throws -> IPCResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "DaemonClient", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed to create Unix socket"
            ])
        }
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = socketPath.utf8CString
        guard utf8.count <= maxLen else {
            throw NSError(domain: "DaemonClient", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Socket path too long"
            ])
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<utf8.count {
                    dst[i] = utf8[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            throw NSError(domain: "DaemonClient", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Cannot connect to starpause-daemon at \(socketPath)"
            ])
        }

        let encoder = JSONEncoder()
        var payload = try encoder.encode(request)
        payload.append(0x0A) // newline delimiter

        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < payload.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), payload.count - totalSent, 0)
                if sent <= 0 {
                    throw NSError(domain: "DaemonClient", code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "Failed to write to daemon socket"
                    ])
                }
                totalSent += sent
            }
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n > 0 {
                responseData.append(buffer, count: n)
                if let newlineIndex = responseData.firstIndex(of: 0x0A) {
                    responseData = responseData.subdata(in: 0..<newlineIndex)
                    break
                }
            } else if n == 0 {
                break
            } else {
                throw NSError(domain: "DaemonClient", code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "Failed to read from daemon socket"
                ])
            }
        }

        let decoder = JSONDecoder()
        return try decoder.decode(IPCResponse.self, from: responseData)
    }
}
