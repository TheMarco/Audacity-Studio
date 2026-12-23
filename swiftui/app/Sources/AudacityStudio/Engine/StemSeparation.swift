import Foundation
import CAudacityEngine
import Demucs

enum StemMix: String, CaseIterable {
    case two = "2 stems", four = "4 stems", six = "6 stems"
    var model: DemucsModel { self == .six ? .sixStem : .fourStem }
    var parts: String {
        switch self {
        case .two: return "Vocals and instrumental"
        case .four: return "Vocals, drums, bass and other instruments"
        case .six: return "Vocals, drums, bass, guitar, piano and other instruments"
        }
    }
}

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

    func matches(_ project: ProjectSnapshot) -> Bool {
        guard let track = project.tracks.first(where: { $0.id == trackID }) else { return false }
        return (track.sampleRate ?? project.sampleRate) == rate && track.clips?.contains(clip) == true
    }
}

struct SeparatedPart {
    let name: String
    let left: [Float]
    let right: [Float]
}

struct StemFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct StemAudio {
    let left: [Float]
    let right: [Float]
    let rate: UInt32

    @MainActor
    static func read(_ source: StemSource, mix: StemMix) throws -> Self {
        let frames = au_clip_stem_audio(source.trackID, source.clip.id, nil, nil, 0)
        guard frames > 0, let rate = UInt32(exactly: source.rate), rate > 0 else {
            throw StemFailure("Choose a clip with audio at a whole-number sample rate.")
        }
        // Demucs materializes planar inputs, outputs and bridge copies. Bound
        // peak memory before allocating for a very long recording.
        let samples = UInt64(frames) * UInt64(mix == .six ? 6 : 4)
        guard samples * 32 < ProcessInfo.processInfo.physicalMemory / 2 else {
            throw StemFailure("This clip is too long to separate in memory. Split it into shorter clips first.")
        }
        var l = [Float](repeating: 0, count: Int(frames))
        var r = [Float](repeating: 0, count: Int(frames))
        guard au_clip_stem_audio(source.trackID, source.clip.id, &l, &r, frames) == frames else {
            throw StemFailure("Studio couldn’t read this clip. Reopen Split Stems and try again.")
        }
        return Self(left: l, right: r, rate: rate)
    }

    func separate(using engine: DemucsEngine, mix: StemMix,
                  progress: @Sendable @escaping (Double) -> Void) async throws -> [SeparatedPart] {
        let result = try await engine.separate(left: left, right: right, sampleRate: rate) { p in
            progress(p.fraction)
        }
        try Task.checkCancellation()
        let order: [StemKind] = mix == .six ? [.vocals, .drums, .bass, .guitar, .piano, .other]
                                           : [.vocals, .drums, .bass, .other]
        let parts = try order.map { kind -> SeparatedPart in
            guard let stem = result.first(where: { $0.kind == kind }),
                  stem.left.count == left.count, stem.right.count == right.count else {
                throw StemFailure("A stem was incomplete. No tracks were added.")
            }
            return SeparatedPart(name: kind.rawValue.capitalized, left: stem.left, right: stem.right)
        }
        guard mix == .two else { return parts }
        // The two parts must sum back to the exact input, including any
        // residual that the model didn't assign to an instrument.
        let vocals = parts[0]
        let backing = SeparatedPart(name: "Instrumental",
                                   left: zip(left, vocals.left).map(-),
                                   right: zip(right, vocals.right).map(-))
        return [vocals, backing]
    }
}

extension StudioStore {
    func openStemSplit(track: TrackModel, clip: ClipModel) {
        guard !telemetry.hasRecordingTake, !hasOpenSheet else { return }
        if telemetry.playing || telemetry.paused { stopTransport() }
        activeSheet = .splitStems(StemSource(track: track, clip: clip, projectRate: snapshot.sampleRate))
    }

    func addSeparatedParts(_ parts: [SeparatedPart], to source: StemSource, muteSource: Bool) throws {
        guard !telemetry.hasRecordingTake, source.matches(snapshot), (2...6).contains(parts.count),
              let frames = Int32(exactly: parts[0].left.count), frames > 0,
              parts.allSatisfy({ $0.left.count == frames && $0.right.count == frames }) else {
            throw StemFailure("The clip or its audio changed. No tracks were added.")
        }
        if telemetry.playing || telemetry.paused { stopTransport() }
        let names = parts.map { $0.name as NSString }
        let planes = parts.flatMap { [$0.left, $0.right] }
        // Nest the buffer lifetimes so the engine can import every channel in
        // one undo step without copying the audio into intermediate WAV files.
        func insert(_ pointers: [UnsafePointer<Float>?]) -> Bool {
            if pointers.count == planes.count {
                return withExtendedLifetime(names) {
                    au_clip_add_stems(source.trackID, source.clip.id, names.map(\.utf8String),
                                      pointers, Int32(parts.count), frames, muteSource)
                }
            }
            return planes[pointers.count].withUnsafeBufferPointer { insert(pointers + [$0.baseAddress]) }
        }
        guard insert([]) else { throw StemFailure("Couldn’t insert the separated tracks. Check free disk space and try again.") }
        switchEditorMode(.multitrack)
        refreshSnapshot(invalidateWaveforms: true)
        if let first = snapshot.tracks.filter(\.isWave).suffix(parts.count).first {
            selectOnlyWaveTrack(first.id)
            revealTrackToken &+= 1
        }
        seek(to: source.clip.start)
        statusMessage = "Added \(parts.count) stems · " + (muteSource ? "Original track muted" : "New tracks muted")
    }
}
