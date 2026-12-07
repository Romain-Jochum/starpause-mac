import Foundation

final class DNSFlusher {
    let enabled: Bool

    init(enabled: Bool = true) {
        self.enabled = enabled
    }

    func flush() {
        guard enabled else { return }
        runCommand("/usr/bin/dscacheutil", arguments: ["-flushcache"])
        runCommand("/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"])
    }

    private func runCommand(_ launchPath: String, arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Non-fatal: e.g. when running unprivileged in local dev
        }
    }
}
