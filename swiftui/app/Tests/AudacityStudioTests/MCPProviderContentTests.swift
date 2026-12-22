import XCTest
@testable import AudacityStudio

final class MCPProviderContentTests: XCTestCase {
    @MainActor
    func testElevenLabsAliasesYieldOneFilePerDistinctTake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = MCPServerConfig(id: "creative", name: "ElevenLabs", url: "https://api.elevenlabs.io/v1/mcp")
        func block(_ byte: UInt8, _ name: String) -> [String: String] {
            ["type": "audio", "title": name, "mimeType": "audio/wav",
             "data": Data(repeating: byte, count: 256).base64EncodedString()]
        }
        let result = ["content": [block(1, "Take A"), block(1, "Copy"), block(1, "Preview"), block(2, "Take B")]]
        let takes = await MCPClientManager.extractAudioAssets(from: result, server: server, cacheDirectory: dir)
        XCTAssertEqual(takes.map(\.label), ["Take A", "Take B"])
        XCTAssertEqual(takes.map(\.index), [0, 1])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
        let other = MCPServerConfig(id: "audio", name: "Stems", url: "https://example.org")
        let stems = await MCPClientManager.extractAudioAssets(from: result, server: other, cacheDirectory: dir)
        XCTAssertEqual(stems.count, 4)
    }

    func testEachAdvertisedCatalogHasItsOwnCursors() throws {
        var pages = MCPToolPages()
        let first = try pages.begin(["result": ["capabilities": ["tools": [:], "prompts": [:], "resources": [:]]]])
        XCTAssertEqual(first["method"] as? String, "tools/list")
        let tools = try pages.consume(["result": ["tools": [["name": "mix"]], "nextCursor": "two"]])
        XCTAssertEqual(tools?["method"] as? String, "tools/list")
        let prompts = try pages.consume(["result": ["tools": [["name": "mix"]]]])
        XCTAssertEqual(prompts?["method"] as? String, "prompts/list")
        _ = try pages.consume(["result": ["prompts": [["name": "mix"]], "nextCursor": "two"]])
        let resources = try pages.consume(["result": ["prompts": [["name": "second"]]]])
        XCTAssertEqual(resources?["method"] as? String, "resources/list")
        let templates = try pages.consume(["result": ["resources": [["name": "Mix", "uri": "studio://track"]]]])
        XCTAssertEqual(templates?["method"] as? String, "resources/templates/list")
        XCTAssertNil(try pages.consume(["error": ["code": -32601]]))
        let content = MCPToolSpec.providerContent(try XCTUnwrap(pages.combined["result"] as? [String: Any]))
        XCTAssertEqual(content.map(\.name), ["mix", "second", "studio://track"])
        XCTAssertNotEqual(content[0].id, MCPToolSpec(name: "mix").id)
        XCTAssertEqual(pages.items.count, 1)
    }

    @MainActor
    func testProviderWithPromptsAndResourcesButNoTools() async throws {
        let fixture = #"""
        import json,sys
        for line in sys.stdin:
            msg = json.loads(line)
            if 'id' not in msg: continue
            method = msg['method']
            p = msg.get('params', {})
            if method == 'initialize':
                result = {'capabilities': {'prompts':{}, 'resources':{}}, 'protocolVersion':'2025-03-26'}
            elif method == 'prompts/list':
                result = {'prompts':[{'name':'write_intro','arguments':[{'name':'audio','required':True}]}]}
            elif method == 'resources/list':
                result = {'resources':[{'name':'Notes','uri':'session://notes'}]}
            elif method == 'resources/templates/list':
                result = {'resourceTemplates':[{'name':'Track','uriTemplate':'session://tracks/{track}{?lang}'}]}
            elif method == 'prompts/get':
                result = {'messages':[{'role':'user','content':{'type':'text','text':'Intro for '+p['arguments']['audio']}}]}
            elif method == 'resources/read':
                result = {'contents':[{'uri':p['uri'],'text':'Notes from '+p['uri']}]}
            else: raise RuntimeError('unadvertised method')
            print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}),flush=True)
        """#
        let server = MCPServerConfig(id: "offline", name: "Offline", transport: .stdio,
                                     command: "/usr/bin/python3", args: ["-u", "-c", fixture], timeoutSeconds: 15)
        let discovered = try await MCPClientManager.performConnectAndList(server: server)
        XCTAssertEqual(discovered.protocolVersion, "2025-03-26")
        XCTAssertEqual(discovered.tools.count, 0)
        XCTAssertEqual(discovered.content.count, 3)
        let prompt = try XCTUnwrap(discovered.content.first { $0.source == .prompt })
        let field = try XCTUnwrap(MCPAudioIntelligence.parseFields(for: prompt).first)
        XCTAssertTrue(field.required)
        XCTAssertEqual(field.kind, .text)
        let result = try await MCPClientManager.performToolCall(server: server, sessionId: nil, toolName: prompt.name,
                                                                arguments: ["audio": "test"], entry: prompt)
        let content = try MCPProviderOutput(result.result, directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual((content.result["content"] as? [[String: String]])?.first?["text"], "Intro for test")
        let template = try XCTUnwrap(discovered.content.first { $0.source == .template })
        let response = try await MCPClientManager.performToolCall(server: server, sessionId: nil, toolName: template.name,
                                                                   arguments: ["track": "A/B"], entry: template)
        XCTAssertEqual((response.result["contents"] as? [[String: String]])?.first?["uri"], "session://tracks/A%2FB")
    }

    func testMixedResourceResultsIncludeAudioFilesAndExplicitLinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let blob = Data([0, 1, 2]).base64EncodedString()
        let audio: [String: Any] = ["type": "resource", "resource": ["blob": blob, "mimeType": "audio/wav"]]
        let link = ["type": "resource_link", "name": "Lyrics", "uri": "song://lyrics"]
        let result = try MCPProviderOutput(["content": [audio, link, link, ["type": "image", "mimeType": "image/png", "data": blob]]],
                                           directory: directory)
        XCTAssertEqual(result.links.count, 1)
        XCTAssertEqual(try result.links.first?.request(arguments: [:])["method"] as? String, "resources/read")
        XCTAssertEqual((result.result["content"] as? [[String: String]])?.first?["type"], "audio")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.files.first?.url)), Data([0, 1, 2]))
    }

    func testUntaggedRecordingIsRecognizedByHeaderAndKeepsItsFilename() throws {
        let resource = ["uri": "studio://session/bass.wav", "blob": Data("RIFF....WAVE".utf8).base64EncodedString()]
        let output = try MCPProviderOutput(["contents": [resource]], directory: FileManager.default.temporaryDirectory)
        let block = try XCTUnwrap((output.result["content"] as? [[String: String]])?.first)
        XCTAssertEqual(block["type"], "audio")
        XCTAssertEqual(block["mimeType"], "audio/wav")
        XCTAssertEqual(block["title"], "bass.wav")
        XCTAssertTrue(output.files.isEmpty)
    }

    func testSuggestionsAreScopedToDeclaredArguments() throws {
        let spec = try XCTUnwrap(MCPToolSpec.entry(["uriTemplate": "sessions://{project}/{track}"], source: .template))
        let request = try XCTUnwrap(spec.completionRequest(field: "track", values: [
            "project": "concert", "track": "vo", "unused": "omit"
        ]))
        XCTAssertEqual(request["method"] as? String, "completion/complete")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual((params["ref"] as? [String: String])?["type"], "ref/resource")
        XCTAssertEqual((params["argument"] as? [String: String])?["value"], "vo")
        XCTAssertEqual((params["context"] as? [String: [String: String]])?["arguments"], ["project":"concert"])
        XCTAssertNil(MCPToolSpec(name: "ordinary").completionRequest(field: "track", values: [:]))
    }

    func testSearchRanksActionNamesAndMatchesProviderWithResource() throws {
        let resource = try XCTUnwrap(MCPToolSpec.entry(["uri":"studio://recordings", "name":"Acoustic sessions"], source:.resource))
        let metadata = MCPToolSpec(name:"info", description:"Read details about acoustic music.")
        let server = MCPServerConfig(id:"offline",name:"Local studio",cachedTools:[metadata],cachedContent:[resource])
        XCTAssertEqual(server.matchingActions("studio acoustic").map(\.id), [resource.id, metadata.id])
        XCTAssertEqual(server.matchingActions("acoustic sessions").map(\.id), [resource.id])
        XCTAssertTrue(server.matchingActions("chimes").isEmpty)
    }

    func testAudioHandoffUsesDeclaredMediaTypeAndEncodingBeforeTransport() throws {
        let schema = #"{"properties":{"payload":{"type":"string","contentMediaType":"audio/wav","contentEncoding":"base64"},"image":{"type":"string","contentMediaType":"image/png"},"audio_file":{"type":"string"},"audio_base64":{"type":"string"},"voice_sample":{"type":"string","description":"Supply a data URI."}}}"#
        let tool = MCPToolSpec(name: "dub", inputSchemaJson: schema)
        let server = MCPServerConfig(id: "local", name: "Local", transport: .stdio, cachedTools: [tool], lastConnectedMs: 1)
        let matches = MCPDestination.choices([server], audio: true)
        let modes = Dictionary(uniqueKeysWithValues: matches.map { ($0.field.name, $0.field.audioDelivery(for: server)) })
        XCTAssertEqual(modes, ["payload": .base64Wav, "audio_base64": .base64Wav, "audio_file": .filePath, "voice_sample": .dataUriWav])
        let file = try XCTUnwrap(matches.first { $0.field.name == "audio_file" }?.field)
        let remote = MCPServerConfig(id: "remote", name: "Remote")
        XCTAssertEqual(file.audioDelivery(for: remote, fileType: "audio/mpeg"), .dataUriMp3)
    }

    func testUseInChoosesCompatibleInputsOnly() {
        let fields = #"{"properties":{"audio_file":{"type":"string"},"prompt":{"type":"string"},"voice_id":{"type":"string"}}}"#
        let tool = MCPToolSpec(name: "compose", inputSchemaJson: fields)
        let server = MCPServerConfig(id: "connected", name: "Ready", cachedTools: [tool], lastConnectedMs: 1)
        var offline = server
        offline.id = "offline"
        offline.enabled = false
        let choices = MCPDestination.choices([server, offline], audio: true)
        XCTAssertEqual(choices.map(\.field.name), ["audio_file"])
        XCTAssertEqual(MCPDestination.choices([server, offline], audio: false).map(\.field.name), ["prompt"])
    }
}
