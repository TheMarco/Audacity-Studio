import XCTest
@testable import AudacityStudio

final class MCPMarketplaceTests: XCTestCase {
    func testHostedClientMatchesPublishedDocumentAndKeepsDynamicRegistration() throws {
        let client = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("oauth/client.json")
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: client)) as? [String: Any])
        XCTAssertEqual(document["client_id"] as? String, MCPOAuthEngine.clientDocument)
        XCTAssertEqual(document["redirect_uris"] as? [String], [MCPOAuthEngine.redirectURL(port: MCPOAuthEngine.clientPort)])
        XCTAssertEqual(document["token_endpoint_auth_method"] as? String, "none")
        func metadata(_ registration: String?, hosted: Bool) -> MCPOAuthEngine.AuthMetadata {
            .init(authorizationEndpoint: "https://example.org/authorize", tokenEndpoint: "https://example.org/token",
                  registrationEndpoint: registration, supportsClientMetadata: hosted, resource: nil,
                  resourceScopes: ["text_to_speech", "flows", "workspace_members_invite"], scopesSupported: [])
        }
        let provider = try XCTUnwrap(AudioMCPCatalog.providers.first { $0.id == "elevenlabs" })
        XCTAssertTrue(provider.requiresOAuth)
        let hosted = metadata(nil, hosted: true)
        XCTAssertTrue(hosted.usesHostedClient)
        XCTAssertEqual(hosted.requestedScopes(for: provider.url), ["text_to_speech", "flows"])
        XCTAssertEqual(hosted.requestedScopes(for: "https://example.org/mcp"), hosted.resourceScopes)
        XCTAssertFalse(metadata("https://example.org/register", hosted: true).usesHostedClient)
        XCTAssertFalse(metadata(nil, hosted: false).usesHostedClient)
    }

    func testSunoUsesBrowserSignInAndReusesManualSetup() throws {
        let suno = try XCTUnwrap(AudioMCPCatalog.providers.first { $0.id == "suno" })
        XCTAssertEqual(suno.category, .musicSfx)
        XCTAssertEqual(suno.transport, .http)
        XCTAssertEqual(suno.url, "https://api.suno.com/mcp")
        XCTAssertEqual(suno.setupURL, "https://suno.com/mcp")
        XCTAssertTrue(suno.requiresOAuth)

        let manual = MCPServerConfig(id: "songs", name: "My music", url: suno.url)
        let unrelated = MCPServerConfig(id: "suno", name: "Local music", transport: .stdio)
        XCTAssertTrue(suno.matches(manual))
        XCTAssertTrue(AudioMCPCatalog.requiresOAuth(manual))
        XCTAssertFalse(suno.matches(unrelated))
        XCTAssertEqual(suno.availableID(in: []), "suno")
        XCTAssertEqual(suno.availableID(in: [unrelated]), "suno-2")
        XCTAssertFalse(AudioMCPCatalog.requiresOAuth(unrelated))
        XCTAssertTrue(AudioMCPCatalog.providers.contains { $0.id == "fal" && !$0.requiresOAuth })
    }

    func testSunoOpensOnCreationInsteadOfAnAccountAction() {
        let billing = MCPToolSpec(name: "account-upgrade", description: "Get more song credits")
        let creation = MCPToolSpec(name: "audio-create", description: "Generate audio")
        var server = MCPServerConfig(id: "songs", name: "Songs", url: "https://api.suno.com/mcp",
                                     cachedTools: [billing, MCPToolSpec(name: "audio-costs"), creation])
        XCTAssertTrue(server.offersSunoCreation)
        XCTAssertEqual(server.preferredTool?.name, "audio-create")
        server.url = "https://example.org/mcp"
        XCTAssertFalse(server.offersSunoCreation)
        XCTAssertEqual(MCPAudioIntelligence.sortTools([billing, creation]).primary, [creation])
    }

    func testSunoDraftOnlySendsActiveFields() throws {
        var draft = SunoDraft(prompt: "  warm folk  ", lyrics: "First verse", style: "Acoustic", duration: 75, tempo: 115)
        let simple = try XCTUnwrap(draft.arguments(for: .song, requestID: "first"))
        XCTAssertEqual(simple["description"] as? String, "warm folk")
        XCTAssertEqual(simple["duration"] as? Int, 75)
        XCTAssertNil(simple["style"])
        XCTAssertNil(simple["lyrics"])
        XCTAssertNil(simple["tempo"])
        XCTAssertNil(simple["vocal_gender"])
        draft.customLyrics = true
        let custom = try XCTUnwrap(draft.arguments(for: .song, requestID: "second"))
        XCTAssertEqual(custom["lyrics"] as? String, "First verse")
        XCTAssertEqual(custom["style"] as? String, "Acoustic")
        XCTAssertNil(custom["description"])
        XCTAssertEqual(custom["idempotency_key"] as? String, "second")
        XCTAssertEqual(draft.arguments(for: .instrumental, requestID: "third")?["instrumental"] as? Bool, true)
        let loop = try XCTUnwrap(draft.arguments(for: .loop, requestID: "fourth"))
        XCTAssertEqual(loop["tempo"] as? Int, 115)
        XCTAssertEqual(loop["loop"] as? Bool, true)
        XCTAssertNil(loop["duration"])
        XCTAssertNil(loop["lyrics"])
        XCTAssertNil(SunoDraft(prompt: " \n").arguments(for: .song, requestID: "blank"))
        XCTAssertNil(SunoDraft(prompt: String(repeating: "x", count: 501)).arguments(for: .sound, requestID: "long"))
    }

    func testSunoProgressKeepsBothVersionsAndRequiresExplicitDownloadConsent() throws {
        let pending = SunoClip.parse(["structuredContent": ["clip_ids": ["a", "b"]]])
        let partial = SunoClip.parse(["content": [["type": "text", "text":
            #"{"clips":[{"id":"b","title":"Second","status":"streaming","song_url":"https://suno.com/song/b"}]}"#]]])
        let clips = SunoClip.merging(pending, with: partial)
        XCTAssertEqual(clips.map(\.id), ["a", "b"])
        let wait = SunoRequest.check(clips)
        XCTAssertEqual(wait.tool, "audio-wait")
        XCTAssertEqual(wait.arguments?["ids"] as? [String], ["a"])
        let song = try XCTUnwrap(clips.last)
        XCTAssertEqual(song.url?.host, "suno.com")
        XCTAssertNil(SunoRequest.download(song, confirmed: false).arguments?["confirm"])
        XCTAssertEqual(SunoRequest.download(song, confirmed: true).arguments?["confirm"] as? Bool, true)
        XCTAssertNil(SunoRequest.check([song]).arguments)
    }

    @MainActor
    func testHTTPToolDiscoveryDistinguishesErrorsFromEmptyLists() throws {
        let failure = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Tool list unavailable"}}"#
        for body in [failure, "event: message\ndata: \(failure)\n\n"] {
            XCTAssertThrowsError(try MCPClientManager.decodeHTTPResponse(data: Data(body.utf8), expectedId: 2)) {
                XCTAssertEqual($0.localizedDescription, "Tool list unavailable")
            }
        }
        let empty = #"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#
        let response = try MCPClientManager.decodeHTTPResponse(data: Data(empty.utf8), expectedId: 2)
        XCTAssertNotNil(response["result"])
    }
}
