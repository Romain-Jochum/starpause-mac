import Foundation
import Darwin

public enum HostsManagerError: Error, LocalizedError {
    case writeFailed(String)
    case chmodFailed(Int32)
    case renameFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let msg): return "Failed to write temp hosts file: \(msg)"
        case .chmodFailed(let err): return "chmod failed with errno \(err)"
        case .renameFailed(let err): return "rename failed with errno \(err)"
        }
    }
}

public struct HostsManager: Sendable {
    public static let beginMarker = "# BEGIN STARPAUSE"
    public static let endMarker = "# END STARPAUSE"

    public let hostsPath: String
    public let tempPath: String

    public init(hostsPath: String = "/etc/hosts", tempPath: String = "/etc/.hosts.starpause.tmp") {
        self.hostsPath = hostsPath
        self.tempPath = tempPath
    }

    public static func expandDomains(_ domains: Set<String>) -> [String] {
        var expanded = Set<String>()
        for raw in domains {
            let domain = RuleTarget.normalizeDomain(raw)
            guard !domain.isEmpty, domain.contains(".") else { continue }
            expanded.insert(domain)
            expanded.insert("www.\(domain)")
        }
        return expanded.sorted()
    }

    public static func renderBlock(for domains: Set<String>) -> String {
        let expanded = expandDomains(domains)
        guard !expanded.isEmpty else { return "" }

        var lines: [String] = [beginMarker]
        for domain in expanded {
            lines.append("0.0.0.0 \(domain)")
            lines.append(":: \(domain)")
        }
        lines.append(endMarker)
        return lines.joined(separator: "\n")
    }

    public static func updateHostsContent(_ existing: String, blockedDomains: Set<String>) -> String {
        let rawLines = existing.components(separatedBy: "\n")
        var preserved: [String] = []
        var insideFence = false

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker {
                insideFence = true
                continue
            }
            if trimmed == endMarker {
                insideFence = false
                continue
            }
            if !insideFence {
                preserved.append(line)
            }
        }

        // Trim trailing empty lines from preserved content
        while let last = preserved.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            preserved.removeLast()
        }

        let block = renderBlock(for: blockedDomains)
        if block.isEmpty {
            return preserved.isEmpty ? "" : preserved.joined(separator: "\n") + "\n"
        }

        if preserved.isEmpty {
            return block + "\n"
        }
        return preserved.joined(separator: "\n") + "\n\n" + block + "\n"
    }

    /// Atomically updates the hosts file if the rendered content changed.
    /// Returns `true` if the file was modified, `false` if already up to date.
    @discardableResult
    public func apply(blockedDomains: Set<String>) throws -> Bool {
        let existing = (try? String(contentsOfFile: hostsPath, encoding: .utf8)) ?? ""
        let updated = Self.updateHostsContent(existing, blockedDomains: blockedDomains)
        if updated == existing {
            return false
        }

        do {
            try updated.write(toFile: tempPath, atomically: false, encoding: .utf8)
        } catch {
            throw HostsManagerError.writeFailed(error.localizedDescription)
        }

        if Darwin.chmod(tempPath, 0o644) != 0 {
            let err = errno
            Darwin.unlink(tempPath)
            throw HostsManagerError.chmodFailed(err)
        }

        if Darwin.rename(tempPath, hostsPath) != 0 {
            let err = errno
            Darwin.unlink(tempPath)
            throw HostsManagerError.renameFailed(err)
        }

        return true
    }
}
