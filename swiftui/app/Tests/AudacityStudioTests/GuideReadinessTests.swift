import XCTest
@testable import AudacityStudio

#if canImport(NeuralHub)
final class GuideReadinessTests: XCTestCase {
    @MainActor
    func testOnlyARealTimeSelectionOffersRangeGain() {
        let store = StudioStore()
        XCTAssertFalse(store.helpFlags.contains("audio"))
        let clip = ClipModel(id: 2, name: "Words", start: 2, end: 6, duration: 4,
                             seqStart: 2, seqEnd: 6, trimLeft: 0, trimRight: 0,
                             stretchRatio: 1, centShift: 0, colorIndex: 0,
                             groupId: -1, version: 1, envelope: [])
        let track = TrackModel(id: 1, index: 0, name: "Speech", selected: true,
                               colorIndex: 0, kind: "wave", clips: [clip])
        store.snapshot.tracks = [track]
        store.selectedTrackId = 1
        store.selectedClipId = 2
        store.editorMode = .waveform
        XCTAssertTrue(store.helpFlags.contains("audio"))
        XCTAssertFalse(store.helpFlags.contains("range"))
        store.snapshot.selection = SelectionModel(t0: 0, t1: 1)
        XCTAssertFalse(store.helpFlags.contains("range"), "Gap")
        store.snapshot.selection = SelectionModel(t0: 3, t1: 4, f0: 240, f1: 980)
        XCTAssertFalse(store.helpFlags.contains("range"), "Frequency edit")
        store.snapshot.selection = SelectionModel(t0: 3, t1: 4)
        XCTAssertTrue(store.helpFlags.contains("range"))
        store.collectedRanges = [4.5..<5.5]
        XCTAssertFalse(store.helpFlags.contains("range"), "Separate ranges")
        let old = store.helpDocument
        store.resetWorkspaceUIState()
        XCTAssertNotEqual(old, store.helpDocument)
        XCTAssertFalse(store.helpFlags.contains("audio"))
    }
}
#endif
