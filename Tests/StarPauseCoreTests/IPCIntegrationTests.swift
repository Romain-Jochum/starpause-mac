import Darwin
import Foundation
import XCTest
@testable import StarPauseCore

final class IPCIntegrationTests: XCTestCase {
    private var tempDir: URL!
    private var socketPath: String!
    private var hostsPath: String!
    private var daemonProcess: Process?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let baseTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sp-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: baseTemp, withIntermediateDirectories: true)
        tempDir = baseTemp
        socketPath = baseTemp.appendingPathComponent("starpause.sock").path
        hostsPath = baseTemp.appendingPathComponent("hosts").path
        try "127.0.0.1 localhost\n".write(toFile: hostsPath, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        if let proc = daemonProcess, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        daemonProcess = nil
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    func testDaemonSocketRoundTrip() throws {
        let daemonURL = try locateDaemonBinary()
        let dataDir = tempDir.appendingPathComponent("data", isDirectory: true).path

        let process = Process()
        process.executableURL = daemonURL
        process.arguments = [
            "--data-dir", dataDir,
            "--socket-path", socketPath,
            "--hosts-path", hostsPath,
            "--no-dns-flush"
        ]
        try process.run()
        daemonProcess = process

        // Wait up to 3 seconds for socket file to appear
        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: socketPath) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath), "Daemon socket did not appear at \(socketPath!)")

        // Verify socket permissions are 0o666 (world read/write)
        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o666, "Socket permissions should be 0666")

        // 1. status
        let initialStatus = try sendIPC(.status)
        XCTAssertTrue(initialStatus.ok)
        XCTAssertNotNil(initialStatus.state)
        XCTAssertEqual(initialStatus.blockedDomains, [])

        // 2. heartbeat
        let hbResp = try sendIPC(.heartbeat)
        XCTAssertTrue(hbResp.ok)
        XCTAssertNotNil(hbResp.state?.lastHeartbeatAt)

        // 3. updateConfig (add youtube.com limit: 2 opens/day)
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let newConfig = RuleConfig(
            limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)],
            schedules: []
        )
        let updateResp = try sendIPC(.updateConfig(newConfig))
        XCTAssertTrue(updateResp.ok)
        XCTAssertEqual(updateResp.configChangeStatus, .appliedImmediately)
        XCTAssertEqual(updateResp.blockedDomains, ["youtube.com"])

        let hostsAfterBlock = try String(contentsOfFile: hostsPath, encoding: .utf8)
        XCTAssertTrue(hostsAfterBlock.contains("0.0.0.0 youtube.com"))
        XCTAssertTrue(hostsAfterBlock.contains(":: www.youtube.com"))

        // 4. requestSession (unlock for 5 minutes)
        let sessionResp = try sendIPC(.requestSession(target: yt, durationMinutes: 5))
        XCTAssertTrue(sessionResp.ok)
        XCTAssertNotNil(sessionResp.session)
        XCTAssertEqual(sessionResp.blockedDomains, [])

        let hostsAfterUnlock = try String(contentsOfFile: hostsPath, encoding: .utf8)
        XCTAssertFalse(hostsAfterUnlock.contains("0.0.0.0 youtube.com"))

        // 5. endSession (re-block immediately)
        let endResp = try sendIPC(.endSession(targetIdentifier: "youtube.com"))
        XCTAssertTrue(endResp.ok)
        XCTAssertEqual(endResp.blockedDomains, ["youtube.com"])

        let hostsAfterEnd = try String(contentsOfFile: hostsPath, encoding: .utf8)
        XCTAssertTrue(hostsAfterEnd.contains("0.0.0.0 youtube.com"))
    }

    // MARK: - Helpers

    private func locateDaemonBinary() throws -> URL {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("starpause-daemon")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debugCandidate = repoRoot.appendingPathComponent(".build/debug/starpause-daemon")
        if FileManager.default.isExecutableFile(atPath: debugCandidate.path) {
            return debugCandidate
        }
        throw XCTSkip("starpause-daemon binary not found in build products")
    }

    private func sendIPC(_ request: IPCRequest) throws -> IPCResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "socket() failed")
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        XCTAssertEqual(connectResult, 0, "connect() failed with errno \(errno)")

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            _ = Darwin.write(fd, base, payload.count)
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                responseData.append(contentsOf: chunk[0..<n])
                if let nl = responseData.firstIndex(of: 0x0A) {
                    responseData = responseData.subdata(in: responseData.startIndex..<nl)
                    break
                }
            } else {
                break
            }
        }

        return try JSONDecoder().decode(IPCResponse.self, from: responseData)
    }
}
