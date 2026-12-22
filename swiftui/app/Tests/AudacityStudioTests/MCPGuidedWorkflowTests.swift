import XCTest
@testable import AudacityStudio

final class MCPGuidedWorkflowTests: XCTestCase {
    private func config(hint: String, tools: [(String, String)]) -> MCPServerConfig {
        MCPServerConfig(
            id: "test-server",
            name: "Test",
            providerHint: hint,
            cachedTools: tools.map { MCPToolSpec(name: $0.0, inputSchemaJson: $0.1) },
            lastConnectedMs: 0
        )
    }

    private func kinds(of server: MCPServerConfig) -> [MCPWorkflowKind] {
        server.guidedWorkflows.map(\.kind)
    }

    func testElevenLabsSurfacesSpeechEffectsTranscribe() {
        let server = config(hint: "elevenlabs", tools: [
            ("text_to_speech", #"{"type":"object","properties":{"text":{"type":"string"},"voice_id":{"type":"string"}},"required":["text"]}"#),
            ("list_voices", #"{"type":"object","properties":{}}"#),
            ("sound_effects", #"{"type":"object","properties":{"text":{"type":"string"},"duration_seconds":{"type":"number"}}}"#),
            ("speech_to_text", #"{"type":"object","properties":{"audio_file_path":{"type":"string"}}}"#),
            ("delete_voice", #"{"type":"object","properties":{"voice_id":{"type":"string"}}}"#),
        ])
        let workflows = server.guidedWorkflows
        XCTAssertEqual(workflows.first?.kind, .speech)
        XCTAssertEqual(workflows.first?.tool.name, "text_to_speech")
        let kinds = kinds(of: server)
        XCTAssertTrue(kinds.contains(.effects))
        XCTAssertTrue(kinds.contains(.transcribe))
        XCTAssertEqual(workflows.count, 3)
        XCTAssertEqual(Set(workflows.map(\.tool.name)), ["text_to_speech", "sound_effects", "speech_to_text"])
    }

    func testLocalTtsSpeakOffersSpeech() {
        let server = config(hint: "mcp-tts", tools: [
            ("speak", #"{"type":"object","properties":{"text":{"type":"string"},"voice":{"type":"string"}},"required":["text"]}"#),
        ])
        let workflows = server.guidedWorkflows
        XCTAssertEqual(workflows.count, 1)
        XCTAssertEqual(workflows.first?.kind, .speech)
        XCTAssertEqual(workflows.first?.tool.name, "speak")
    }

    func testFalOffersFindAndRunModel() {
        let server = config(hint: "fal", tools: [
            ("search_models", #"{"type":"object","properties":{"query":{"type":"string"}}}"#),
            ("run_model", #"{"type":"object","properties":{"model_id":{"type":"string"},"input":{"type":"object"}}}"#),
        ])
        let byKind = Dictionary(uniqueKeysWithValues: server.guidedWorkflows.map { ($0.kind, $0.tool.name) })
        XCTAssertEqual(byKind[.findModel], "search_models")
        XCTAssertEqual(byKind[.runModel], "run_model")
    }

    func testScenarioAndReplicateOfferWorkflowAndRunModel() {
        let scenario = config(hint: "scenario", tools: [
            ("workflow_run", #"{"type":"object","properties":{"workflowId":{"type":"string"},"parameters":{"type":"object"}}}"#),
        ])
        XCTAssertEqual(scenario.guidedWorkflows.first?.kind, .workflow)
        XCTAssertEqual(scenario.guidedWorkflows.first?.tool.name, "workflow_run")

        let replicate = config(hint: "replicate", tools: [
            ("create_prediction", #"{"type":"object","properties":{"version":{"type":"string"},"input":{"type":"object"}}}"#),
        ])
        XCTAssertEqual(replicate.guidedWorkflows.first?.kind, .runModel)
        XCTAssertEqual(replicate.guidedWorkflows.first?.tool.name, "create_prediction")
    }

    func testCustomProviderWithNoRecognizedActionsHasNone() {
        let server = config(hint: "custom", tools: [
            ("summarize_text", #"{"type":"object","properties":{"text":{"type":"string"}}}"#),
            ("fetch_url", #"{"type":"object","properties":{"url":{"type":"string"}}}"#),
        ])
        XCTAssertTrue(server.guidedWorkflows.isEmpty)
    }

    func testKnownProviderWithOnlyAdminToolsHasNone() {
        let server = config(hint: "elevenlabs", tools: [
            ("list_voices", #"{"type":"object","properties":{}}"#),
            ("delete_voice", #"{"type":"object","properties":{"voice_id":{"type":"string"}}}"#),
        ])
        XCTAssertTrue(server.guidedWorkflows.isEmpty)
    }
}
