import XCTest
@testable import StarPauseCore

final class HostsManagerTests: XCTestCase {
    func testExpandDomainsAddsWwwAndNormalizes() {
        let expanded = HostsManager.expandDomains(["https://YouTube.com/watch", "www.reddit.com", "x.com"])
        XCTAssertEqual(expanded, [
            "reddit.com",
            "www.reddit.com",
            "www.x.com",
            "www.youtube.com",
            "x.com",
            "youtube.com"
        ])
    }

    func testRenderBlockIncludesIPv4AndIPv6AndFences() {
        let block = HostsManager.renderBlock(for: ["youtube.com"])
        let expected = """
        # BEGIN STARPAUSE
        0.0.0.0 www.youtube.com
        :: www.youtube.com
        0.0.0.0 youtube.com
        :: youtube.com
        # END STARPAUSE
        """
        XCTAssertEqual(block, expected)
    }

    func testUpdateHostsContentPreservesExistingAndReplacesFence() {
        let existing = """
        127.0.0.1 localhost
        ::1 localhost

        # BEGIN STARPAUSE
        0.0.0.0 old.com
        :: old.com
        # END STARPAUSE
        10.0.0.1 myserver.local
        """

        let updated = HostsManager.updateHostsContent(existing, blockedDomains: ["x.com"])
        XCTAssertTrue(updated.contains("127.0.0.1 localhost"))
        XCTAssertTrue(updated.contains("10.0.0.1 myserver.local"))
        XCTAssertFalse(updated.contains("old.com"))
        XCTAssertTrue(updated.contains("0.0.0.0 x.com"))
        XCTAssertTrue(updated.contains(":: x.com"))
        XCTAssertTrue(updated.contains("0.0.0.0 www.x.com"))
        XCTAssertTrue(updated.contains(":: www.x.com"))
    }

    func testUpdateHostsContentRemovesFenceWhenEmpty() {
        let existing = """
        127.0.0.1 localhost
        # BEGIN STARPAUSE
        0.0.0.0 x.com
        :: x.com
        # END STARPAUSE
        """

        let updated = HostsManager.updateHostsContent(existing, blockedDomains: [])
        XCTAssertEqual(updated, "127.0.0.1 localhost\n")
    }

    func testAtomicApplyWritesAndSkipsUnchanged() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("starpause-hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostsFile = tempDir.appendingPathComponent("hosts").path
        let tmpFile = tempDir.appendingPathComponent(".hosts.starpause.tmp").path
        try "127.0.0.1 localhost\n".write(toFile: hostsFile, atomically: true, encoding: .utf8)

        let manager = HostsManager(hostsPath: hostsFile, tempPath: tmpFile)
        let changed1 = try manager.apply(blockedDomains: ["youtube.com"])
        XCTAssertTrue(changed1)

        // Second call with same domains -> no change
        let changed2 = try manager.apply(blockedDomains: ["youtube.com"])
        XCTAssertFalse(changed2)

        let content = try String(contentsOfFile: hostsFile, encoding: .utf8)
        XCTAssertTrue(content.contains("127.0.0.1 localhost"))
        XCTAssertTrue(content.contains("0.0.0.0 youtube.com"))
        XCTAssertTrue(content.contains(":: youtube.com"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpFile))
    }
}
