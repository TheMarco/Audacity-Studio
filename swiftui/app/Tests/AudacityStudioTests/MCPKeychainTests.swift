import XCTest
@testable import AudacityStudio

final class MCPKeychainTests: XCTestCase {
    @MainActor
    func testOneReadPerSessionAndNoWritesOnMetadataEdits() async throws {
        var saved: [String: String] = [:]
        var reads = 0, writes = 0
        let vault = MCPServerVault(
            read: { reads += 1; return saved[$0].map(MCPKeychainVault.ReadResult.found) ?? .notFound },
            write: { writes += 1; saved[$0] = $1; return true },
            delete: { saved[$0] = nil; return true })
        var config = MCPServerConfig(id: "music", name: "Music")
        _ = try vault.redacted(config, replacing: nil)
        XCTAssertEqual(reads + writes, 0)
        config.oauth = MCPOAuthState(accessToken: "demo-token", refreshToken: "demo-refresh")
        let redacted = try vault.redacted(config, replacing: nil)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(redacted), as: UTF8.self).contains("demo-"))
        XCTAssertEqual(try vault.hydrated(redacted), config)
        XCTAssertEqual(reads, 0)
        vault.clear()
        var renamed = redacted
        renamed.name = "Music 2"
        _ = try vault.redacted(renamed, replacing: redacted)
        XCTAssertEqual(reads, 0)
        for _ in 0..<12 {
            let hydrated = try vault.hydrated(renamed)
            XCTAssertEqual(hydrated.oauth, config.oauth)
            _ = try vault.redacted(hydrated, replacing: renamed)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
        var refreshed = try vault.hydrated(renamed)
        refreshed.oauth?.accessToken = "renewed"
        let update = try vault.redacted(refreshed, replacing: renamed)
        XCTAssertEqual(try vault.hydrated(update), refreshed)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(reads, 1)
        var signedOut = update
        signedOut.oauth = nil
        _ = try vault.redacted(signedOut, replacing: update)
        XCTAssertTrue(saved.isEmpty)
        XCTAssertThrowsError(try vault.hydrated(update))
    }

    @MainActor
    func testDeniedReadAndFailedReplacementDoNotChangeSavedCredentials() async throws {
        var saved = ""
        var reads = 0, writes = 0
        let vault = MCPServerVault(
            read: { _ in reads += 1; return reads == 1 ? .error(-128) : .found(saved) },
            write: { _, value in writes += 1; if writes > 1 { return false }; saved = value; return true },
            delete: { _ in false })
        var config = MCPServerConfig(id: "test", name: "Test", headers: ["Authorization": "example"],
                                     env: ["API_KEY": "sample", "MODE": "live"])
        let redacted = try vault.redacted(config, replacing: nil)
        vault.clear()
        XCTAssertThrowsError(try vault.hydrated(redacted))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try vault.hydrated(redacted), config)
        config.headers["Authorization"] = "new"
        XCTAssertThrowsError(try vault.redacted(config, replacing: redacted))
        XCTAssertEqual(try vault.hydrated(redacted).headers["Authorization"], "example")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(writes, 2)
    }
}
