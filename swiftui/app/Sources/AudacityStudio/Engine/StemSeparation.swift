import Foundation
import CAudacityEngine
import StemKit

struct StemSource: Identifiable {
    let id = UUID()
    let trackID: Int64
    let clip: ClipModel
    let rate: Double
    let trackName: String
    let muteByDefault: Bool

    init(track: TrackModel, clip: ClipModel, projectRate: Double) {
        self.clip = clip
        trackID = track.id
        trackName = track.name
        rate = track.sampleRate ?? projectRate
        muteByDefault = track.clips?.count == 1 && track.mute != true
    }

    var title: String { clip.name.isEmpty ? trackName : clip.name }
    var needsStretching: Bool { clip.centShift != 0 || clip.stretchRatio != 1 }
    var readBlockSize: Int { needsStretching ? 32768 : 131072 }

    func matches(_ project: ProjectSnapshot) -> Bool {
        guard let track = project.tracks.first(where: { $0.id == trackID }) else { return false }
        return (track.sampleRate ?? project.sampleRate) == rate && track.clips?.contains(clip) == true
    }
}

extension StudioStore {
    func openStemSplit(track: TrackModel, clip: ClipModel) {
        guard !telemetry.hasRecordingTake, !hasOpenSheet else { return }
        if telemetry.playing || telemetry.paused { stopTransport() }
        activeSheet = .splitStems(StemSource(track: track, clip: clip, projectRate: snapshot.sampleRate))
    }

    func stageStemAudio(_ source: StemSource, mode: StemMode, engine: StemEngine = .automatic,
                        in directory: URL) async throws -> StemJob {
        let frames = au_clip_stem_audio(source.trackID, source.clip.id, nil, nil, 0)
        guard frames > 0, let rate = UInt32(exactly: source.rate), rate > 0 else {
            throw StemFailure("Choose a clip with audio at a whole-number sample rate.")
        }
        // Allow for the input, outputs, optional intermediate WAVs and AU3 blocks.
        let required = Int64(frames) * 8 * Int64(1 + mode.names.count * (mode.specialist ? 3 : 2))
        if let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < required + 256 * 1024 * 1024 {
            throw StemFailure("There isn’t enough temporary disk space. Free up space or shorten the clip.")
        }
        let job = StemJob(mode: mode, frames: Int(frames), rate: rate, directory: directory, engine: engine)
        let left = try job.writer(0)
        let right = try job.writer(1)
        defer { try? left.close(); try? right.close() }
        let block = min(job.frames, source.readBlockSize)
        var l = [Float](repeating: 0, count: block)
        var r = l
        for offset in stride(from: 0, to: job.frames, by: block) {
            try Task.checkCancellation()
            let count = min(job.frames - offset, block)
            guard !telemetry.hasRecordingTake, source.matches(snapshot),
                  au_clip_stem_range(source.trackID, source.clip.id, Int32(offset), &l, &r, Int32(count)) == count else {
                throw StemFailure("The clip changed or couldn’t be read. Reopen Split Stems and try again.")
            }
            try l.withUnsafeBytes { try left.write(contentsOf: $0.prefix(count * 4)) }
            try r.withUnsafeBytes { try right.write(contentsOf: $0.prefix(count * 4)) }
            await Task.yield()
        }
        try left.close()
        try right.close()
        try JSONEncoder().encode(job).write(to: job.request)
        return job
    }

    func addSeparatedParts(_ job: StemJob, to source: StemSource, muteSource: Bool,
                           previouslySoloed: Bool = false, prefix: String = "") throws {
        try Task.checkCancellation()
        let names = job.mode.names.map { (prefix + $0) as NSString }
        guard !telemetry.hasRecordingTake, source.matches(snapshot), Double(job.rate) == source.rate,
              let frames = Int32(exactly: job.frames), frames > 0 else {
            throw StemFailure("The clip or its audio changed. No tracks were added for this clip.")
        }
        if telemetry.playing || telemetry.paused { stopTransport() }
        // Only map completed, closed output files. AU3 reads each plane while
        // building detached tracks, then adds the complete set in one Undo.
        let planes = try names.indices.flatMap { part in
            try [job.mapped(0, part: part), job.mapped(1, part: part)]
        }
        func insert(_ pointers: [UnsafePointer<Float>?]) -> Bool {
            if pointers.count == planes.count {
                return withExtendedLifetime(names) {
                    au_clip_add_queued_stems(source.trackID, source.clip.id, names.map(\.utf8String),
                                             pointers, Int32(names.count), frames, muteSource, previouslySoloed)
                }
            }
            return planes[pointers.count].withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress, Int(bitPattern: base).isMultiple(of: MemoryLayout<Float>.alignment) else { return false }
                return insert(pointers + [base.assumingMemoryBound(to: Float.self)])
            }
        }
        guard insert([]) else {
            throw StemFailure("Couldn’t insert the separated tracks. Check free disk space and try again.")
        }
        showSeparatedParts(count: names.count, at: source.clip.start, muteSource: muteSource)
    }

    func showSeparatedParts(count: Int, at start: Double, muteSource: Bool) {
        switchEditorMode(.multitrack)
        refreshSnapshot(invalidateWaveforms: true)
        if let first = snapshot.tracks.filter(\.isWave).suffix(count).first {
            selectOnlyWaveTrack(first.id)
            revealTrackToken &+= 1
        }
        seek(to: start)
        statusMessage = "Added \(count) stems · " + (muteSource ? "Original track muted" : "New tracks muted")
    }
}
