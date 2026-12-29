import Foundation
import CAudacityEngine
import StemKit

enum RepairKind: String, CaseIterable, Codable {
    case clip, click, mouth, ess, pop, breath, match
    var title: String {
        switch self {
        case .clip: "Clipped peak"
        case .click: "Click"
        case .mouth: "Mouth click"
        case .ess: "Sibilance"
        case .pop: "Plosive"
        case .breath: "Breath"
        case .match: "Similar noise"
        }
    }
}

struct RepairEvent: Codable {
    var first, end: Int
    let channel: Int
    let kind: RepairKind
    let confidence: Double
    func shifted(_ frames: Int) -> Self {
        var copy = self
        copy.first += frames
        copy.end += frames
        return copy
    }
}

struct RepairRow: Identifiable {
    let id = UUID()
    let region: AudioRegion
    let event: RepairEvent
    var start: Double { region.start + Double(event.first) / Double(region.rate) }
    var end: Double { region.start + Double(event.end) / Double(region.rate) }
    var channel: String { region.channels == 1 ? "Mono" : event.channel == 0 ? "Left" : "Right" }
    var cue: TimelineCue {
        TimelineCue(title: "\(event.kind.title) · \(channel)", start: start, end: end, kind: 4)
    }
}

struct RepairJob: Encodable, Sendable {
    let action: String
    let frames, rate, channels: Int
    var exampleFrames: Int = 0
    var sensitivity = 0.5
    var edits = [RepairEvent]()
    var preserve = [RepairEvent]()
    var strength = 0.75
    var operation: String?
    var strokes: [SpectralStroke]?
    var feather: Double?
    var gain: Double?
    var channel: Int32?

    var bpm, target, duration, intro, outro: Double?

    struct Join: Decodable, Sendable { let seam, score: Double }
    struct Response: Decodable, Sendable {
        var joins: [Join]?
        var inTime: Bool?
        var events: [RepairEvent]?
        var changed: Int?
        var truncated: Bool?
        var error: String?
    }
    func run(_ pcm: inout [Float]) throws -> Response {
        let json = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        let count = pcm.count
        guard let n = Int32(exactly: count), let text = au_audio_review(json, &pcm, n) else {
            throw StemFailure("Unable to review these samples.")
        }
        defer { au_engine_free_string(text) }
        let report = try JSONDecoder().decode(Response.self, from: Data(String(cString: text).utf8))
        if let error = report.error { throw StemFailure(error) }
        return report
    }
}

struct ClipPatch {
    let region: AudioRegion
    let first: Int
    let data: NSData
    init(_ region: AudioRegion, first: Int, samples: [Float]) {
        self.region = region
        self.first = first
        data = samples.withUnsafeBytes { NSData(bytes: $0.baseAddress, length: $0.count) }
    }
    static func apply(_ patches: [ClipPatch], title: String) throws {
        guard !patches.isEmpty else { throw StemFailure("No samples changed. Check the selection, ignored sounds and strength.") }
        guard patches.count <= 512 else { throw StemFailure("Apply fewer groups of repairs at once.") }
        let changes = patches.map { p -> AUClipEdit in
            let n = p.data.length / (4*p.region.channels)
            let l = p.data.bytes.assumingMemoryBound(to: Float.self)
            let c = p.region.source.clip
            return AUClipEdit(track_id: p.region.id,clip_id: c.id,version: c.version,
                              offset: Int32(p.first + p.region.offset),frames: Int32(n),
                              left: l,right: p.region.channels == 2 ? l + n : l)
        }
        guard withExtendedLifetime(patches, { au_apply_clip_edits(changes, Int32(changes.count), title) }) else {
            throw StemFailure("The clip changed or the edit couldn’t be saved. Scan again.")
        }
    }
}

@MainActor
enum RepairReview {
    static func samples(_ region: AudioRegion, _ bounds: Range<Int>) throws -> [Float] {
        let (left,right) = try region.read(bounds.lowerBound, frames: bounds.count)
        return region.channels == 1 ? left : left + right
    }

    static func scan(_ track: TrackModel, rate: Double, selection: SelectionModel?, sensitivity: Double,
                     progress: (Double) -> Void) async throws -> ([RepairRow],Bool) {
        let regions = (track.clips ?? []).compactMap {
            AudioRegion(track: track, clip: $0, projectRate: rate, from: $0.start, to: $0.end)
        }
        guard !regions.isEmpty else { throw StemFailure("Choose a track with audio.") }
        var query = [Float]()
        if let s = selection {
            guard (0.02...3).contains(s.duration),
                  let r = regions.first(where: { $0.start <= s.t0 && $0.end >= s.t1 - 1e-8 }) else {
                throw StemFailure("Select 20 ms to 3 seconds of the unwanted sound inside one clip.")
            }
            let offset = Int(((s.t0-r.start)*Double(r.rate)).rounded())
            let (l,h) = try r.read(offset, frames: min(r.frames-offset,Int((s.duration*Double(r.rate)).rounded())))
            query = (l.map(abs).max() ?? 0) >= (h.map(abs).max() ?? 0) ? l : h
        }
        var rows = [RepairRow]()
        var truncated = false
        let total = regions.reduce(0) { $0 + $1.frames }
        var done = 0
        for r in regions {
            let window = r.rate * 30
            for first in stride(from: 0, to: r.frames, by: window) {
                try Task.checkCancellation()
                let last = min(first + window,r.frames)
                let pad = max(r.rate*2,query.count)
                let bounds = max(first-pad,0)..<min(last+pad,r.frames)
                let input = try samples(r,bounds) + query
                let job = RepairJob(action: "scan", frames: bounds.count, rate: r.rate, channels: r.channels,
                                    exampleFrames: query.count,sensitivity: sensitivity)
                let output = try await Task.detached(priority: .userInitiated) {
                    var pcm = input
                    return try job.run(&pcm)
                }.value
                try Task.checkCancellation()
                truncated = truncated || output.truncated == true
                for event in output.events ?? [] {
                    let e = event.shifted(bounds.lowerBound)
                    guard (first..<last).contains(e.first) else { continue }
                    let row = RepairRow(region:r,event:e)
                    if let s = selection, row.start < s.t1 && row.end > s.t0 { continue }
                    rows.append(row)
                    if rows.count == 5000 { truncated = true; break }
                }
                done += last-first
                progress(Double(done)/Double(total))
                if rows.count >= 5000 { break }
            }
            if rows.count >= 5000 { break }
        }
        rows.sort {
            if selection != nil && $0.event.confidence != $1.event.confidence {
                return $0.event.confidence > $1.event.confidence
            }
            return $0.start < $1.start
        }
        return (rows,truncated)
    }

    enum Monitor { case original, repaired, difference }
    static func preserve(_ ignored: [RepairRow], in region: AudioRegion, bounds: Range<Int>) -> [RepairEvent] {
        ignored.compactMap { row in
            guard row.region.source.clip.id == region.source.clip.id, row.region.id == region.id,
                  row.event.end > bounds.lowerBound, row.event.first < bounds.upperBound else { return nil }
            var event = row.event.shifted(-bounds.lowerBound)
            event.first = max(0, event.first)
            event.end = min(bounds.count, event.end)
            return event
        }
    }

    static func listen(_ row: RepairRow, monitor: Monitor, strength: Double, player: AudioComparison,
                       ignoring: [RepairRow]) throws {
        let r = row.region
        let bounds = max(0,row.event.first-r.rate/2)..<min(r.frames,row.event.end+r.rate/2)
        var pcm = try samples(r,bounds)
        if monitor != .original {
            let job = RepairJob(action:"repair",frames:bounds.count,rate:r.rate,channels:r.channels,
                                edits:[row.event.shifted(-bounds.lowerBound)],
                                preserve:preserve(ignoring, in:r, bounds:bounds),strength:strength)
            let original = pcm
            _ = try job.run(&pcm)
            if monitor == .difference { for i in pcm.indices { pcm[i] = original[i] - pcm[i] } }
        }
        try player.audition(pcm, channels:r.channels, rate:r.rate)
    }

    static func render(_ rows: [RepairRow], strength: Double, ignoring: [RepairRow] = []) async throws -> [ClipPatch] {
        var result = [ClipPatch]()
        var bytes = 0
        for group in Dictionary(grouping:rows, by:{ $0.region.source.clip.id }).values {
            let r = group[0].region
            var batches = [[RepairEvent]]()
            var last = -1
            for e in group.map(\.event).sorted(by:{ $0.first < $1.first }) {
                if batches.isEmpty || (!r.source.needsStretching && e.first > last + r.rate / 4) { batches.append([]) }
                batches[batches.count-1].append(e)
                last = max(last,e.end)
            }
            for batch in batches {
                try Task.checkCancellation()
                let a = max(0,batch[0].first-r.rate/40)
                let b = min(r.frames,(batch.map(\.end).max() ?? 0)+r.rate/40)
                bytes += (b-a)*r.channels*4
                guard bytes <= 256_000_000 && (b-a) <= 64_000_000 else {
                    throw StemFailure("Apply fewer events at once to reduce memory use.")
                }
                let original = try samples(r,a..<b)
                let job = RepairJob(action:"repair",frames:b-a,rate:r.rate,channels:r.channels,
                                    edits:batch.map { $0.shifted(-a) },
                                    preserve:preserve(ignoring, in:r, bounds:a..<b),strength:strength)
                let output = try await Task.detached(priority:.userInitiated) { () -> [Float]? in
                    var audio = original
                    let response = try job.run(&audio)
                    return response.changed == 0 ? nil : audio
                }.value
                if let output { result.append(ClipPatch(r,first:a,samples:output)) }
            }
        }
        try Task.checkCancellation()
        return result
    }
}
