import Foundation
import CAudacityEngine
import StemKit

enum AudioToolMode: String, CaseIterable, Codable, Identifiable {
    case speech, isolate, clarity, repair, timing, workflow
    var id: String { rawValue }
    var name: String {
        switch self {
        case .speech: return "Speech Cleanup"
        case .isolate: return "Voice Isolation"
        case .clarity: return "Speech Detail"
        case .repair: return "Rebuild Peaks"
        case .timing: return "Neural Quantize"
        case .workflow: return "ComfyUI"
        }
    }
    var icon: String {
        switch self {
        case .speech: return "waveform.badge.minus"
        case .isolate: return "person.wave.2"
        case .clarity: return "sparkles"
        case .repair: return "waveform.path"
        case .timing: return "metronome"
        case .workflow: return "point.3.connected.trianglepath.dotted"
        }
    }
    var detail: String {
        switch self {
        case .speech: return "Reduce background noise, room reflections and wind. No noise print needed."
        case .isolate: return "Bring the main speaker forward over music, noise and other voices. Best on full-band recordings."
        case .clarity: return "Estimate missing high frequencies in phone recordings. Listen for changes to consonants and breath."
        case .repair: return "Rebuild short, flattened peaks while keeping the rest of the recording at its original level."
        case .timing: return "Move played notes and drum hits toward the beat while preserving pitch and duration."
        case .workflow: return "Use one audio output to edit the clip, or return separate parts as new tracks."
        }
    }
}

enum AudioWorkflowExample: String, CaseIterable {
    case volume = "comfyui-volume-test"
    case split = "comfyui-split-channels"

    var title: String { self == .volume ? "Volume −6 dB" : "Split left and right" }

    var url: URL? {
        if let url = Bundle.main.url(forResource: rawValue, withExtension: "json") { return url }
        #if DEBUG
        let root = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return root.appendingPathComponent("website/assets/restore/\(rawValue).json")
        #else
        return nil
        #endif
    }
}

struct AudioSettings: Equatable, Encodable {
    var tool: AudioToolMode
    var quality = "fast"
    var amount = 0.85
    var room = 0.0
    var wind = 0.0
    var threshold = 0.95
    var bpm = 120.0
    var autoTempo = false
    var anchor = "project"
    var division = 8
    var swing = 50.0
    var window = 70.0
    var sensitivity = 0.5
    var port = 8188
    var workflow: String?
    var outputCount = 1

    mutating func chooseWorkflow(_ text: String) throws {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let nodes = (root["prompt"] ?? root) as? [String: [String: Any]],
              nodes.values.filter({ $0["class_type"] as? String == "LoadAudio" }).count == 1 else {
            throw StemFailure("Choose a ComfyUI API JSON file with one Load Audio node.")
        }
        let outputs = nodes.values.filter { ["SaveAudio", "SaveAudioAdvanced"].contains($0["class_type"] as? String ?? "") }
        guard (1...12).contains(outputs.count) else { throw StemFailure("Use 1–12 Save Audio nodes in the workflow.") }
        for sink in outputs where sink["class_type"] as? String == "SaveAudioAdvanced" {
            guard (sink["inputs"] as? [String: Any])?["format"] as? String == "flac" else {
                throw StemFailure("Set every Save Audio (Advanced) node to FLAC.")
            }
        }
        workflow = text
        outputCount = outputs.count
        if outputCount > 1 { amount = 1 }
    }

    init(_ tool: AudioToolMode, tempo: Double) {
        self.tool = tool
        bpm = min(400, max(20, tempo))
        if tool == .timing { amount = 0.75 }
        if tool == .repair || tool == .workflow || tool == .isolate { amount = 1 }
    }

    /// Parse the entire visible field, including edits that have not lost focus.
    /// A formatted numeric binding can keep the previous value on failed input.
    func resolvingInput(_ text: String?, locale: Locale = .current) -> AudioSettings? {
        guard let text else { return self }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = self
        switch tool {
        case .timing where anchor != "reference":
            let number = value.replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
            guard number.last?.isNumber == true,
                  number.allSatisfy({ $0.isNumber || $0 == "." }),
                  let tempo = Double(number), (20...400).contains(tempo) else {
                return autoTempo ? self : nil
            }
            request.bpm = tempo
        case .workflow:
            guard value.allSatisfy(\.isNumber), let port = Int(value), (1...65535).contains(port) else { return nil }
            request.port = port
        default: break
        }
        return request
    }

    var model: LocalAudioModel? {
        if tool == .speech && amount == 0 { return nil }
        return LocalAudioModel.named(tool == .speech && quality == "studio" ? "speechHQ" : tool.rawValue)
    }
}

struct AudioRegion: Identifiable {
    var id: Int64 { source.trackID }
    let source: StemSource
    let offset: Int
    let frames: Int
    let channels: Int
    let total: Int

    var rate: Int { Int(source.rate) }
    var start: Double { source.clip.start + Double(offset) / source.rate }
    var end: Double { start + Double(frames) / source.rate }

    init?(track: TrackModel, clip: ClipModel, projectRate: Double, from: Double, to: Double) {
        let source = StemSource(track: track, clip: clip, projectRate: projectRate)
        guard let rate = Int(exactly: source.rate), (8000...192000).contains(rate),
              let channels = track.channels, (1...2).contains(channels),
              let first = Int32(exactly: ((from-clip.start)*source.rate).rounded()),
              let last = Int32(exactly: ((to-clip.start)*source.rate).rounded()) else { return nil }
        let total = au_clip_stem_audio(source.trackID, clip.id, nil, nil, 0)
        guard first >= 0, last > first, last <= total else { return nil }
        self.source = source
        self.channels = channels
        self.offset = Int(first)
        self.frames = Int(last-first)
        self.total = Int(total)
    }

    func read(_ first: Int, frames count: Int, includingEnvelope: Bool = false) throws -> ([Float], [Float]) {
        var left = [Float](repeating: 0, count: count)
        var right = left
        let readRange = includingEnvelope ? au_clip_stem_range : au_clip_edit_range
        guard readRange(id, source.clip.id, Int32(offset + first), &left, &right, Int32(count)) == count else {
            throw StemFailure("The clip changed or couldn’t be read. Reopen the audio tool.")
        }
        return (left, right)
    }

    /// A pitch shifter needs the preceding samples as well. Warm it up in
    /// cancellable steps without writing the prefix into the user's selection.
    @MainActor func readBlocks(frames: Int, includingEnvelope: Bool,
                               progress: (Double) throws -> Void = { _ in },
                               consume: (Int, [Float], [Float]) throws -> Void) async throws {
        let prefix = source.needsStretching ? offset : 0
        var first = -prefix
        while first < frames {
            try Task.checkCancellation()
            let count = min(source.readBlockSize, first < 0 ? -first : frames-first)
            let (left, right) = try read(first, frames: count, includingEnvelope: first >= 0 && includingEnvelope)
            if first >= 0 { try consume(first, left, right) }
            first += count
            try progress(Double(prefix + first) / Double(prefix + frames))
            await Task.yield()
        }
        try Task.checkCancellation()
    }

    @MainActor func stage(_ file: URL, frames: Int, includingEnvelope: Bool, progress: (Double) throws -> Void) async throws {
        try Data().write(to: file)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try await readBlocks(frames: frames, includingEnvelope: includingEnvelope, progress: progress) { first, left, right in
            try output.seek(toOffset: UInt64(first * 4))
            try left.withUnsafeBytes { try output.write(contentsOf: $0) }
            try output.seek(toOffset: UInt64((frames + first) * 4))
            try right.withUnsafeBytes { try output.write(contentsOf: $0) }
        }
        try output.synchronize()
    }
}

struct AudioToolTarget: Identifiable {
    let id = UUID()
    let mode: AudioToolMode
    let focus: AudioRegion
    let others: [AudioRegion]
    let history: Int
    let generation: Int
    var selection: Bool { focus.offset != 0 || focus.frames < focus.total }
    var previewFrames: Int { min(focus.frames, 12 * focus.rate) }

    @MainActor
    init(store: StudioStore, mode: AudioToolMode, track: TrackModel, clip: ClipModel) throws {
        self.mode = mode
        let snapshot = store.snapshot
        let selection = snapshot.selection
        history = snapshot.historyIndex
        generation = store.waveformCacheGeneration
        let useSelection = store.selectedTrackId == track.id && selection.hasTimeRange
        if useSelection && selection.hasSpectralRange {
            throw StemFailure("Select a time range without a frequency band, or use Spectral Repair.")
        }
        let start = useSelection ? selection.t0 : clip.start
        let end = useSelection ? selection.t1 : clip.end
        guard let region = AudioRegion(track: track, clip: clip, projectRate: snapshot.sampleRate, from: start, to: end) else {
            throw StemFailure("Select audio inside one clip at 8–192 kHz, or clear the time selection to process the clip.")
        }
        focus = region
        others = snapshot.tracks.compactMap { candidate in
            guard candidate.isWave, candidate.id != track.id,
                  (candidate.sampleRate ?? snapshot.sampleRate) == region.source.rate,
                  let other = candidate.clips?.first(where: { $0.start <= start + 0.5 / region.source.rate &&
                                                               $0.end >= end - 0.5 / region.source.rate }),
                  let peer = AudioRegion(track: candidate, clip: other, projectRate: snapshot.sampleRate, from: start, to: end),
                  peer.frames == region.frames else { return nil }
            return peer
        }
    }
}

struct AudioReport: Decodable, Sendable {
    let frames: Int
    let rate: Int
    let changed: Bool
    let attacks: Int?
    let moved: Int?
    let notes: Int?
    let maxShift: Double?
    let tempo: Double?
    let bpm: Double?
    let markers: [[Int]]?
    let repaired: Int?
    let learned: Int?
    let peakDBFS: Double?
    let stemNames: [String]?
    let stemChannels: [Int32]?

    var exceedsFullScale: Bool { (peakDBFS ?? 0) > 0 }

    var summary: String {
        if let stemNames { return "\(stemNames.count) tracks ready · Listen to each part before adding them" }
        if let moved, let attacks {
            let grid = bpm.map { String(format: "%.1f BPM", $0) } ?? "Reference track"
            return "\(moved) of \(attacks) attacks moved · \(Int((maxShift ?? 0).rounded())) ms max · \(grid)"
        }
        if let repaired {
            let count = "\(repaired) channel peaks · \(learned ?? 0) learned"
            if let peakDBFS, exceedsFullScale {
                return count + String(format: " · Peak %+.2f dBFS · Lower gain before export", peakDBFS)
            }
            return count
        }
        return changed ? "Preview ready · Compare original and result" : "No change detected"
    }
}

struct AudioRender {
    let files: AudioWorker
    let regions: [AudioRegion]
    let report: AudioReport

    func samples(_ index: Int) throws -> Data {
        let data = try Data(contentsOf: files.audio(index, processed: true), options: .alwaysMapped)
        guard data.count == report.frames * 8 else { throw StemFailure("Incomplete audio. No changes were applied.") }
        return data
    }

    private func addTracks(to region: AudioRegion, names: [String], muteSource: Bool) throws {
        guard (2...12).contains(names.count), let channels = report.stemChannels,
              channels.count == names.count, channels.allSatisfy({ $0 == 1 || $0 == 2 }),
              regions.count == 1 else { throw StemFailure("Incomplete workflow outputs. No tracks were added.") }
        let files = try names.indices.map(samples)
        let titles = names.map { $0 as NSString }
        func add(_ pointers: [UnsafePointer<Float>?]) -> Bool {
            let index = pointers.count / 2
            if index == files.count {
                return withExtendedLifetime(titles) {
                    au_clip_add_stems_in_range(region.id, region.source.clip.id, region.source.clip.version,
                                               Int32(region.offset), titles.map(\.utf8String), channels, pointers,
                                               Int32(names.count), Int32(report.frames), muteSource)
                }
            }
            return files[index].withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                let left = base.assumingMemoryBound(to: Float.self)
                return add(pointers + [left, left.advanced(by: report.frames)])
            }
        }
        guard add([]) else {
            throw StemFailure("Couldn’t add the workflow tracks. Check the source clip and available disk space.")
        }
    }

    func commit(title: String, muteSource: Bool = false) throws {
        guard !regions.isEmpty, report.changed, regions.allSatisfy({ $0.frames == report.frames && $0.rate == report.rate }) else {
            throw StemFailure("This preview doesn’t cover the entire edit. Process the full selection first.")
        }
        if let names = report.stemNames { return try addTracks(to: regions[0], names: names, muteSource: muteSource) }
        let planes = try regions.indices.map(samples)
        func insert(_ edits: [AUClipEdit]) -> Bool {
            let i = edits.count
            if i == regions.count { return au_apply_clip_edits(edits, Int32(edits.count), title) }
            let region = regions[i]
            return planes[i].withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                let left = base.assumingMemoryBound(to: Float.self)
                let edit = AUClipEdit(track_id: region.id, clip_id: region.source.clip.id, version: region.source.clip.version,
                                      offset: Int32(region.offset), frames: Int32(report.frames),
                                      left: left, right: left.advanced(by: report.frames))
                return insert(edits + [edit])
            }
        }
        guard insert([]) else {
            throw StemFailure("Couldn’t apply the edit. Check that the clips are unchanged and there’s enough disk space.")
        }
    }
}

extension StudioStore {
    func openAudioTools(_ mode: AudioToolMode, track: TrackModel? = nil, clip: ClipModel? = nil) {
        guard !telemetry.hasRecordingTake, !hasOpenSheet else { return }
        guard let track = track ?? selectedTrack, track.isWave, let clips = track.clips, !clips.isEmpty else {
            errorMessage = "Select an audio clip to use \(mode.name)."
            return
        }
        let range = snapshot.selection
        let target = clip ?? (range.hasTimeRange ? clips.first { $0.start <= range.t0 && $0.end >= range.t1 } :
                        clips.first { $0.id == selectedClipId } ?? (clips.count == 1 ? clips.first : nil))
        guard let target else {
            errorMessage = "Click a clip or select a passage inside one clip to use \(mode.name)."
            return
        }
        if telemetry.playing || telemetry.paused { stopTransport() }
        do { activeSheet = .audioTools(try AudioToolTarget(store: self, mode: mode, track: track, clip: target)) }
        catch { errorMessage = error.localizedDescription }
    }

    func validateAudioTarget(_ target: AudioToolTarget, inputs: [AudioRegion]) throws {
        try Task.checkCancellation()
        guard case .audioTools(let active) = activeSheet, active.id == target.id,
              !telemetry.hasRecordingTake, snapshot.historyIndex == target.history,
              waveformCacheGeneration == target.generation,
              inputs.allSatisfy({ $0.source.matches(snapshot) }) else {
            throw StemFailure("The session changed. Close and reopen this tool before applying.")
        }
    }

    func processAudio(_ target: AudioToolTarget, settings: AudioSettings, links: Set<Int64>, reference: Int64?,
                      preview: Bool, progress: @escaping AudioWorker.Progress) async throws -> AudioRender {
        var regions = [target.focus]
        if settings.tool == .timing {
            regions += target.others.filter { links.contains($0.id) && ($0.id != reference || settings.anchor != "reference") }
        }
        var inputs = regions
        if settings.tool == .timing && settings.anchor == "reference" {
            guard let peer = target.others.first(where: { $0.id == reference }) else {
                throw StemFailure("Choose an overlapping reference track at the same sample rate.")
            }
            inputs.append(peer)
        }
        guard regions.count <= 16 else { throw StemFailure("Link up to 16 tracks in one timing edit.") }
        try validateAudioTarget(target, inputs: inputs)
        let frames = preview ? target.previewFrames : target.focus.frames
        let files = try AudioWorker()
        let splitting = settings.tool == .workflow && settings.outputCount > 1
        let outputCount = splitting ? settings.outputCount : regions.count
        if settings.tool == .workflow && (frames > min(600 * target.focus.rate, 28_800_000)
            || frames * outputCount > 144_000_000) {
            throw StemFailure("Choose a shorter range for this many ComfyUI tracks.")
        }
        let estimate = Int64(frames) * 8 * Int64(inputs.count + outputCount * 2)
        if let free = try files.directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < estimate + (128 << 20) {
            throw StemFailure("Free more disk space or choose a shorter passage.")
        }
        for (i, region) in inputs.enumerated() {
            try await region.stage(files.audio(i, processed: false), frames: frames, includingEnvelope: splitting) { fraction in
                try self.validateAudioTarget(target, inputs: inputs)
                progress("Reading clip audio", (Double(i) + fraction) / Double(inputs.count))
            }
        }
        try validateAudioTarget(target, inputs: inputs)
        guard var request = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] else {
            throw StemFailure("Cannot save the audio tool settings.")
        }
        request["frames"] = frames
        request["rate"] = target.focus.rate
        request["channels"] = inputs.map(\.channels)
        request["planar"] = true
        request["start"] = target.focus.start
        request["fadeIn"] = regions.contains { $0.offset > 0 }
        request["fadeOut"] = regions.contains { $0.offset + frames < $0.total }
        progress("Starting \(settings.tool.name)", 0)
        try await files.run(JSONSerialization.data(withJSONObject: request),
                            cache: settings.model?.directory ?? files.directory, progress: progress)
        try validateAudioTarget(target, inputs: inputs)
        let report = try JSONDecoder().decode(AudioReport.self, from: Data(contentsOf: files.directory.appendingPathComponent("result.json")))
        guard report.frames == frames, report.rate == target.focus.rate else { throw StemFailure("The result has the wrong length or sample rate.") }
        guard (report.stemNames?.count ?? 0) == (splitting ? outputCount : 0) else {
            throw StemFailure("Incomplete workflow outputs. No tracks were added.")
        }
        return AudioRender(files: files, regions: regions, report: report)
    }

    func applyAudio(_ result: AudioRender, to target: AudioToolTarget, mode: AudioToolMode, muteSource: Bool = false) throws {
        try validateAudioTarget(target, inputs: result.regions)
        if telemetry.playing || telemetry.paused { stopTransport() }
        try result.commit(title: mode.name, muteSource: muteSource)
        if let names = result.report.stemNames {
            showSeparatedParts(count: names.count, at: target.focus.start, muteSource: muteSource)
            return
        }
        refreshSnapshot(invalidateWaveforms: true)
        statusMessage = "\(mode.name) applied · " + (mode == .timing || mode == .repair ? result.report.summary : "Undo to restore")
    }
}
