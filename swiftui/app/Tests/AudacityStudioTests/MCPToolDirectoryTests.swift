import XCTest
@testable import AudacityStudio

final class MCPToolDirectoryTests: XCTestCase {
    func testDiscoveryCombinesPagesAndRejectsRepeatedCursors() throws {
        var pages = MCPToolPages()
        let first: [String: Any] = ["result": ["tools": [["name": "one"]], "nextCursor": "page-two"]]
        let request = try XCTUnwrap(pages.consume(first))
        XCTAssertEqual(request["id"] as? Int, 3)
        XCTAssertEqual((request["params"] as? [String: String])?["cursor"], "page-two")
        var repeated = pages
        XCTAssertThrowsError(try repeated.consume(first))
        XCTAssertNil(try pages.consume(["result": ["tools": [["name": "one"], ["name": "two"]]]]))
        XCTAssertEqual(pages.items.compactMap { $0["name"] as? String }, ["one", "two"])
        XCTAssertThrowsError(try pages.consume(["error": ["message": "Unavailable"]]))
    }

    func testFormPreservesTypesAndMatchesActionsAcrossCategories() throws {
        let tool = MCPToolSpec(name: "edit_audio", title: "Edit audio",
            description: "Edit audio\n\nChange the pitch. Keep the original.",
            inputSchemaJson: #"{"properties":{"clip_ids":{"type":"array","items":{"type":"string"}},"speed":{"type":"number","minimum":0.1,"maximum":3},"count":{"enum":[1,2,3]}},"required":["speed"]}"#)
        XCTAssertEqual(tool.group, .edit)
        XCTAssertEqual(tool.guidance, "Change the pitch.")
        XCTAssertTrue(tool.matches("pitch EDIT"))
        let fields = MCPAudioIntelligence.parseFields(for: tool)
        let clips = try XCTUnwrap(fields.first { $0.name == "clip_ids" })
        XCTAssertTrue(clips.canPickReference)
        XCTAssertEqual(clips.kind, .stringList)
        XCTAssertEqual(clips.listValue("  A\n\nB \n"), ["A", "B"])
        let speed = try XCTUnwrap(fields.first { $0.name == "speed" })
        XCTAssertNotNil(speed.validationError(value: nil))
        XCTAssertNotNil(speed.validationError(value: 4.0))
        XCTAssertNil(speed.validationError(value: 1.5))
        XCTAssertEqual(fields.first { $0.name == "count" }?.enumValues as? [Int], [1, 2, 3])
        XCTAssertEqual(MCPToolSpec(name: "account-balance").group, .account)
    }

    func testNestedControlsAndListsSendTheProviderTypes() throws {
        let spec = MCPToolSpec(name: "mix", inputSchemaJson:
            #"{"properties":{"parts":{"type":"array","items":{"type":"object","properties":{"level":{"type":"number","maximum":1},"solo":{"type":"boolean"}},"required":["level"]}}}}"#)
        let field = try XCTUnwrap(MCPAudioIntelligence.parseFields(for: spec).first)
        let value = field.typedObject([["level":"0.75","solo":"false"]])
        let parts = try XCTUnwrap(value as? [[String: Any]])
        XCTAssertEqual(parts.first?["level"] as? Double, 0.75)
        XCTAssertEqual(parts.first?["solo"] as? Bool, false)
        XCTAssertNil(field.validationError(value: value))
        XCTAssertNotNil(field.validationError(value: field.typedObject([["level":"2"]])))
        XCTAssertNotNil(field.validationError(value: field.typedObject([["solo":"true"]])))
    }

    func testResultPickerUsesStructuredAndTextResponses() throws {
        let voices = MCPResultReference.parse(["structuredContent": [
            "voices": [["voice_id": "v1", "name": "Alice"], ["voice_id": "v2", "name": "Ada"]]
        ]])
        XCTAssertEqual(voices.map(\.id), ["v1", "v2"])
        let response = MCPResultReference.parse(["content": [
            ["type": "text", "text": #"{"items":[{"id":"v1","title":"Alice"}]}"#]
        ]])
        XCTAssertEqual(response.first, voices.first)
    }
}
