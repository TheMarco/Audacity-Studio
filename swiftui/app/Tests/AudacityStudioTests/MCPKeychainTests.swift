import XCTest
@testable import AudacityStudio

final class MCPKeychainTests: XCTestCase {
    func testProviderExpirationBounds() {
        XCTAssertNil(MCPOAuthEngine.expirationMilliseconds(nil))
        XCTAssertNil(MCPOAuthEngine.expirationMilliseconds(NSNull()))
        XCTAssertEqual(MCPOAuthEngine.expirationMilliseconds(3600, now: 23), 3_600_023)
        XCTAssertEqual(MCPOAuthEngine.expirationMilliseconds("60", now: 23), 60_023)
        XCTAssertEqual(MCPOAuthEngine.expirationMilliseconds(3599.5, now: 23), 3_599_023)
        XCTAssertEqual(MCPOAuthEngine.expirationMilliseconds("60.9", now: 23), 60_023)
        XCTAssertEqual(MCPOAuthEngine.expirationMilliseconds(0.5, now: 23), 23)
        let invalid: [Any] = [Int64.max, UInt64.max, -1, -0.1, true, "never", Double.infinity, Double.nan]
        for value in invalid {
            XCTAssertNil(MCPOAuthEngine.expirationMilliseconds(value))
        }
        XCTAssertNil(MCPOAuthEngine.expirationMilliseconds(1, now: Int64.max - 999))
    }

    func testTokenRotationWithMissingOrUnusableLifetime() throws {
        let initial = try XCTUnwrap(MCPOAuthEngine.tokenState(
            ["access_token": "first", "refresh_token": "original", "expires_in": 3599.5],
            updating: MCPOAuthState(), now: 10))
        XCTAssertEqual(initial.expiresAtMs, 3_599_010)
        let saved = try JSONDecoder().decode(MCPOAuthState.self, from: JSONEncoder().encode(initial))
        let rotated = try XCTUnwrap(MCPOAuthEngine.tokenState(
            ["access_token": "second", "refresh_token": "rotated"], updating: saved, now: 4_000_000))
        XCTAssertEqual(rotated.expiresAtMs, 7_599_000)
        XCTAssertEqual(rotated.refreshToken, "rotated")
        let next = try XCTUnwrap(MCPOAuthEngine.tokenState(
            ["access_token": "third"], updating: rotated, now: 8_000_000))
        XCTAssertEqual(next.expiresAtMs, 11_599_000)
        XCTAssertEqual(next.refreshToken, "rotated")
        let unknown = try XCTUnwrap(MCPOAuthEngine.tokenState(
            ["access_token": "fourth", "refresh_token": "replacement", "expires_in": UInt64.max],
            updating: next))
        XCTAssertEqual(unknown.accessToken, "fourth")
        XCTAssertEqual(unknown.refreshToken, "replacement")
        XCTAssertNil(unknown.expiresAtMs)
        XCTAssertNil(MCPOAuthEngine.tokenState(["refresh_token": "only"], updating: unknown))
    }

    @MainActor
    func testUnknownLifetimeRefreshesOnceOnRejection() async throws {
        var saved: String?
        let vault = MCPServerVault(
            read: { _ in saved.map(MCPKeychainVault.ReadResult.found) ?? .notFound },
            write: { _, data in saved = data; return true },
            delete: { _ in saved = nil; return true })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var refreshes = 0
        let client = MCPClientManager(vault: vault, file: file) { oauth in
            refreshes += 1
            await Task.yield()
            return try XCTUnwrap(MCPOAuthEngine.tokenState(
                ["access_token": "new-\(refreshes)", "refresh_token": "rotated-\(refreshes)"], updating: oauth))
        }
        let old = MCPOAuthState(accessToken: "old", refreshToken: "original", expiresAtMs: 0)
        let legacy = try XCTUnwrap(MCPOAuthEngine.tokenState(["access_token": "first"], updating: old))
        let config = MCPServerConfig(id: "suno", name: "Suno", url: "https://api.suno.com/mcp", oauth: legacy)
        let raw = try XCTUnwrap(client.upsertServer(config))
        let preview = file.appendingPathExtension("preview")
        defer { try? FileManager.default.removeItem(at: preview) }
        var authorizations: [String] = []
        func response(_ request: URLRequest, _ status: Int) throws -> (URL, URLResponse) {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://api.suno.com/v0/audio/clip/stream")
            XCTAssertEqual(request.httpMethod, "GET")
            authorizations.append(try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization")))
            try Data().write(to: preview)
            return (preview, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                                          httpVersion: nil, headerFields: nil)))
        }
        let (_, result) = try await client.previewStream("clip", server: raw) { request in
            try response(request, authorizations.isEmpty ? 401 : 200)
        }
        XCTAssertEqual((result as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(authorizations, ["Bearer first", "Bearer new-1"])
        XCTAssertEqual(refreshes, 1)
        client.loadServers()
        let stored = try await client.authorizedServer(raw)
        XCTAssertEqual(stored.oauth?.refreshToken, "rotated-1")
        XCTAssertEqual(refreshes, 1)

        authorizations = []
        _ = try await client.previewStream("clip", server: raw) { try response($0, 403) }
        XCTAssertEqual(authorizations, ["Bearer new-1"])
        XCTAssertEqual(refreshes, 1)
        authorizations = []
        do {
            _ = try await client.previewStream("clip", server: raw) { try response($0, 401) }
            XCTFail("Repeated rejection must propagate")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Sign in"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertEqual(authorizations, ["Bearer new-1", "Bearer new-2"])
        XCTAssertEqual(refreshes, 2)
    }

    @MainActor
    func testLocalCommandChangesClearSavedKeys() async throws {
        var saved: String?
        let vault = MCPServerVault(
            read: { _ in saved.map(MCPKeychainVault.ReadResult.found) ?? .notFound },
            write: { _, data in saved = data; return true },
            delete: { _ in saved = nil; return true })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = MCPClientManager(vault: vault, file: file)
        let original = MCPServerConfig(id: "studio", name: "Studio", transport: .stdio, command: "launcher",
                                       args: ["audio"], env: ["API_KEY": "sample"], lastConnectedMs: 1)
        var edit = try XCTUnwrap(client.upsertServer(original))
        edit.name = "Renamed"
        let same = try XCTUnwrap(client.upsertServer(edit))
        XCTAssertEqual(try vault.hydrated(same).env["API_KEY"], "sample")
        edit.command = "different-launcher"
        let changed = try XCTUnwrap(client.upsertServer(edit))
        XCTAssertNil(saved)
        XCTAssertNil(changed.lastConnectedMs)
        XCTAssertTrue(try vault.hydrated(changed).env.isEmpty)
        do {
            _ = try await client.authorizedServer(same)
            XCTFail("The old request must not follow the changed command")
        } catch is CancellationError {}
        edit = try XCTUnwrap(client.upsertServer(original))
        edit.args = ["different-program"]
        XCTAssertTrue(try XCTUnwrap(client.upsertServer(edit)).env.isEmpty)
        XCTAssertNil(saved)
    }

    @MainActor
    func testEndpointChangesAndConcurrentRefresh() async throws {
        var saved: String?
        let vault = MCPServerVault(
            read: { _ in saved.map(MCPKeychainVault.ReadResult.found) ?? .notFound },
            write: { _, data in saved = data; return true },
            delete: { _ in saved = nil; return true })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var calls = 0
        let client = MCPClientManager(vault: vault, file: file) { _ in
            calls += 1
            await Task.yield()
            return MCPOAuthState(accessToken: "new", refreshToken: "rotated")
        }
        let expired = MCPOAuthState(accessToken: "old", refreshToken: "original", expiresAtMs: 0)
        let config = MCPServerConfig(id: "local", name: "Audio", url: "https://tools.example/mcp",
                                     headers: ["Authorization": "example"], oauth: expired, lastConnectedMs: 1)
        let raw = try XCTUnwrap(client.upsertServer(config))
        async let a = client.authorizedServer(raw)
        async let b = client.authorizedServer(raw)
        let (first, second) = try await (a, b)
        XCTAssertEqual(first.oauth?.accessToken, "new")
        XCTAssertEqual(first.oauth, second.oauth)
        XCTAssertEqual(calls, 1)
        vault.clear()
        var edit = try XCTUnwrap(client.servers.first)
        XCTAssertEqual(try vault.hydrated(edit).oauth?.refreshToken, "rotated")
        edit.url = "https://TOOLS.example:443/new-path"
        XCTAssertTrue(try XCTUnwrap(client.upsertServer(edit)).oauth?.isSignedIn == true)
        for url in ["http://tools.example/mcp", "https://tools.example:9000/mcp", "https://other.example/mcp"] {
            var other = edit
            other.url = url
            XCTAssertFalse(other.sharesOrigin(with: edit))
        }
        edit.url = "https://other.example/mcp"
        let changed = try XCTUnwrap(client.upsertServer(edit))
        XCTAssertTrue(changed.headers.isEmpty)
        XCTAssertNil(changed.oauth)
        XCTAssertNil(changed.lastConnectedMs)
        XCTAssertNil(saved)
    }

    @MainActor
    func testLocalProviderClosesInputDuringHandshake() async {
        let command = #"read line; exec 0<&-; echo '{"id":1,"result":{"capabilities":{"tools":{}}}}'"#
        let server = MCPServerConfig(id: "test", name: "Early exit", transport: .stdio,
                                     command: "/bin/sh", args: ["-c", command])
        do {
            _ = try await MCPClientManager.performConnectAndList(server: server)
            XCTFail("The server exited before returning its tools")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("prepare the local provider"))
        }
    }

    @MainActor
    func testLocalRequestHandling() async {
        let client = LocalMCPServerManager()
        client.requireBearerAuth = false
        let reply = await client.handleHTTPRequest(method: "POST", path: "/mcp",
                                                   headers: ["origin": "https://example.org"], body: Data())
        XCTAssertEqual(reply.0, "403 Forbidden")
        let body = LocalMCPServerManager.decodeChunkedBody(Data("3\r\nabc\r\n0\r\n\r\n".utf8))
        XCTAssertTrue(body.complete)
        XCTAssertEqual(body.decoded, Data("abc".utf8))
        XCTAssertTrue(LocalMCPServerManager.decodeChunkedBody(Data("4000001\r\n".utf8)).malformed)
    }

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
