import XCTest
@testable import AudacityStudio

final class MCPModelSetupTests: XCTestCase {
    private let run = MCPToolSpec(name: "run_model", inputSchemaJson:
        #"{"properties":{"endpoint_id":{"type":"string"},"input":{"type":"object"}},"required":["endpoint_id","input"]}"#)

    func testBuiltInMacVoicesNeedsNoKeyAndRejectsInvalidDraftsBeforeRendering() throws {
        let provider = try XCTUnwrap(AudioMCPCatalog.providers.first { $0.id == StudioMacVoices.provider })
        XCTAssertFalse(provider.supportsOAuth)
        XCTAssertTrue(provider.headerKey.isEmpty)
        XCTAssertEqual(provider.transport, .stdio)
        let tools = StudioMacVoices.tools.compactMap { $0["name"] as? String }.map { MCPToolSpec(name: $0) }
        let config = MCPServerConfig(id: provider.id, name: provider.name, providerHint: provider.providerHint,
                                     transport: .stdio, command: provider.command, args: provider.args, cachedTools: tools)
        XCTAssertTrue(provider.matches(config))
        XCTAssertEqual(config.guidedWorkflows.map(\.kind), [.speech])
        XCTAssertEqual(config.voiceLookup?.name, "list_voices")
        XCTAssertThrowsError(try StudioMacVoices.speak(["text": "  "]))
        XCTAssertThrowsError(try StudioMacVoices.speak(["text": "sample", "rate": 900]))
    }

    func testExplicitVoiceLookupDeduplicatesAndPreservesProviderIDs() throws {
        let result = ["content": [["type": "text", "text":
            #"[{"voice_id":"v-1","name":"Marin"},{"voice_id":"v-1","name":"Duplicate"},{"voice_id":"v-2","name":"Sam"}]"#]]]
        let choices = MCPWorkflowLookup.choices(result, voices: true)
        XCTAssertEqual(choices.map(\.name), ["Marin", "Sam"])
        XCTAssertEqual(choices.map(\.id), ["v-1", "v-2"])
        let search = MCPToolSpec(name: "search_voices", inputSchemaJson:
            #"{"properties":{"search":{"type":"string"}},"required":["search"]}"#)
        XCTAssertThrowsError(try MCPWorkflowLookup.arguments(search, values: [:]))
        XCTAssertEqual(try MCPWorkflowLookup.arguments(search, values: ["search":"  Sam ", "script":"unrelated"]) as? [String: String],
                       ["search":"Sam"])
    }

    func testModelControlsAreScopedAndPreserveInputTypes() throws {
        let workflow = MCPGuidedWorkflow(kind: .runModel, tool: run)
        let reply: [String: Any] = ["structuredContent": ["input_schema": ["properties": [
            "count": ["type": "integer", "maximum": 3],
            "loop": ["type": "boolean"]], "required": ["count"]]]]
        let setup = try MCPModelSetup(serverID: "f", workflow: workflow, model: "split", result: reply)
        let server = MCPServerConfig(id: "f", name: "fal", providerHint: "fal")
        XCTAssertTrue(setup.applies(server: server, tool: run, values: ["endpoint_id":"split"]))
        XCTAssertFalse(setup.applies(server: server, tool: run, values: ["endpoint_id":"other"]))
        XCTAssertFalse(setup.applies(server: MCPServerConfig(id: "g", name:"Other"), tool: run, values: ["endpoint_id":"split"]))
        let field = try XCTUnwrap(MCPAudioIntelligence.parseFields(for: setup.form).first { $0.name == "input" })
        let value = try XCTUnwrap(field.typedObject(["count":"2", "loop":"false"]) as? [String: Any])
        XCTAssertEqual(value["count"] as? Int, 2)
        XCTAssertEqual(value["loop"] as? Bool, false)
        XCTAssertNil(field.validationError(value: value))
        XCTAssertNotNil(field.validationError(value: ["count":4]))
        XCTAssertThrowsError(try MCPModelSetup(serverID: "f", workflow: workflow, model: "split", result: ["output_schema": ["properties": ["bad": [:]]]]))
    }

    func testScenarioTargetsModelsAndReadsParameterList() throws {
        let search = MCPToolSpec(name: "search", inputSchemaJson:
            #"{"properties":{"target":{"enum":["assets","models"]},"query":{"type":"string"}},"required":["target","query"]}"#)
        XCTAssertEqual(try MCPWorkflowLookup.arguments(search, values: ["query":"speech"]) as? [String: String], ["query":"speech", "target":"models"])
        let reply: [String: Any] = ["parameters": [["name":"description", "type":"string", "required":true]]]
        let input = try XCTUnwrap(MCPModelSetup.inputSchema(from: reply))
        XCTAssertEqual(input["required"] as? [String], ["description"])
    }

    func testCreativeWorkspaceRecommendationsAndFollowUpKeepAllTakes() throws {
        let server = MCPServerConfig(id: "creative", name: "ElevenLabs", url: "https://api.elevenlabs.io/v1/mcp", cachedTools: [
            MCPToolSpec(name: "creative_generate_speech"), MCPToolSpec(name: "creative_list_voices"),
            MCPToolSpec(name: "creative_generate_in_flow", inputSchemaJson:
                #"{"properties":{"node_type":{"type":"string","enum":["video","tts","sfx","music"]}}}"#),
            MCPToolSpec(name: "creative_transcribe_audio"), MCPToolSpec(name: "creative_get_flow_run_status")
        ])
        XCTAssertEqual(server.guidedWorkflows.map(\.kind), [.speech, .effects, .transcribe, .status])
        XCTAssertEqual(server.voiceLookup?.name, "creative_list_voices")
        let flow = try XCTUnwrap(server.guidedWorkflows.first { $0.isCreativeFlow })
        XCTAssertEqual(flow.audioNodes, ["sfx", "music"])
        XCTAssertEqual(flow.creativeNode([:]), "sfx")
        XCTAssertEqual(flow.creativeNode(["node_type":"music"]), "music")
        let response = ["structuredContent": ["node_types":[["type":"music","default_model_id":"regional-music"]]]]
        XCTAssertEqual(MCPGuidedWorkflow.suggestedModel(response, node: "music"), "regional-music")
        XCTAssertNil(MCPGuidedWorkflow.suggestedModel(response, node: "sfx"))
        let run: [String: Any] = ["flow_id":"flow1","session_ids":["a","b"]]
        let job = try XCTUnwrap(MCPModelJob(server:server, tool:flow.tool.name, arguments:["prompt":"demo"], result:run))
        let step = try XCTUnwrap(job.next(on: server))
        XCTAssertEqual(step.task.tool.name, "creative_get_flow_run_status")
        XCTAssertEqual(step.values, ["flow_id":"flow1","session_ids":"a\nb"])
        XCTAssertNil(MCPModelJob(server:server, tool:step.task.tool.name, arguments:run, result:["all_completed":true]))
        XCTAssertNil(MCPModelJob(server:server, tool:flow.tool.name, arguments:["estimate_only":true], result:run))
    }

    func testScenarioSearchAndPollingUseProjectAndAdvertisedFields() throws {
        let search = MCPToolSpec(name:"search", inputSchemaJson:
            #"{"properties":{"target":{"enum":["assets","models"]},"query":{"type":"string"},"team_id":{"type":"string"},"project_id":{"type":"string"},"public":{"type":"boolean"}}}"#)
        let draft = ["team_id":"a","project_id":"b","query":"music","public":"true"]
        let args = try MCPWorkflowLookup.arguments(search, values:draft)
        XCTAssertEqual(args["public"] as? Bool, true)
        XCTAssertEqual(args["target"] as? String, "models")
        XCTAssertEqual(MCPWorkflowLookup.projectValues(draft), ["team_id":"a","project_id":"b"])
        let wait = MCPToolSpec(name:"jobs_wait", inputSchemaJson:
            #"{"properties":{"team_id":{},"project_id":{},"job_ids":{"type":"array"}}}"#)
        let followUp = try XCTUnwrap(MCPModelJob.lookupArguments(wait, job:"j", original:args))
        XCTAssertEqual(followUp["job_ids"] as? [String], ["j"])
        XCTAssertEqual(followUp["team_id"] as? String, "a")
        XCTAssertEqual(followUp["project_id"] as? String, "b")
        XCTAssertNil(followUp["query"])
        let legacy = MCPToolSpec(name:"job_get", inputSchemaJson: #"{"properties":{"jobId":{"type":"string"}}}"#)
        XCTAssertEqual(MCPModelJob.lookupArguments(legacy, job:"j", original:args) as? [String:String], ["jobId":"j"])
    }

    func testScenarioTransferRejectsIncompleteOrUnorderedPlans() throws {
        let urls = ["https://example.org/part1", "https://example.org/part2"]
        let plan = try ScenarioAudioUpload(["upload_id":"up","upload_urls":urls,"part_size":4], bytes:7)
        XCTAssertEqual(plan.parts.map(\.range), [0..<4, 4..<7])
        XCTAssertThrowsError(try ScenarioAudioUpload(["upload_id":"up","upload_urls":urls], bytes:7))
        XCTAssertThrowsError(try ScenarioAudioUpload(["upload_id":"up","parts":[["part_number":2,"url":urls[0]]]], bytes:7))
        XCTAssertThrowsError(try ScenarioAudioUpload(["upload_id":"up","parts":[["size":4,"url":urls[0]]]], bytes:7))
    }

    func testReplicateUsesVersionAndNeverSubstitutesName() throws {
        let config = MCPServerConfig(id: "r", name: "R", url: "https://mcp.replicate.com/sse", cachedTools: [
            MCPToolSpec(name: "create_predictions", inputSchemaJson: #"{"properties":{"version":{"type":"string"},"input":{"type":"object"}}}"#)])
        let action = try XCTUnwrap(config.guidedWorkflows.first)
        let items = MCPWorkflowLookup.choices(["results": [
            ["owner":"group", "name":"whisper", "latest_version":["id":"v1"]], ["owner":"other", "name":"music"]]], voices: false)
        XCTAssertEqual(items.map(\.id), ["group/whisper", "other/music"])
        XCTAssertEqual(action.modelValues(try XCTUnwrap(items.first)), ["version":"v1"])
        XCTAssertNil(action.modelValues(try XCTUnwrap(items.last)))
    }

    func testQueuedJobsOnlyPrepareFollowupLookups() throws {
        let fields = #"{"properties":{"endpoint_id":{"type":"string"},"request_id":{"type":"string"}}}"#
        var config = MCPServerConfig(id: "fal", name:"F", providerHint:"fal", url:"https://example.org", cachedTools:[
            run, MCPToolSpec(name:"cancel_job", inputSchemaJson:fields),
            MCPToolSpec(name:"check_job", inputSchemaJson:fields), MCPToolSpec(name:"get_job_result", inputSchemaJson:fields)])
        let ticket = try XCTUnwrap(MCPModelJob(server:config, tool:run.name, arguments:["endpoint_id":"demo", "input":["text":"hello"]],
                                               result:["structuredContent":["status":"processing","request_id":"job1"]]))
        let next = try XCTUnwrap(ticket.next(on: config))
        XCTAssertEqual(next.task.tool.name, "check_job")
        XCTAssertEqual(next.values, ["request_id":"job1","endpoint_id":"demo"])
        let finished = try XCTUnwrap(MCPModelJob(server:config, tool:"check_job", arguments:next.values, result:["status":"COMPLETED"]))
        XCTAssertEqual(finished.next(on:config)?.task.tool.name, "get_job_result")
        config.url = "https://other.example.org"
        XCTAssertNil(ticket.next(on:config))
    }
}
