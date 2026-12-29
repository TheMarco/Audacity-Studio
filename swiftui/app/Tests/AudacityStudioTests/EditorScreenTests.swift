import XCTest
import AppKit
import SwiftUI
import CAudacityEngine
@testable import AudacityStudio

/// Optional offscreen UI pass. Run separately with the generated stereo
/// fixture from studio.recording. Never uses the user's project or microphone.
final class EditorScreenTests: XCTestCase {
    @MainActor
    func testEditorPanels() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["STUDIO_EDITOR_SHOTS"], let source = env["STUDIO_TAKE_FIXTURE"] else {
            throw XCTSkip("Set STUDIO_EDITOR_SHOTS and STUDIO_TAKE_FIXTURE for an offscreen layout pass")
        }
        let output = URL(fileURLWithPath:path)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:temp) }
        let copy = temp.appendingPathComponent("Guide vocal.aup3")
        try FileManager.default.copyItem(at:URL(fileURLWithPath:source),to:copy)
        for key in ["HOME","CFFIXED_USER_HOME"] { setenv(key,temp.path,1) }
        defer {
            for key in ["HOME","CFFIXED_USER_HOME"] {
                if let old = env[key] { setenv(key,old,1) } else { unsetenv(key) }
            }
        }
        _ = NSApplication.shared
        let root = (0..<5).reduce(URL(fileURLWithPath:#filePath)) { url,_ in url.deletingLastPathComponent() }
        XCTAssertTrue(au_engine_init(root.appendingPathComponent("share").path))
        defer { au_engine_shutdown() }
        XCTAssertTrue(au_project_open(copy.path))
        let name = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:name))
        defer { prefs.removePersistentDomain(forName:name) }
        let store = StudioStore(workspaceDefaults:prefs)
        store.isEngineReady = true
        store.reloadCatalogs()
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        let clip = try XCTUnwrap(track.clips?.first)
        store.selectPart(track,clip)
        let f = try XCTUnwrap(TakeFolder.read(track.id,clip.id).first)
        XCTAssertEqual(f.cuts,[[0,1],[12000,3]])
        store.setSelection(t0:f.time,t1:f.time+Double(f.frames)/Double(f.rate))
        XCTAssertNotNil(store.punchRange)
        try await capture(TakeEditorView(store:store),"takes",output)
        try await capture(PunchRecordingView(store:store),"punch",output)
        try await capture(MetronomeView(store:store),"click",output)
        store.setRecordInputs([.init(first:0),.init(first:1)])
        try await capture(RecordingInputsView(store:store),"inputs",output)
        try await capture(ClipInsertsView(store:store),"clipfx",output)
        try await capture(ClipLoopView(store:store),"loop",output)
        try await capture(FreezeTrackView(store:store),"freeze",output)
        try await capture(FitDurationView(store:store),"bed",output)
        try await capture(SelectionStatisticsView(store:store),"statistics",output)
        try await capture(RepairReviewView(store:store),"repair",output)
        try await capture(SpeechReviewView(store:store),"speech",output)
        try await capture(SpectralBrushView(store:store),"spectrum",output)
        try await capture(RippleEditSheet(store:store),"ripple",output)
        try await capture(DeliveryQueueView(store:store),"queue",output)
        try await capture(MatchFilesView(),"match",output)
        try await capture(DocumentLibraryView(store:store),"library",output)
        store.commandBoard.show(store)
        XCTAssertGreaterThan(store.commandBoard.rows.count, 4)
        store.activeSheet = nil
        try await capture(CommandPaletteView(store:store,board:store.commandBoard),"commands",output)
        XCTAssertGreaterThanOrEqual(au_track_duplicate(track.id),0)
        store.refreshSnapshot()
        store.selectPart(track,clip)
        try await capture(MixDeskView(store:store,automation:false),"routing",output)
        try await capture(MixDeskView(store:store,automation:true),"automation",output)
        try await capture(MusicDuckingView(store:store),"duck",output)
        try await capture(WaveSyncView(store:store),"sync",output)
        store.editorMode = .multitrack
        try await capture(StudioRootWorkspaceView(store:store).frame(width:1270,height:795),"multitrack",output)
        store.editorMode = .waveform
        try await capture(StudioRootWorkspaceView(store:store).frame(width:1110,height:705),"waveform",output)
        if env["STUDIO_PANEL"]?.contains("captions") == true {
            store.editorMode = .multitrack
            store.revealSidebar(.markers)
            let cues = (0..<1200).map { i -> TimelineCue in
                let start = Double(i)/5
                return TimelineCue(title:"Word \(i)",start:start,end:start+0.16,kind:3)
            }
            XCTAssertTrue(store.addCues(cues,name:"Interview"))
            for (title,scale) in [("captions",3.0),("captions-detail",560.0)] {
                store.pixelsPerSecond = scale
                try await capture(StudioRootWorkspaceView(store:store).frame(width:1270,height:790),title,output)
            }
        }
    }

    @MainActor
    private func capture<V:View>(_ view:V, _ name:String, _ directory:URL) async throws {
        if let filter = ProcessInfo.processInfo.environment["STUDIO_PANEL"],
           !filter.split(separator:",").contains(Substring(name)) { return }
        let host = NSHostingView(rootView:view
            .background(Color(red:0.13,green:0.14,blue:0.16))
            .environment(\.colorScheme,.dark))
        let size = host.fittingSize
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),
                              styleMask:[.borderless], backing:.buffered, defer:false)
        window.appearance = NSAppearance(named:.darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x:-5000,y:-5000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        // Several panels load their content on appear.
        try await Task.sleep(for:.milliseconds(180))
        window.setContentSize(host.fittingSize)
        try await Task.sleep(for:.milliseconds(240))
        host.layoutSubtreeIfNeeded()
        print("Panel \(name) \(host.bounds.size)")
        XCTAssertGreaterThan(host.bounds.width, 100, name)
        XCTAssertLessThanOrEqual(host.bounds.width, 1480, name)
        XCTAssertLessThanOrEqual(host.bounds.height, 930, name)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
        host.cacheDisplay(in:host.bounds,to:bitmap)
        let png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        try png.write(to:directory.appendingPathComponent(name+".png"))
    }
}
