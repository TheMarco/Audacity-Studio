import XCTest
import AppKit
import CAudacityEngine
import StemKit
@testable import AudacityStudio

final class EditorTests: XCTestCase {
    @MainActor
    func testRecordingLocksAudioHistoryButLeavesTextUndoAvailable() throws {
        _ = NSApplication.shared
        let store = StudioStore()
        store.snapshot.canUndo = true
        store.snapshot.canRedo = true
        let rect = NSRect(x: 0, y: 0, width: 240, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: rect)
        editor.allowsUndo = true
        window.contentView = editor
        XCTAssertTrue(window.makeFirstResponder(editor))
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.canUndoAudio || store.canRedoAudio)
        XCTAssertFalse(store.saveProject(saveAs: true))
        XCTAssertTrue(isEditingText(in: window))
        editor.insertText("Cue", replacementRange: NSRange(location: 0, length: 0))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(editor.string, "")
        undo.redo()
        XCTAssertEqual(editor.string, "Cue")
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.canUndoAudio || store.canRedoAudio)
        state.recording_pending = false
        store.updateRecordingState(state) { -1 }
        XCTAssertTrue(store.canUndoAudio && store.canRedoAudio)
    }

    @MainActor
    func testDropoutWarningIsShownOnceAfterRecoveringAudio() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state) { XCTFail("The take is still pending"); return 0 }
        XCTAssertNil(store.errorMessage)
        state.recording_pending = false
        store.updateRecordingState(state) { 4.25 }
        XCTAssertTrue(store.errorMessage?.contains(store.formatTime(4.25)) == true)
        store.errorMessage = nil
        store.updateRecordingState(state) { 4.25 }
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testUnexpectedEndOfInputWarnsOnceAndPrioritizesUnsavedAudio() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_interrupted = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        XCTAssertEqual(store.statusMessage, "Recording interrupted")
        XCTAssertTrue(store.errorMessage?.contains("input") == true)
        store.errorMessage = nil
        store.updateRecordingState(state)
        XCTAssertNil(store.errorMessage)

        state.recording_interrupted = false
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_interrupted = true
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recordingPending)
        XCTAssertTrue(store.statusMessage.contains("not saved"))
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testRecordingIndicatorAfterWriteFailure() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recording)
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.recording)
        XCTAssertTrue(store.telemetry.recordingPending)
        XCTAssertTrue(store.statusMessage.contains("stopped"))
        state.recording_pending = false
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        XCTAssertFalse(store.statusMessage.contains("not saved"))
        state.recovery_failed = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recoveryFailed)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        state.recovery_failed = false
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.recoveryFailed)
    }

    func testLinkedBassTreble() {
        var values = ["Bass": 12.0, "Treble": -8, "Gain": 2]
        LinkedBassTreble.adjust(&values, changed: "Link Sliders")
        XCTAssertEqual(values["Gain"], -4)
        values["Treble"] = 8
        LinkedBassTreble.adjust(&values, changed: "Treble")
        XCTAssertEqual(values["Gain"], -10)
        values["Gain"] = -29
        LinkedBassTreble.adjust(&values, changed: "Gain")
        XCTAssertEqual(values["Bass"], 30)
        XCTAssertEqual(values["Treble"], 28)
        values["Gain"] = 22
        LinkedBassTreble.adjust(&values, changed: "Gain")
        XCTAssertEqual(values, ["Gain": 15, "Bass": -30, "Treble": -30])
    }

    @MainActor
    func testWorkspaceRoundTripAndFocus() throws {
        let suite = "StudioWorkspaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.applyWorkspace(.mastering)
        XCTAssertTrue(store.rackTargetMaster)
        store.selectedRackSlotIndex = 3
        store.applyWorkspace(.multitrack)
        XCTAssertFalse(store.rackTargetMaster)
        XCTAssertNil(store.selectedRackSlotIndex)
        store.selectedRackSlotIndex = 2
        store.selectedTrackId = 42
        XCTAssertNil(store.selectedRackSlotIndex)
        store.revealSidebar(.properties)
        store.sidebarWidth = 342
        store.trackHeight = 128
        store.preferredDockHeight = 313
        store.toggleDock()
        store.toggleEditorFocus()
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertFalse(store.dockVisible)
        store.toggleEditorFocus()
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertFalse(store.dockVisible)
        store.saveWorkspace()
        store.applyWorkspace(.mastering)
        XCTAssertEqual(store.activeBottomTab, .analysis)
        XCTAssertTrue(store.dockVisible)
        store.applyWorkspace(.podcast)
        XCTAssertFalse(store.rackTargetMaster)
        XCTAssertEqual(store.activeSidebarTab, .markers)
        let reopened = StudioStore(workspaceDefaults: defaults)
        reopened.restoreWorkspacePreferences()
        XCTAssertEqual(reopened.activeSidebarTab, .properties)
        XCTAssertEqual(reopened.sidebarWidth, 342)
        XCTAssertEqual(reopened.trackHeight, 128)
        XCTAssertEqual(reopened.preferredDockHeight, 313)
        XCTAssertFalse(reopened.dockVisible)
        reopened.switchEditorMode(.waveform)
        reopened.switchEditorMode(.multitrack)
        XCTAssertFalse(reopened.dockVisible)
        reopened.toggleEditorFocus()
        reopened.revealSidebar(.effects)
        XCTAssertFalse(reopened.isEditorFocused)
        XCTAssertTrue(reopened.sidebarVisible)
        reopened.resetWorkspace()
        XCTAssertTrue(reopened.dockVisible)
        XCTAssertNil(reopened.preferredDockHeight)
        XCTAssertEqual(reopened.sidebarWidth, 290)
        let fresh = StudioStore(workspaceDefaults: defaults)
        fresh.restoreWorkspacePreferences()
        XCTAssertTrue(fresh.savedWorkspaces.isEmpty)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 740, preferred: nil), 210)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 900, preferred: nil), 264)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 740, preferred: 330), 330)
    }

    @MainActor
    func testNamedWorkspaceAndInspector() throws {
        let suite = "StudioNamedWorkspaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.revealSidebar(.markers)
        store.openInspector()
        store.inspectorWidth = 318
        store.soloInspector = true
        store.snapDivision = .quarter
        store.timeFormat = .samples
        store.followMode = .smooth
        store.spectrogramFftSize = 4096
        store.createWorkspace("  Dialogue  ")
        XCTAssertEqual(store.customWorkspaces, ["Dialogue"])
        XCTAssertNil(store.validWorkspaceName("dialogue"))
        XCTAssertNil(store.validWorkspaceName("multitrack"))
        XCTAssertNil(store.validWorkspaceName("  "))
        store.saveWorkspace()
        store.toggleEditorFocus()
        XCTAssertTrue(store.panelsHidden)
        store.toggleEditorFocus()
        XCTAssertTrue(store.inspectorVisible)
        store.applyWorkspace(.mastering)
        XCTAssertFalse(store.inspectorVisible)
        store.createWorkspace("Mix")
        store.applyCustomWorkspace("Dialogue")
        store.renameWorkspace("Dialogue edit")
        let newSession = StudioStore(workspaceDefaults: defaults)
        newSession.restoreWorkspacePreferences()
        XCTAssertEqual(newSession.workspaceName, "Dialogue edit")
        XCTAssertEqual(newSession.activeSidebarTab, .markers)
        XCTAssertTrue(newSession.inspectorVisible)
        XCTAssertTrue(newSession.sidebarVisible)
        XCTAssertTrue(newSession.soloInspector)
        XCTAssertEqual(newSession.inspectorWidth, 318)
        XCTAssertEqual(newSession.snapDivision, .quarter)
        XCTAssertEqual(newSession.timeFormat, .samples)
        XCTAssertEqual(newSession.followMode, .smooth)
        XCTAssertEqual(newSession.spectrogramFftSize, 4096)
        newSession.resetWorkspace()
        XCTAssertEqual(newSession.customWorkspaces, ["Mix"])
        let reopened = StudioStore(workspaceDefaults: defaults)
        reopened.restoreWorkspacePreferences()
        XCTAssertNil(reopened.customWorkspace)
        XCTAssertFalse(reopened.inspectorVisible)
        reopened.applyCustomWorkspace("Mix")
        XCTAssertTrue(reopened.rackTargetMaster)

        let legacy = #"{"editor":"Multitrack","sidebar":"Inspector","dock":"Mixer","sidebarVisible":true,"dockVisible":false,"spectral":false,"master":false,"sidebarWidth":280,"trackHeight":112,"spectralSplit":0.5}"#
        let old = try JSONDecoder().decode(WorkspaceLayout.self, from: Data(legacy.utf8))
        XCTAssertNil(old.inspectorVisible)
        XCTAssertEqual(old.sidebar, .properties)
    }

    @MainActor
    func testQuietWaveformsFollowZoomWithoutChangingSamples() throws {
        let suite = "WaveformZoomTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.snapshot.duration = 10
        store.fitSessionToViewport()
        let samples: [Float] = [-1, 1, 0.8, -0.02, 0.04, 0.015, -0.01, 0.02, 0.01]
        let left = WaveformSliceResult(peaks: samples, revision: 1)
        let right = WaveformSliceResult(peaks: [0,0,0, -0.1,0.01,0.02, 0,0,0], revision: 2)
        let visible = 0.34..<1.0
        func scale() -> Float {
            store.waveformMagnification.scale(zoom: store.timelineMagnification,
                                              left: left, right: right, visible: visible)
        }
        XCTAssertEqual(store.waveformMagnification, .automatic)
        XCTAssertEqual(scale(), 1)
        store.zoom(by: 2)
        XCTAssertEqual(scale(), 3)
        store.zoom(by: 12)
        XCTAssertEqual(scale(), 9, accuracy: 0.001)
        XCTAssertEqual(WaveformMagnification.automatic.scale(zoom: 20, left: left, right: right), 1)
        store.waveformMagnification = .original
        XCTAssertEqual(scale(), 1)
        XCTAssertEqual(StudioStore(workspaceDefaults: defaults).waveformMagnification, .original)
        store.waveformMagnification = .fit
        store.fitSessionToViewport()
        XCTAssertEqual(scale(), 9, accuracy: 0.001)
        XCTAssertEqual(WaveformMagnification.fit.scale(zoom: 1, left: left, right: nil, visible: visible), 22.5, accuracy: 0.001)
        for (peak, expected) in [(Float.zero, Float(1)), (0.0001, 64), (0.97, 1)] {
            let mono = WaveformSliceResult(peaks: [-peak,peak,0], revision: 3)
            XCTAssertEqual(WaveformMagnification.fit.scale(zoom: 1, left: mono, right: nil), expected)
        }
        XCTAssertEqual(WaveformMagnification.decibelLabel(1, scale: 10), "-20")
        XCTAssertEqual(WaveformMagnification.decibelLabel(-0.5, scale: 10), "-26")
        XCTAssertEqual(WaveformMagnification.decibelLabel(0, scale: 10), "−∞")
        XCTAssertEqual(left.peaks, samples)
    }

    @MainActor
    func testWaveformSliderAnchorsAtPlayheadIndependentlyOfSpeed() {
        let store = StudioStore()
        store.snapshot.duration = 10
        store.switchEditorMode(.waveform)
        store.telemetry.speed = 1.44
        store.telemetry.playhead = 6
        let initialTimelineScale = store.pixelsPerSecond
        for zoom in [2.0, 15.5, 2000, 8, 1] {
            store.setWaveformZoom(span: 1 / zoom)
            XCTAssertEqual(store.waveformTimeZoom, zoom, accuracy: 1e-8)
            XCTAssertEqual(store.waveformViewStartFrac + 0.6 / zoom, 0.6, accuracy: 1e-8)
            XCTAssertEqual(store.pixelsPerSecond, initialTimelineScale)
            XCTAssertEqual(store.telemetry.speed, 1.44)
        }
        XCTAssertEqual(store.waveformViewStartFrac, 0, accuracy: 1e-8)
        XCTAssertEqual(store.waveformViewEndFrac, 1, accuracy: 1e-8)
        store.snapshot.duration = 3600
        store.snapshot.sampleRate = 48000
        store.setWaveformZoom(span: 0)
        XCTAssertEqual(3600 * 48000 / store.waveformTimeZoom, 256, accuracy: 1e-4)
    }

    @MainActor
    func testEditorGridAndTimeDisplay() {
        let store = StudioStore()
        store.snapshot.tempo = 120
        store.timeFormat = .bars
        XCTAssertEqual(store.formatTime(0), "001:1:000")
        XCTAssertEqual(store.formatTime(0, duration: true), "000:0:000")
        XCTAssertEqual(store.formatTime(2, duration: true), "001:0:000")
        store.snapshot.timeSigUpper = 6
        store.snapshot.timeSigLower = 8
        XCTAssertEqual(store.formatTime(1.5, duration: true), "001:0:000")
        XCTAssertEqual(store.snappedTime(0.39), 0.5)
        store.snapDivision = .sixteenth
        XCTAssertEqual(store.snappedTime(0.39), 0.375)
        XCTAssertEqual(store.snappedTime(0.39, bypass: true), 0.39)
        XCTAssertTrue(store.snapEnabled)
        store.snapEnabled = false
        XCTAssertEqual(store.snappedTime(0.39), 0.39)
        XCTAssertEqual(store.snappedTime(-2), 0)
        store.snapshot.duration = 10
        store.fitSessionToViewport()
        store.updateTimelineWidth(648)
        XCTAssertEqual(store.pixelsPerSecond, 60)
        store.pixelsPerSecond = 120
        store.updateTimelineWidth(850)
        XCTAssertEqual(store.pixelsPerSecond, 120)
        store.updateTimelineWidth(214)
        store.snapshot.selection = SelectionModel(t0: 2, t1: 6)
        store.zoomToSelection()
        XCTAssertLessThan(store.pixelsPerSecond * 4, store.lastViewportWidth)
        store.switchEditorMode(.waveform)
        store.snapshot.selection = SelectionModel(t0: 9.9999, t1: 10)
        store.zoomToSelection()
        XCTAssertEqual(store.waveformViewEndFrac, 1)
        XCTAssertEqual(store.waveformViewStartFrac, 0.9995, accuracy: 1e-8)
        store.switchEditorMode(.waveform)
        XCTAssertEqual(store.waveformViewStartFrac, 0.9995, accuracy: 1e-8)
    }

    func testSpectralMarqueeBounds() {
        XCTAssertEqual(SelectionModel.spectralBounds(0.8, 0.3, height: 200), 0.3...0.8)
        for y in [-1.0, 0, 0.4, 1, 2] {
            let bounds = SelectionModel.spectralBounds(y, y, height: 200)
            XCTAssertGreaterThanOrEqual(bounds.lowerBound, 0)
            XCTAssertLessThanOrEqual(bounds.upperBound, 1)
            XCTAssertEqual(bounds.upperBound - bounds.lowerBound, 0.01, accuracy: 1e-9)
        }
    }

    @MainActor
    func testEditorCommands() async throws {
        // The engine is process-wide. Run the command sequence in a single
        // isolated session, without starting the application or audio devices.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldHome = ProcessInfo.processInfo.environment
        for key in ["HOME", "CFFIXED_USER_HOME"] { setenv(key, dir.path, 1) }
        defer {
            for key in ["HOME", "CFFIXED_USER_HOME"] {
                if let value = oldHome[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("share/nyquist-runtime").path))
        XCTAssertTrue(au_engine_init(root.appendingPathComponent("share").path))
        defer { au_engine_shutdown() }
        let store = StudioStore()
        // An idle server must not attempt to open a Keychain on first launch.
        XCTAssertTrue(store.localMCPServer.authToken.isEmpty)
        store.reloadCatalogs()
        XCTAssertEqual(store.effects.first { $0.id == "builtin:Tone" }?.effectType, 1)
        XCTAssertEqual(store.effects.first { $0.id == "builtin:Amplify" }?.effectType, 2)
        XCTAssertEqual(store.effects.first { $0.id == "nyquist:rms" }?.effectType, 3)
        if ProcessInfo.processInfo.environment["STUDIO_TEST_NATIVE_AU"] == "1" {
            _ = NSApplication.shared
            let unit = try XCTUnwrap(store.effects.first {
                $0.family == "AudioUnit" && $0.name.contains("AUDelay") && $0.realtime
            })
            XCTAssertTrue(au_project_new(48000))
            XCTAssertEqual(au_rtfx_add(-1, unit.id), 0)
            XCTAssertGreaterThanOrEqual(au_track_add_wave("Redo", 1, 48000), 0)
            XCTAssertTrue(au_history_undo())
            var w: Int32 = 0, h: Int32 = 0
            let view = try XCTUnwrap(au_plugin_ui_create_realtime_view(-1, 0, &w, &h))
            XCTAssertTrue(au_plugin_ui_commit_realtime_view(view, -1, 0))
            au_plugin_ui_destroy_view(view)
            XCTAssertTrue(au_history_redo())
            XCTAssertTrue(au_project_new(48000))
        }
        let lowPass = store.getEffectParams(pluginId: "nyquist:lowpass")
        XCTAssertEqual(lowPass.params?.first?.numericText, true)
        XCTAssertEqual(lowPass.params?.last?.options?.count, 5)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.realtimeRackTargetId)
        store.rackTargetMaster = true
        XCTAssertEqual(store.realtimeRackTargetId, -1)
        store.rackTargetMaster = false
        store.seek(to: 1.125)
        XCTAssertTrue(store.applyEffect(pluginId: "builtin:Tone", paramsJson: #"{"__duration":0.25}"#))
        let generated = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(generated.start, 1.125, accuracy: 1e-6)
        XCTAssertEqual(generated.duration, 0.25, accuracy: 1e-6)
        let audio = try XCTUnwrap(store.snapshot.tracks.first?.id)
        let local = store.localMCPServer
        local.autoStartOnLaunch = false
        local.attach(store: store)
        let invalid = local.executeTool(name: "audacity_analyze_spectrum", args: ["fftSize": Int64.max])
        XCTAssertFalse(invalid.0)
        XCTAssertTrue(invalid.1.contains("fftSize"))
        let mix = dir.appendingPathComponent("Mix.wav")
        let export: [String: Any] = ["mode": "full_mix", "path": mix.path, "channels": NSNull()]
        let rendered = local.executeTool(name: "audacity_export_audio", args: export)
        XCTAssertTrue(rendered.0, rendered.1)
        let original = try Data(contentsOf: mix)
        XCTAssertFalse(local.executeTool(name: "audacity_export_audio", args: export).0)
        XCTAssertFalse(local.executeTool(name: "audacity_export_audio", args: ["mode": "selection", "path": mix.path]).0)
        XCTAssertEqual(try Data(contentsOf: mix), original)
        XCTAssertTrue(local.executeTool(name: "audacity_edit_track",
                                        args: ["operation": "select", "trackId": NSNull(), "value": true]).0)
        let shelves = try XCTUnwrap(store.getEffectParams(pluginId: "builtin:Bass and Treble").params)
        XCTAssertTrue(shelves.contains(where: { $0.key == "Link Sliders" && $0.type == "bool" }))
        for (t, gain) in [(1.125, 1.0), (1.25, 0.25), (1.375, 1.0)] {
            store.setEnvelopePoint(trackId: audio, clipId: generated.id, time: t, gain: gain)
        }
        let automated = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        let drag = automated.envelopeDragTime(automated.envelope[1], to: 1.375, rate: 48000)
        store.moveEnvelopePoint(trackId: audio, clipId: generated.id, index: 1, time: 1.375, gain: 3.98)
        let moved = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(moved.envelope[1].val, 3.98, accuracy: 0.001)
        XCTAssertEqual(moved.envelope.count, 3)
        XCTAssertEqual(moved.envelope[1].t, drag, accuracy: 1e-9)
        XCTAssertEqual(moved.envelope.last?.val, 1)
        store.undo()
        XCTAssertTrue(au_clip_trim_left(audio, generated.id, 1.1875))
        XCTAssertTrue(au_clip_trim_right(audio, generated.id, 1.3125))
        XCTAssertTrue(store.refreshSnapshot())
        let trimmed = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(trimmed.visibleEnvelope.map(\.index), [1])
        XCTAssertEqual(try XCTUnwrap(trimmed.envelopeStartGain), 0.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(trimmed.envelopeEndGain), 0.5, accuracy: 1e-6)
        for _ in 0..<5 { store.undo() }
        store.undo()
        XCTAssertTrue(store.snapshot.tracks.isEmpty)
        let formats = try XCTUnwrap(au_export_formats_json())
        let options = try JSONDecoder().decode([ExportFormatModel].self, from: Data(String(cString: formats).utf8))
        au_engine_free_string(formats)
        let opus = try XCTUnwrap(options.first { $0.formatId == "Opus" })
        XCTAssertEqual(opus.availableRates(projectRate: 44100), [8000, 12000, 16000, 24000, 48000])
        XCTAssertTrue(options.allSatisfy { $0.extensions.first?.isEmpty == false })
        XCTAssertEqual(Set(options.map(\.formatId)).count, options.count)
        XCTAssertTrue(au_project_new(48000))
        let first = au_track_add_wave("First", 1, 48000)
        let second = au_track_add_wave("Second", 1, 48000)
        for id in [first, second] {
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 1, -1, -1, "{}"))
        }
        XCTAssertTrue(au_track_set_selected(first, false))
        XCTAssertTrue(au_track_set_selected(second, true))
        let file = dir.appendingPathComponent("Session.aup3").path
        XCTAssertTrue(au_project_save_as(file))
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_project_open(file))
        XCTAssertTrue(store.refreshSnapshot())
        let target = try XCTUnwrap(store.snapshot.tracks.last)
        XCTAssertTrue(target.selected)
        XCTAssertEqual(store.selectedTrackId, target.id)
        XCTAssertEqual(store.selectedClipId, target.clips?.first?.id)
        XCTAssertEqual(store.realtimeRackTargetId, target.id)
        XCTAssertTrue(store.setTrackSelected(target.id, selected: false))
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.selectedTrack)
        XCTAssertNil(store.realtimeRackTargetId)
        XCTAssertFalse(store.snapshot.tracks.contains(where: \.selected))
        store.selectOnlyWaveTrack(target.id)
        XCTAssertFalse(store.snapshot.canUndo)
        let metadata = ["Artist": "Ana", "Custom tag": "🎵"]
        XCTAssertTrue(store.saveMetadata(metadata))
        XCTAssertTrue(store.snapshot.dirty)
        XCTAssertEqual(store.metadataTags(), metadata)
        XCTAssertFalse(store.saveMetadata(["Artist": "Ana", "ARTIST": "Bob"]))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.metadataTags(), metadata)
        store.undo()
        XCTAssertFalse(store.snapshot.dirty)
        XCTAssertEqual(store.metadataTags(), [:])
        store.setTrackPan(target.id, pan: 0)
        XCTAssertFalse(store.snapshot.dirty)
        XCTAssertFalse(store.snapshot.canUndo)
        store.setTrackPan(target.id, pan: 0.5)
        XCTAssertTrue(store.snapshot.canUndo)
        XCTAssertTrue(store.snapshot.dirty)
        store.undo()
        XCTAssertTrue(store.snapshot.canRedo)
        store.toggleMute(target.id)
        XCTAssertFalse(store.snapshot.canRedo)
        XCTAssertEqual(store.snapshot.history.last?.label, "Mute")
        store.selectOnlyWaveTrack(target.id)
        store.setSelection(t0: 0.5, t1: 0.5 + 1.0 / 48000)
        XCTAssertTrue(store.snapshot.selection.hasTimeRange)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.snapshot.tracks[0].clips?.first?.duration, 1)
        XCTAssertEqual(try XCTUnwrap(store.snapshot.tracks[1].clips?.last?.end) * 48000, 47999, accuracy: 0.01)

        // Half the first display column covers a constant signal. The other
        // half falls on the next (silent) source column in the tile cache.
        let raw = dir.appendingPathComponent("Pulse.f32")
        try [Float](repeating: 0.5, count: 32).withUnsafeBytes { try Data($0).write(to: raw) }
        XCTAssertTrue(au_project_new(8192))
        XCTAssertTrue(au_import_raw(raw.path, 1, 8192, 32, true, false, 0))
        XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
        let track = try XCTUnwrap(store.selectedTrack)
        // A view may request its last snapshot during a track change. A
        // successful retry must replace the failed read's blank Metal buffer.
        let pulse = try XCTUnwrap(track.clips?.first)
        XCTAssertTrue(au_track_delete(track.id))
        let unavailable = store.fetchWaveformSlice(trackId: track.id, clip: pulse, channel: 0, columns: 16)
        let missingTrack = store.fetchTrackWaveformSlice(track: track, channel: 0, t0: 0, t1: pulse.end, columns: 16)
        let missingSpectrum = store.fetchSpectrogramSlice(trackId: track.id, clip: pulse,
            t0: 0, t1: pulse.end, width: 16, height: 32)
        XCTAssertTrue(au_history_undo())
        let restored = store.fetchWaveformSlice(trackId: track.id, clip: pulse, channel: 0, columns: 16)
        let restoredTrack = store.fetchTrackWaveformSlice(track: track, channel: 0, t0: 0, t1: pulse.end, columns: 16)
        let restoredSpectrum = store.fetchSpectrogramSlice(trackId: track.id, clip: pulse,
            t0: 0, t1: pulse.end, width: 16, height: 32)
        XCTAssertEqual(missingSpectrum.revision, 0)
        XCTAssertNotEqual(restoredSpectrum.revision, 0)
        XCTAssertNotEqual(unavailable.peaks, restored.peaks)
        XCTAssertNotEqual(unavailable.revision, restored.revision)
        XCTAssertNotEqual(missingTrack.peaks, restoredTrack.peaks)
        XCTAssertNotEqual(missingTrack.revision, restoredTrack.revision)
        let slice = store.tileCache.trackWaveformSlice(track: track, channel: 0, t0: 1.0 / 512,
            t1: 33.0 / 512, targetColumns: 16, generation: 1)
        XCTAssertEqual(slice.peaks.count, 48)
        XCTAssertEqual(try XCTUnwrap(slice.peaks.dropFirst(2).first), 0.5 / sqrt(2), accuracy: 1e-6)

        let input = dir.appendingPathComponent("Voice 🎵.wav")
        XCTAssertTrue(au_export_audio(input.path, "WAV", 8192, 1, false, 0, 0, nil))
        let batch = #"[{"command":"builtin:Invert"},{"command":"ExportWAV"}]"#
        // Undo advances the clip version. Capture the current state for the batch test.
        XCTAssertTrue(store.refreshSnapshot())
        let tracksBeforeBatch = store.snapshot.tracks
        let before = store.snapshot.historyIndex
        XCTAssertTrue(store.runMacroSteps(batch, batchFile: "").first?.hasPrefix("FAILED") == true)
        let messages = store.runMacroSteps(batch, batchFile: input.path)
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.allSatisfy { $0.hasPrefix("OK") })
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.snapshot.historyIndex, before)
        XCTAssertEqual(store.snapshot.tracks, tracksBeforeBatch)
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_import_file(dir.appendingPathComponent("Voice 🎵_processed.wav").path, -1, 0))
        XCTAssertTrue(store.refreshSnapshot())
        let processed = try XCTUnwrap(store.selectedTrack)
        XCTAssertEqual(processed.sampleRate, 8192)
        XCTAssertEqual(processed.channels, 1)
        var peaks = [Float](repeating: 0, count: 3)
        XCTAssertTrue(au_waveform_get_track_peaks(processed.id, 0, 0, 32.0 / 8192, 1, &peaks))
        XCTAssertEqual(peaks[0], -0.5, accuracy: 0.001)
        store.mixAndRender(replaceOriginals: false)
        XCTAssertEqual(store.snapshot.tracks.count, 2)
        XCTAssertEqual(store.selectedTrackId, store.snapshot.tracks.last?.id)
        XCTAssertFalse(store.snapshot.tracks[0].selected)
        store.undo()
        XCTAssertEqual(store.selectedTrackId, processed.id)

        // The normal Delete command on a frequency box must preserve timing,
        // unaffected frequencies, other tracks and the ability to undo.
        XCTAssertTrue(au_project_new(48000))
        let whistle = au_track_add_wave("Whistle", 1, 48000)
        let backing = au_track_add_wave("Backing", 1, 48000)
        for id in [whistle, backing] {
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 3, -1, -1,
                                                   #"{"Frequency":2290,"Amplitude":0.4}"#))
        }
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(whistle)
        func rms(_ track: Int64, _ start: Double) -> Float {
            var values = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(track, 0, start, start + 0.5, 1, &values))
            return values[2]
        }
        let originalRMS = rms(whistle, 1.25)
        XCTAssertEqual(originalRMS, 0.4 / sqrt(2), accuracy: 0.001)
        store.setSelection(t0: 2, t1: 1, f0: 2090, f1: 2500)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.selectedTrack?.clips?.first?.duration ?? 0, 3, accuracy: 0.0001)
        XCTAssertLessThan(rms(whistle, 1.25), 0.02)
        XCTAssertEqual(rms(whistle, 0.25), originalRMS, accuracy: 0.001)
        XCTAssertEqual(rms(backing, 1.25), originalRMS, accuracy: 0.001)
        store.undo()
        XCTAssertEqual(rms(whistle, 1.25), originalRMS, accuracy: 0.001)
        store.redo()
        XCTAssertLessThan(rms(whistle, 1.25), 0.02)
        store.undo()
        store.setSelection(t0: 1, t1: 2, f0: 5000, f1: 6000)
        store.deleteSelectionOrSelectedClip(ripple: false)
        XCTAssertEqual(rms(whistle, 1.25), originalRMS, accuracy: 0.002)
        store.undo()
        XCTAssertTrue(au_track_set_selected(backing, true))
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.selectedTrackId, whistle)
        store.setSelection(t0: 1, t1: 2, f0: 2090, f1: 2500)
        XCTAssertTrue(store.editSpectralBand(gainDB: -12), store.errorMessage ?? "")
        XCTAssertLessThan(rms(whistle, 1.25), originalRMS * 0.5)
        XCTAssertGreaterThan(rms(whistle, 1.25), originalRMS * 0.1)
        store.setSelection(t0: 0, t1: 1, f0: 2090, f1: 2500)
        store.repeatLastEffect()
        XCTAssertLessThan(rms(whistle, 0.25), originalRMS * 0.5)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        let bandHistory = store.snapshot.historyIndex
        store.selectOnlyWaveTrack(backing)
        store.repeatLastEffect()
        XCTAssertEqual(store.snapshot.historyIndex, bandHistory)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        store.selectOnlyWaveTrack(whistle)
        XCTAssertTrue(au_track_set_selected(backing, true))
        store.undo()
        store.undo()
        XCTAssertTrue(au_track_set_selected(backing, true))
        XCTAssertTrue(store.refreshSnapshot())
        store.setSelection(t0: 1, t1: 2, f0: 2090, f1: 2500)
        XCTAssertTrue(store.editSpectralBand())
        store.setSelection(t0: 0, t1: 1, f0: 2090, f1: 2500)
        store.repeatLastEffect()
        XCTAssertLessThan(rms(whistle, 0.25), 0.02)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        store.undo()
        store.undo()
        store.selectOnlyWaveTrack(whistle)
        store.setSelection(t0: 1, t1: 2)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.trackEndTime(try XCTUnwrap(store.selectedTrack)), 2, accuracy: 0.0001)

        // Click in the second clip, then apply gain without a time selection.
        // The first clip and the unselected parts of a range must survive.
        XCTAssertTrue(au_project_new(48000))
        let takes = au_track_add_wave("Gain targets", 1, 48000)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", takes, 0, 1, -1, -1,
                                               #"{"Frequency":440,"Amplitude":0.5}"#))
        XCTAssertTrue(au_clip_split_at(takes, 0.5))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(takes)
        func peakAt(_ t: Double) -> Float {
            var samples = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(takes, 0, t, t + 0.05, 1, &samples))
            return samples[1]
        }
        store.focusWaveform(at: 0.5)
        XCTAssertEqual(store.waveformGainRange, 0.5..<1)
        XCTAssertTrue(store.applyWaveformGain(-6.0206))
        XCTAssertEqual(peakAt(0.2), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.25, accuracy: 0.001)
        store.repeatLastEffect()
        XCTAssertEqual(peakAt(0.2), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.125, accuracy: 0.001)
        store.undo()
        store.undo()
        store.setSelection(t0: 0.2, t1: 0.3)
        XCTAssertTrue(store.applyWaveformGain(-6.0206))
        XCTAssertEqual(peakAt(0.2), 0.25, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.4), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.5, accuracy: 0.001)
        store.focusWaveform(at: 1.1)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.selectedClip)
        XCTAssertNil(store.waveformGainRange)
        XCTAssertFalse(store.applyWaveformGain(-6))

        // Moving one of two clips must not redirect Delete to its neighbor.
        XCTAssertTrue(au_project_new(48000))
        let source = au_track_add_wave("Takes", 1, 48000)
        let destination = au_track_add_wave("Comp", 1, 44100)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", source, 0, 1, -1, -1, "{}"))
        XCTAssertTrue(au_clip_split_at(source, 0.5))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(source)
        let lane = try XCTUnwrap(store.selectedTrack)
        let right = try XCTUnwrap(lane.clips?.last)
        let moving = right.id
        let left = try XCTUnwrap(lane.clips?.first)
        XCTAssertEqual(lane.previewStart(for: right, requested: 0.15, sameTrack: true), 0.5)
        XCTAssertEqual(lane.previewStart(for: right, requested: 1.25, sameTrack: true), 1.25)
        XCTAssertEqual(lane.trimBounds(for: left).upperBound, 0.5)
        XCTAssertEqual(lane.trimBounds(for: right).lowerBound, 0.5)
        XCTAssertEqual(lane.stretchEnd(for: left, delta: 0.25), 0.5)
        var short = left
        short.end = 0.01
        short.duration = 0.01
        XCTAssertEqual(lane.stretchEnd(for: short, delta: 0.001), 0.011, accuracy: 1e-8)
        store.selectedClipId = left.id
        store.navigateClip(by: 1)
        XCTAssertEqual(store.selectedClipId, moving)
        XCTAssertEqual(store.telemetry.playhead, 0.5)
        store.setSelection(t0: 0.5, t1: 0.9)
        store.navigateTrack(by: 1)
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertNil(store.selectedClip)
        store.navigateTrack(by: -1)
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClipId, moving)
        XCTAssertEqual(store.snapshot.selection.t1, 0.9)
        store.deselectAll()
        let spectrumBefore = store.fetchSpectrogramSlice(trackId: source, clip: nil,
            t0: 0.5, t1: 1, width: 128, height: 64)
        store.moveClip(trackId: source, clipId: moving, newStart: 1, destTrackId: destination)
        let spectrumAfter = store.fetchSpectrogramSlice(trackId: source, clip: nil,
            t0: 0.5, t1: 1, width: 128, height: 64)
        XCTAssertNotEqual(spectrumAfter.revision, spectrumBefore.revision)
        XCTAssertNotEqual(spectrumAfter.pixels, spectrumBefore.pixels)
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertEqual(store.selectedClipId, moving)
        store.undo()
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClipId, moving)
        store.redo()
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertEqual(store.selectedClipId, moving)
        store.deleteSelectionOrSelectedClip(ripple: false)
        XCTAssertEqual(store.snapshot.tracks[0].clips?.count, 1)
        XCTAssertEqual(store.snapshot.tracks[1].clips?.count, 0)
        let remaining = try XCTUnwrap(store.snapshot.tracks[0].clips?.first)
        store.duplicateClip(trackId: source, clipId: remaining.id)
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClip?.start, 0.5)
        XCTAssertNotEqual(store.selectedClipId, remaining.id)
        store.setSelection(t0: 0.1, t1: 0.2)
        store.joinClips(trackId: source)
        XCTAssertEqual(store.selectedTrack?.clips?.count, 2)
        store.joinClips(trackId: source, entireTrack: true)
        XCTAssertEqual(store.selectedTrack?.clips?.count, 1)
        XCTAssertEqual(store.selectedClip?.end, 1)

        try await checkRepairAndStems(store)
        #if arch(arm64)
        if ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] != nil {
            try await checkSixStems(store, root: root, directory: dir)
        }
        #endif
        try checkRestoration(store, in: dir)
        try await checkLocalTools(store, directory: dir)

        // Finder opens use this same process-wide engine. Projects replace the
        // session, then a media open should add one track without changing it.
        XCTAssertTrue(au_project_new(48000))
        store.isEngineReady = true
        store.openFromFinder(URL(fileURLWithPath: file))
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(URL(fileURLWithPath: store.snapshot.path).lastPathComponent, "Session.aup3")
        XCTAssertEqual(store.snapshot.tracks.count, 2)
        let path = store.snapshot.path
        XCTAssertFalse(path.isEmpty)
        store.openFromFinder(input)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.snapshot.path, path)
        XCTAssertEqual(store.snapshot.tracks.count, 3)
    }

    @MainActor
    private func checkSixStems(_ store: StudioStore, root: URL, directory: URL) async throws {
        XCTAssertTrue(au_project_new(44100))
        let file = root.appendingPathComponent("au3/tests/samples/FifeAndDrumsStereo.wav")
        XCTAssertTrue(au_import_file(file.path, -1, 0))
        XCTAssertTrue(store.refreshSnapshot())
        let id = try XCTUnwrap(store.snapshot.tracks.first?.id)
        XCTAssertTrue(au_clip_split_at(id, 13))
        XCTAssertTrue(au_clip_split_at(id, 21.25)) // overlapping inference and a padded tail
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        let clip = try XCTUnwrap(track.clips?.first { $0.start == 13 })
        let source = StemSource(track: track, clip: clip, projectRate: 44100)
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
        func render(_ engine: StemEngine, expected: String) async throws -> StemJob {
            let dir = directory.appendingPathComponent(engine.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let request = try await store.stageStemAudio(source, mode: .six, engine: engine, in: dir)
            try await StemProcess.run(helper, arguments: [dir.path], job: request) { _ in }
            let log = try String(contentsOf: dir.appendingPathComponent("separator.log"), encoding: .utf8)
            XCTAssertTrue(log.contains(expected), "Unexpected six-stem backend")
            return request
        }
        let fast = try await render(.automatic, expected: "MPSGraph")
        let reference = try await render(.original, expected: "original")
        for i in 0..<6 {
            for ch in 0..<2 {
                let a = try fast.mapped(ch, part: i)
                let b = try reference.mapped(ch, part: i)
                var power = 0.0, error = 0.0
                a.withUnsafeBytes { x in
                    b.withUnsafeBytes { y in
                        for (value, target) in zip(x.bindMemory(to: Float.self), y.bindMemory(to: Float.self)) {
                            power += Double(target) * Double(target)
                            error += Double(value - target) * Double(value - target)
                        }
                    }
                }
                XCTAssertGreaterThan(power, 0)
                XCTAssertLessThan(error / power, 0.0001, "Mismatch in part \(i), channel \(ch)")
            }
        }
        let before = store.snapshot.historyIndex
        try store.addSeparatedParts(fast, to: source, muteSource: false)
        XCTAssertEqual(store.snapshot.tracks.dropFirst().map(\.name), ["Vocals", "Drums", "Bass", "Guitar", "Piano", "Other"])
        for added in store.snapshot.tracks.dropFirst() {
            XCTAssertEqual(added.clips?.first?.start, 13)
            XCTAssertEqual(added.clips?.first?.duration, 8.25)
            XCTAssertEqual(added.sampleRate, 44100)
        }
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.historyIndex, before)
    }

    @MainActor
    private func checkRestoration(_ store: StudioStore, in dir: URL) throws {
        XCTAssertTrue(au_project_new(48000))
        var samples = [Float](repeating: 0, count: 48000)
        for i in samples.indices {
            let level = (12000..<24000).contains(i) ? 1.18 : 0.02
            samples[i] = Float(max(-1, min(1, level * sin(2 * .pi * Double(i) * 440 / 48000))))
        }
        samples[36000] = 0.94
        let file = dir.appendingPathComponent("Restoration.raw")
        try samples.withUnsafeBytes { try Data($0).write(to: file) }
        XCTAssertTrue(au_import_raw(file.path, 1, 48000, 32, true, false, 0))
        let other = au_track_add_wave("Other", 1, 44100)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", other, 0, 1, -1, -1, "{}"))
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        store.openRestoration(track: track, clip: try XCTUnwrap(track.clips?.first))
        XCTAssertEqual(store.activeSidebarTab, .restore)
        XCTAssertEqual(store.selectedTrackId, track.id)
        XCTAssertTrue(au_track_set_selected(other, true))
        XCTAssertTrue(store.refreshSnapshot())
        let history = store.snapshot.historyIndex
        let report = try XCTUnwrap(store.scanRestorationRange())
        XCTAssertGreaterThan(report.count, 100)
        XCTAssertEqual(store.snapshot.historyIndex, history)
        let first = try XCTUnwrap(report.regions.first)
        let selection = store.snapshot.selection
        store.inspectClipping(first)
        XCTAssertEqual(store.editorMode, .waveform)
        XCTAssertEqual(store.snapshot.selection, selection)
        XCTAssertEqual(store.telemetry.playhead, (first.t0 + first.t1) / 2, accuracy: 1e-6)

        func peak(_ id: Int64, _ start: Double, _ end: Double) -> Float {
            var values = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(id, 0, start, end, 1, &values))
            return values[1]
        }
        let otherPeak = peak(other, 0.2, 0.55)
        let fix = RestorationEdit.clipFix(threshold: 95, headroom: 9)
        store.setSelection(t0: 2, t1: 3)
        XCTAssertFalse(store.restoreAudio(fix))
        store.setSelection(t0: 0.2, t1: 0.55, f0: 400, f1: 500)
        XCTAssertFalse(store.restoreAudio(fix))
        store.setSelection(t0: 0.2, t1: 0.55)
        XCTAssertTrue(store.restoreAudio(fix), store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        // A rebuilt peak rises above a plain -9 dB attenuation of the flat top.
        XCTAssertGreaterThan(peak(track.id, 0.26, 0.49), 0.37)
        XCTAssertLessThan(peak(track.id, 0.26, 0.49), 1)
        XCTAssertEqual(peak(other, 0.2, 0.55), otherPeak, accuracy: 1e-6)
        XCTAssertEqual(peak(track.id, 0.7, 0.8), 0.94, accuracy: 1e-5)
        XCTAssertEqual(store.scanRestorationRange()?.count, 0)
        store.setSelection(t0: 0.6, t1: 0.95)
        let reference = peak(other, 0.6, 0.95)
        store.repeatLastEffect()
        XCTAssertEqual(store.snapshot.historyIndex, history + 2)
        XCTAssertEqual(peak(other, 0.6, 0.95), reference, accuracy: 1e-6)
        store.undo()
        store.undo()
        XCTAssertEqual(peak(track.id, 0.26, 0.49), 1, accuracy: 1e-6)

        store.setSelection(t0: 0.6, t1: 0.95)
        XCTAssertTrue(store.restoreAudio(.clickRemoval(threshold: 200, width: 20)), store.errorMessage ?? "")
        XCTAssertLessThan(peak(track.id, 0.7, 0.8), 0.1)
        store.undo()
        store.setSelection(t0: 0.75, t1: 0.75 + 1 / 48000)
        XCTAssertFalse(store.restoreAudio(.clickRemoval(threshold: 200, width: 20)))
        XCTAssertTrue(store.restoreAudio(.repair), store.errorMessage ?? "")
        XCTAssertLessThan(peak(track.id, 0.7, 0.8), 0.1)
        store.undo()

        // The other selected track has an incompatible rate. Only the named track
        // should contribute to the noise print or be processed with it.
        store.setSelection(t0: 0, t1: 0.2)
        store.captureNoisePrint(trackID: track.id)
        XCTAssertTrue(store.snapshot.hasNoiseProfile, store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history)
        store.setSelection(t0: 0.55, t1: 1)
        XCTAssertTrue(store.restoreAudio(.noiseReduction(amount: 6, sensitivity: 6, smoothing: 6)),
                      store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        store.undo()
    }

    @MainActor
    private func checkRepairAndStems(_ store: StudioStore) async throws {
        XCTAssertTrue(au_project_new(48000))
        let id = au_track_add_wave("Takes", 1, 48000)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 3, -1, -1, "{}"))
        XCTAssertTrue(au_clip_split_at(id, 1))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(id)
        for count in [0, 1, 128, 129] {
            store.setSelection(t0: 1.25, t1: 1.25 + Double(count) / 48000)
            let range = RepairRange(store.snapshot)
            XCTAssertEqual(range.samples, Double(count))
            XCTAssertEqual(range.canRepair, (1...128).contains(count))
        }
        store.setSelection(t0: 4, t1: 4.001)
        XCTAssertFalse(RepairRange(store.snapshot).canRepair)
        let track = try XCTUnwrap(store.selectedTrack)
        let second = try XCTUnwrap(track.clips?.last)
        store.selectedClipId = track.clips?.first?.id
        store.openStemSplit(track: track, clip: second)
        guard case .splitStems(let source) = store.activeSheet else { return XCTFail("Missing split sheet") }
        store.activeSheet = nil
        XCTAssertFalse(source.muteByDefault)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = try await store.stageStemAudio(source, mode: .vocals, in: dir)
        let left = try job.mapped(0)
        XCTAssertEqual(job.frames, 96000)
        XCTAssertEqual(left, try job.mapped(1))
        XCTAssertGreaterThan(left.withUnsafeBytes { $0.bindMemory(to: Float.self).max() ?? 0 }, 0.2)
        var slice = [Float](repeating: 0, count: 4096)
        var other = slice
        XCTAssertEqual(au_clip_stem_range(id, source.clip.id, 8192, &slice, &other, 4096), 4096)
        XCTAssertEqual(slice.withUnsafeBytes { Data($0) }, left.subdata(in: 32768..<49152))
        XCTAssertEqual(au_clip_stem_range(id, source.clip.id, 95000, &slice, &other, 4096), 0)
        let initialIndex = store.snapshot.historyIndex
        for part in 0...1 {
            for channel in 0...1 { try left.write(to: job.plane(channel, part: part)) }
        }
        let last = job.plane(1, part: 1)
        try Data().write(to: last)
        XCTAssertThrowsError(try store.addSeparatedParts(job, to: source, muteSource: true))
        var invalid = left
        invalid.withUnsafeMutableBytes { $0.storeBytes(of: Float.nan, as: Float.self) }
        try invalid.write(to: last)
        XCTAssertThrowsError(try store.addSeparatedParts(job, to: source, muteSource: true))
        try left.write(to: last)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.historyIndex, initialIndex)
        XCTAssertTrue(source.matches(store.snapshot))

        // Opt in to real inference using previously downloaded test models.
        // Normal CI never downloads weights or requires a Metal device.
        if ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] != nil {
            let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
            try await StemProcess.run(helper, arguments: [job.directory.path], job: job) { _ in }
            let vocal = try job.mapped(0, part: 0)
            let rest = try job.mapped(0, part: 1)
            left.withUnsafeBytes { a in
                vocal.withUnsafeBytes { b in
                    rest.withUnsafeBytes { c in
                        let input = a.bindMemory(to: Float.self)
                        let first = b.bindMemory(to: Float.self)
                        let second = c.bindMemory(to: Float.self)
                        XCTAssertTrue(input.indices.allSatisfy { abs(first[$0] + second[$0] - input[$0]) < 1e-6 })
                    }
                }
            }
        }
        for muteSource in [false, true] {
            // Undo recreates the clip. Reopen the sheet on the restored instance.
            let current = try XCTUnwrap(store.snapshot.tracks.first)
            let target = StemSource(track: current, clip: try XCTUnwrap(current.clips?.last), projectRate: 48000)
            try store.addSeparatedParts(job, to: target, muteSource: muteSource)
            XCTAssertEqual(store.editorMode, .multitrack)
            XCTAssertEqual(store.snapshot.historyIndex, initialIndex + 1)
            XCTAssertEqual(store.snapshot.tracks.map(\.name), ["Takes", "Vocals", "Instrumental"])
            XCTAssertEqual(store.snapshot.tracks.first?.mute, muteSource)
            for added in store.snapshot.tracks.dropFirst() {
                XCTAssertEqual(added.mute, !muteSource)
                XCTAssertEqual(added.clips?.first?.start, 1)
                XCTAssertEqual(added.clips?.first?.duration, 2)
                XCTAssertEqual(added.sampleRate, 48000)
            }
            store.undo()
            XCTAssertEqual(store.snapshot.tracks.count, 1)
            XCTAssertEqual(store.snapshot.tracks.first?.mute, false)
            XCTAssertEqual(store.snapshot.historyIndex, initialIndex)
        }

        // Fail on clip 2, then resume. The successful first clip must not
        // appear twice, and both clips must remain audible under Solo.
        store.toggleSolo(try XCTUnwrap(store.snapshot.tracks.first?.id))
        let current = try XCTUnwrap(store.snapshot.tracks.first)
        XCTAssertEqual(current.solo, true)
        let soloIndex = store.snapshot.historyIndex
        let queue = try XCTUnwrap(current.clips).map { StemSource(track: current, clip: $0, projectRate: 48000) }
        XCTAssertEqual(queue.count, 2)
        store.activeSheet = .splitStems(queue[0])
        defer { store.activeSheet = nil }
        let runner = dir.appendingPathComponent("audio-separator")
        let script = """
        #!/bin/sh
        set -e
        if [ -e "$0.first" ] && [ ! -e "$0.retry" ]; then touch "$0.retry"; exit 1; fi
        touch "$0.first"
        cp "$1" split-0.wav
        """
        try script.write(to: runner, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        let batch = StemBatch()
        do {
            try await batch.run(queue, store: store, sheetID: queue[0].id, mode: .roformer, mute: true, separator: runner)
            XCTFail("Second job should have failed")
        } catch is StemFailure {}
        XCTAssertEqual(batch.completed, 1)
        XCTAssertEqual(batch.fraction, 0.5)
        XCTAssertEqual(store.snapshot.tracks.count, 3)
        XCTAssertEqual(store.snapshot.tracks.first?.solo, false)
        try await batch.run(queue, store: store, sheetID: queue[0].id, mode: .roformer, mute: true, separator: runner)
        XCTAssertEqual(batch.completed, 2)
        XCTAssertEqual(batch.fraction, 1)
        XCTAssertEqual(store.snapshot.tracks.count, 5)
        XCTAssertEqual(store.snapshot.tracks.last?.clips?.first?.start, queue[1].clip.start)
        XCTAssertTrue(store.snapshot.tracks.dropFirst().allSatisfy { $0.solo == true && $0.mute == false })
        XCTAssertEqual(store.snapshot.historyIndex, soloIndex + 2)
        store.activeSheet = nil
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 3)
        XCTAssertTrue(store.snapshot.tracks.dropFirst().allSatisfy { $0.solo == true && $0.mute == false })
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.tracks.first?.solo, true)
        XCTAssertEqual(store.snapshot.tracks.first?.mute, false)
    }
}
