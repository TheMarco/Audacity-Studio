import XCTest
@testable import AudacityStudio

final class MCPSunoTests: XCTestCase {
    func testLibraryGivesEachVersionAnIndependentStreamWithoutACharge() throws {
        let clips = SunoClip.parse(["structuredContent": ["items": [
            ["id": "version-a", "status": "complete", "title": "One"],
            ["id": "version-b", "status": "streaming", "title": "One"]
        ]]])
        XCTAssertEqual(clips.map(\.id), ["version-a", "version-b"])
        let request = try SunoPlayer.streamRequest(clips[1].id)
        XCTAssertEqual(request.url?.absoluteString, "https://api.suno.com/v0/audio/version-b/stream")
        XCTAssertNil(request.httpBody)
        XCTAssertThrowsError(try SunoPlayer.streamRequest(""))
    }

    @MainActor
    func testEmbeddedPlayerRequiresTheMatchingSongAndClosesOnStop() throws {
        let id = "12345678-0000-4000-8000-000000000001"
        let link = URL(string: "https://suno.com/song/\(id)?share=1")
        let clip = SunoClip(id:id, url:link)
        XCTAssertEqual(clip.playerURL?.absoluteString, "https://suno.com/embed/\(id)")
        XCTAssertNil(SunoClip(id:UUID().uuidString, url:link).playerURL)
        XCTAssertNil(SunoClip(id:id).playerURL)
        let player = SunoPlayer()
        player.showEmbed(.init(server:"s", clip:id), job:"a")
        XCTAssertEqual(player.embeddedJob, "a")
        player.stop()
        XCTAssertNil(player.key)
        XCTAssertNil(player.embeddedJob)
    }

    func testAlternateTakesAndPartialGroupsStaySeparate() throws {
        let stems = (0..<24).map { i -> [String: Any] in
            ["audio_id": "clip-\(i)", "stem_type": "part_\(i / 2)", "take": (i % 2) + 1,
             "status": i == 0 ? "error" : "complete"]
        }
        let takes = try SunoTake.parse(["stems": stems + [stems[2]]], mode: .twelve)
        XCTAssertEqual(takes.map(\.stems.count), [11, 12])
        XCTAssertEqual(takes[1].stems.first, SunoStem(id: "clip-1", name: "Part 0"))
        XCTAssertThrowsError(try SunoTake.parse(["stems": stems], mode: .two))
    }

    @MainActor
    func testSeparationResumesAndOneApprovalCoversTheWholeTake() async throws {
        let state = SunoStemSession(key: SunoStemKey(server: "music", clip: "abc"))
        var calls: [String] = []
        var approvals: [Bool] = []
        var inserted: [String] = []
        var files: [URL] = []
        let call: SunoStemSession.Call = { tool, args in
            calls.append(tool)
            switch tool {
            case "audio-stems-create":
                XCTAssertEqual(args["mode"] as? String, "two")
                XCTAssertNotNil(args["idempotency_key"])
                return ["id": "session"]
            case "audio-stems-retrieve":
                XCTAssertEqual(args["group_id"] as? String, "session")
                if calls.count == 2 { throw CancellationError() }
                return ["status": "complete", "stems": [
                    ["take": 1, "audio_id": "v", "stem": "vocals"],
                    ["take": 1, "audio_id": "i", "stem": "instrumental"]]]
            case "audio-download":
                approvals.append(args["confirm"] as? Bool == true)
                if approvals.count == 1 { return ["status": "requires_credit"] }
                return ["url": "https://example.invalid/audio"]
            default: XCTFail(tool); return [:]
            }
        }
        let clip = SunoClip(id: "abc", status: "complete")
        do { try await state.separate(.two, clip: clip, call: call); XCTFail() } catch is CancellationError {}
        try await state.separate(.two, clip: clip, call: call)
        XCTAssertEqual(calls, ["audio-stems-create", "audio-stems-retrieve", "audio-stems-retrieve"])
        let take = try XCTUnwrap(state.current)
        let fetch: SunoStemSession.Fetch = { _, path in try Data([1, 2]).write(to: path) }
        try await state.prepare(take, confirmed: true, call: call, fetch: fetch) { _ in XCTFail() }
        XCTAssertTrue(state.needsCredit)
        try await state.prepare(take, confirmed: true, call: call, fetch: fetch) { ready in
            inserted = ready.map(\.name)
            files = ready.map(\.url)
            XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        }
        XCTAssertEqual(approvals, [false, true, false])
        XCTAssertEqual(inserted, ["Vocals", "Instrumental"])
        XCTAssertTrue(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(state.imported.contains(take.id))
    }
}
