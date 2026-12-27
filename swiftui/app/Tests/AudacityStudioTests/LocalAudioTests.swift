import XCTest
import SwiftUI
import CAudacityEngine
@testable import AudacityStudio

final class LocalAudioTests: XCTestCase {
    func testVisibleNumberIsUsedOrRejectedBeforeRunning() {
        var timing = AudioSettings(.timing, tempo: 120)
        XCTAssertEqual(timing.resolvingInput("96")?.bpm, 96)
        XCTAssertEqual(timing.resolvingInput("96,25", locale: Locale(identifier: "de_DE"))?.bpm, 96.25)
        XCTAssertEqual(timing.resolvingInput(" 120.5 ")?.bpm, 120.5)
        for text in ["", "0", "19.99", "401", "NaN", "2e2", "120bpm", "96.", "96.2.3"] {
            XCTAssertNil(timing.resolvingInput(text), text)
        }
        timing.autoTempo = true
        XCTAssertNotNil(timing.resolvingInput(""))
        timing.autoTempo = false
        timing.anchor = "reference"
        XCTAssertNotNil(timing.resolvingInput(""))
        let workflow = AudioSettings(.workflow, tempo: 120)
        XCTAssertEqual(workflow.resolvingInput("8000")?.port, 8000)
        XCTAssertEqual(workflow.resolvingInput("65535")?.port, 65535)
        for text in ["", "0", "-1", "65536", "8000x", "8,000", "8000.0", "9999999999999999999999"] {
            XCTAssertNil(workflow.resolvingInput(text), text)
        }
    }

    func testWorkflowDestinations() throws {
        var settings = AudioSettings(.workflow, tempo: 120)
        let volume = try String(contentsOf: XCTUnwrap(AudioWorkflowExample.volume.url), encoding: .utf8)
        let split = try String(contentsOf: XCTUnwrap(AudioWorkflowExample.split.url), encoding: .utf8)
        try settings.chooseWorkflow(split)
        XCTAssertEqual(settings.outputCount, 2)
        try settings.chooseWorkflow(volume)
        XCTAssertEqual(settings.outputCount, 1)
        XCTAssertThrowsError(try settings.chooseWorkflow(split.replacingOccurrences(of: "flac", with: "mp3")))
        XCTAssertThrowsError(try settings.chooseWorkflow("{}"))
    }

    func testCatalogAndDefaultModels() throws {
        let all = LocalAudioModel.all
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertEqual(Set(all.map(\.file)).count, all.count)
        for mode in [AudioToolMode.speech, .isolate, .timing, .clarity] {
            let settings = AudioSettings(mode, tempo: 113.5)
            XCTAssertEqual(settings.bpm, 113.5)
            let model = try XCTUnwrap(settings.model)
            XCTAssertGreaterThan(model.bytes, 0)
            XCTAssertEqual(model.sha256.count, 64)
        }
        XCTAssertEqual(all.filter(\.isStem).count, 3)
        XCTAssertNil(AudioSettings(.repair, tempo: 120).model)
        var speech = AudioSettings(.speech, tempo: 120)
        speech.quality = "studio"
        XCTAssertEqual(speech.model?.id, "speechHQ")
        speech.amount = 0
        speech.wind = 0.7
        XCTAssertNil(speech.model)
    }
}

extension EditorTests {
    @MainActor
    func checkLocalTools(_ store: StudioStore, directory: URL) async throws {
        let rate = 48000
        XCTAssertTrue(au_project_new(Double(rate)))
        let input = directory.appendingPathComponent("Close mic.f32")
        var samples = [Float](repeating: 0, count: 4 * rate)
        for i in 1...7 {
            let attack = i * rate / 2 + 1440
            for j in 0..<960 {
                let decay = exp(-Double(j) / 320)
                samples[attack+j] = j == 0 ? 0.8 : Float(0.53 * decay * sin(Double(j)*0.03))
            }
        }
        try samples.withUnsafeBytes { try Data($0).write(to: input) }
        try await checkStretchedSelection(store, input: input, directory: directory)
        XCTAssertTrue(au_project_new(Double(rate)))
        for _ in 0..<2 { XCTAssertTrue(au_import_raw(input.path, 1, Double(rate), 32, true, false, 0)) }
        XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        let clip = try XCTUnwrap(track.clips?.first)
        store.selectOnlyWaveTrack(track.id)
        store.setSelection(t0: 0.25, t1: 3.75)
        store.activeSheet = nil
        store.openAudioTools(.timing, track: track, clip: clip)
        guard case .audioTools(let target) = store.activeSheet else { return XCTFail(store.errorMessage ?? "Missing timing sheet") }
        defer { store.activeSheet = nil }
        let second = try XCTUnwrap(target.others.first)
        XCTAssertEqual(target.focus.offset, 12000)
        XCTAssertEqual(second.frames, 168000)
        XCTAssertEqual(target.focus.frames, target.previewFrames)
        var settings = AudioSettings(.timing, tempo: 120)
        settings.amount = 1
        if let out = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_SHOTS"] {
            try await audioScreens(store, track: track, clip: clip, directory: URL(fileURLWithPath: out))
            store.activeSheet = .audioTools(target)
        }
        guard ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_WORKER"] != nil else { return }
        guard settings.model?.state == .installed else {
            return XCTFail("Set STUDIO_TEST_AUDIO_MODELS to the folder containing the timing model (nmp.onnx).")
        }
        let history = store.snapshot.historyIndex
        let render = try await store.processAudio(target, settings: settings, links: [second.id],
                                                  reference: nil, preview: true) { _, _ in }
        XCTAssertEqual(render.report.moved, 7)
        XCTAssertEqual(render.regions.count, 2)
        XCTAssertEqual(store.snapshot.historyIndex, history)
        let comparison = AudioComparison()
        try await comparison.prepare(target)
        try comparison.compare(render)
        XCTAssertTrue(comparison.hasResult && comparison.useResult)
        XCTAssertEqual(comparison.duration, 3.5, accuracy: 0.001)
        comparison.seek(0.4)
        comparison.select(false)
        XCTAssertEqual(comparison.fraction, 0.4, accuracy: 0.01)
        try store.applyAudio(render, to: target, mode: .timing)
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        for region in [target.focus, second] {
            XCTAssertEqual(try region.read(12000, frames: 1).0[0], 0.8)
            XCTAssertEqual(try region.read(13440, frames: 1).0[0], 0)
        }
        XCTAssertThrowsError(try store.applyAudio(render, to: target, mode: .timing))
        store.activeSheet = nil
        store.undo()
        XCTAssertEqual(store.snapshot.historyIndex, history)
        for t in store.snapshot.tracks {
            let c = try XCTUnwrap(t.clips?.first)
            let region = try XCTUnwrap(AudioRegion(track: t, clip: c, projectRate: Double(rate), from: 0, to: 4))
            XCTAssertEqual(try region.read(25440, frames: 1).0[0], 0.8)
        }
        try await checkPeakRepair(store, directory: directory)
        if let port = ProcessInfo.processInfo.environment["STUDIO_TEST_COMFY_PORT"] {
            try await checkWorkflowParts(store, directory: directory, samples: samples, port: XCTUnwrap(Int(port)))
        }
        if let output = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_SHOTS"],
           let speech = ProcessInfo.processInfo.environment["STUDIO_TEST_SPEECH_PCM"] {
            XCTAssertTrue(au_project_new(Double(rate)))
            XCTAssertTrue(au_import_raw(speech, 1, Double(rate), 32, true, false, 0))
            XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
            let interview = try XCTUnwrap(store.snapshot.tracks.first)
            store.selectOnlyWaveTrack(interview.id)
            store.setSelection(t0: 0, t1: 0)
            let clip = try XCTUnwrap(interview.clips?.first)
            try await audioScreens(store, track: interview, clip: clip, directory: URL(fileURLWithPath: output),
                                   modes: [.speech])
        }
    }

    @MainActor
    private func checkStretchedSelection(_ store: StudioStore, input: URL, directory: URL) async throws {
        XCTAssertTrue(au_import_raw(input.path, 1, 48000, 32, true, false, 0))
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        let clip = try XCTUnwrap(track.clips?.first)
        XCTAssertTrue(au_clip_set_stretch_ratio(track.id, clip.id, 1.25))
        XCTAssertTrue(store.refreshSnapshot())
        let updated = try XCTUnwrap(store.snapshot.tracks.first)
        let source = try XCTUnwrap(updated.clips?.first)
        let part = try XCTUnwrap(AudioRegion(track: updated, clip: source, projectRate: 48000, from: 2.25, to: 4.5))
        let url = directory.appendingPathComponent("Stretched.f32")
        // An interrupted warm-up must not write any preroll into the output.
        do {
            try await part.stage(url, frames: part.frames, includingEnvelope: false) { _ in throw CancellationError() }
            XCTFail("Expected cancelled read")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
        try await part.stage(url, frames: part.frames, includingEnvelope: false) { _ in }
        let all = try XCTUnwrap(AudioRegion(track: updated, clip: source, projectRate: 48000, from: 0, to: source.end))
        let full = try all.read(0, frames: all.frames).0
        let expected = full[part.offset..<(part.offset + part.frames)].withUnsafeBytes { Data($0) }
        XCTAssertEqual(try Data(contentsOf: url), expected + expected)
    }

    @MainActor
    private func checkPeakRepair(_ store: StudioStore, directory: URL) async throws {
        let file = directory.appendingPathComponent("Clipped.f32")
        var samples = [Float](repeating: 0.125, count: 48000)
        samples[23994..<24006] = [0.2, 0.5, 0.7, 0.92, 0.97, 0.97, 0.97, 0.97, 0.92, 0.7, 0.5, 0.2]
        try samples.withUnsafeBytes { try Data($0).write(to: file) }
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_import_raw(file.path, 1, 48000, 32, true, false, 0))
        XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        store.selectOnlyWaveTrack(track.id)
        store.setSelection(t0: 0.25, t1: 0.75)
        let target = try AudioToolTarget(store: store, mode: .repair, track: track, clip: XCTUnwrap(track.clips?.first))
        store.activeSheet = .audioTools(target)
        defer { store.activeSheet = nil }
        let render = try await store.processAudio(target, settings: AudioSettings(.repair, tempo: 120),
                                                  links: [], reference: nil, preview: true) { _, _ in }
        XCTAssertEqual(render.report.repaired, 1)
        XCTAssertTrue(render.report.exceedsFullScale)
        XCTAssertTrue(render.report.summary.contains("dBFS"))
        try store.applyAudio(render, to: target, mode: .repair)
        let edited = try XCTUnwrap(store.snapshot.tracks.first)
        let region = try XCTUnwrap(AudioRegion(track: edited, clip: XCTUnwrap(edited.clips?.first),
                                              projectRate: 48000, from: 0, to: 1))
        let result = try region.read(0, frames: samples.count).0
        XCTAssertGreaterThan(result[24000], 1)
        XCTAssertTrue(result[..<23998].elementsEqual(samples[..<23998]))
        XCTAssertTrue(result[24002...].elementsEqual(samples[24002...]))
    }

    @MainActor
    private func checkWorkflowParts(_ store: StudioStore, directory: URL, samples: [Float], port: Int) async throws {
        let json = try XCTUnwrap(AudioWorkflowExample.split.url)
        var settings = AudioSettings(.workflow, tempo: 120)
        try settings.chooseWorkflow(String(contentsOf: json, encoding: .utf8))
        settings.port = port
        let input = directory.appendingPathComponent("Stereo.f32")
        let stereo = samples.flatMap { [$0, -0.5 * $0] }
        try stereo.withUnsafeBytes { try Data($0).write(to: input) }
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_import_raw(input.path, 2, 48000, 32, true, false, 0))
        XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        store.selectOnlyWaveTrack(track.id)
        store.setSelection(t0: 0.25, t1: 2.25)
        store.openAudioTools(.workflow, track: track, clip: try XCTUnwrap(track.clips?.first))
        guard case .audioTools(let target) = store.activeSheet else { return XCTFail("Missing workflow sheet") }
        defer { store.activeSheet = nil }
        let history = store.snapshot.historyIndex
        let render = try await store.processAudio(target, settings: settings, links: [], reference: nil, preview: true) { _, _ in }
        XCTAssertEqual(render.report.stemNames, ["Left channel", "Right channel"])
        XCTAssertEqual(render.report.stemChannels, [1, 1])
        let comparison = AudioComparison()
        try await comparison.prepare(target, includingEnvelope: true)
        try comparison.compare(render)
        comparison.seek(0.4)
        try comparison.compare(render, part: 1)
        XCTAssertEqual(comparison.fraction, 0.4, accuracy: 0.01)
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_SHOTS"] {
            let view = AudioToolsSheet(store: store, target: target, stereoExample: settings, rendered: render, sound: comparison)
            try await saveAudioScreen(view, "mac-workflow-parts", URL(fileURLWithPath: path))
        }
        #endif
        XCTAssertEqual(store.snapshot.historyIndex, history)
        try store.applyAudio(render, to: target, mode: .workflow)
        store.activeSheet = nil
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        XCTAssertEqual(store.snapshot.tracks.count, 3)
        for (i, part) in store.snapshot.tracks.dropFirst().enumerated() {
            XCTAssertEqual(part.mute, true)
            XCTAssertEqual(part.channels, 1)
            let clip = try XCTUnwrap(part.clips?.first)
            XCTAssertEqual(clip.start, 0.25, accuracy: 1e-6)
            let region = try XCTUnwrap(AudioRegion(track: part, clip: clip, projectRate: 48000, from: 0.25, to: 2.25))
            XCTAssertEqual(try region.read(13440, frames: 1).0[0], i == 0 ? 0.8 : -0.4, accuracy: 0.00004)
        }
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.historyIndex, history)
    }

    @MainActor
    private func saveAudioScreen<V: View>(_ view: V, _ name: String, _ directory: URL) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(450))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"))
    }

    @MainActor
    private func audioScreens(_ store: StudioStore, track: TrackModel, clip: ClipModel, directory: URL,
                              modes: [AudioToolMode] = AudioToolMode.allCases) async throws {
        for mode in modes {
            let target = try AudioToolTarget(store: store, mode: mode, track: track, clip: clip)
            store.activeSheet = .audioTools(target)
            try await saveAudioScreen(AudioToolsSheet(store: store, target: target), "mac-" + mode.rawValue, directory)
        }
        if modes.count > 1 {
            try await saveAudioScreen(AudioModelManager {}, "mac-models", directory)
            store.activeSheet = .exportAudio
            try await saveAudioScreen(ExportStudioSheetView(store: store), "mac-export", directory)
        }
    }
}
