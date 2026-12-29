import Foundation
import Accelerate
import CAudacityEngine
import StemKit

struct SpeechReading {
    // Max across microphones and channels, in 10 ms bins. Analysing each
    // separately prevents phase cancellation from erasing a quiet reply.
    var level: [Float]
    static let hz = 100.0
    var duration: Double { Double(level.count) / Self.hz }

    mutating func add(_ samples: [Float], start: Double, rate: Double) {
        var offset = 0
        samples.withUnsafeBufferPointer { data in
            guard let base = data.baseAddress else { return }
            while offset < samples.count {
                let i = Int(floor((start + Double(offset) / rate) * Self.hz + 1e-7))
                if i >= level.count { break }
                let end = min(samples.count, max(offset + 1, Int(ceil((Double(i+1) / Self.hz - start) * rate - 1e-6))))
                if i >= 0 {
                    var peak: Float = 0, rms: Float = 0
                    vDSP_maxmgv(base + offset, 1, &peak, vDSP_Length(end - offset))
                    vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(end - offset))
                    level[i] = max(level[i], rms, peak * 0.25)
                }
                offset = end
            }
        }
    }

    @MainActor static func analyze(_ tracks: [TrackModel], rate: Double,
                                   progress: (Double) -> Void) async throws -> Self {
        let clips = tracks.flatMap { t in (t.clips ?? []).filter { $0.muted != true }.map { (t, $0) } }
        let end = clips.map { $0.1.end }.max() ?? 0
        guard end.isFinite, end > 0, end <= 86400 else { throw StemFailure("Choose speech tracks with up to 24 hours of audio.") }
        var reading = Self(level: .init(repeating: 0, count: Int(ceil(end * hz))))
        for (i, pair) in clips.enumerated() {
            let (track,clip) = pair
            guard let region = AudioRegion(track: track, clip: clip, projectRate: rate, from: clip.start, to: clip.end) else {
                throw StemFailure("Couldn’t read “\(track.name)”. Check the source before editing.")
            }
            try await region.readBlocks(frames: region.frames, includingEnvelope: true,
                                        progress: { progress((Double(i) + $0) / Double(clips.count)) }) { offset, left, right in
                let time = clip.start + Double(offset) / region.source.rate
                reading.add(left, start: time, rate: region.source.rate)
                if region.channels == 2 { reading.add(right, start: time, rate: region.source.rate) }
            }
        }
        return reading
    }

    func activity(threshold: Double, bridge: Double = 0) -> [Range<Double>] {
        let threshold = Float(pow(10, threshold / 20))
        let gap = Int((bridge * Self.hz).rounded())
        var runs = [Range<Double>]()
        var first = -1, last = -1
        for (i, value) in level.enumerated() where value >= threshold {
            if first < 0 { first = i }
            else if i - last > gap + 1 {
                runs.append(Double(first) / Self.hz ..< Double(last+1) / Self.hz)
                first = i
            }
            last = i
        }
        if first >= 0 { runs.append(Double(first) / Self.hz ..< Double(last+1) / Self.hz) }
        return runs
    }

    func pauses(threshold: Double, minimum: Double, retain: Double) -> [TimelineCue] {
        let speech = activity(threshold: threshold, bridge: 0.04)
        // Only interior pauses. Never remove pre-roll, the final decay, or
        // every sample of a breath just because neighbouring words are loud.
        return zip(speech,speech.dropFirst()).compactMap { a, b in
            let duration = b.lowerBound - a.upperBound
            guard duration + 1e-6 >= minimum, duration - retain >= 0.01 else { return nil }
            return TimelineCue(title: String(format: "%.2f s pause → %.2f s",duration,retain),
                               start: a.upperBound + retain / 2, end: b.lowerBound - retain / 2)
        }
    }
}

enum SpeechTranscript {
    static func parse(_ data: Data) throws -> [TimelineCue] {
        guard data.count <= 32 << 20, let source = String(data: data, encoding: .utf8) else {
            throw StemFailure("Use a UTF-8 transcript of 32 MB or less.")
        }
        var cues = [TimelineCue]()
        func add(_ text: String?, _ from: Double?, _ to: Double?, _ speaker: String? = nil) {
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
                  let a = from, let b = to, a.isFinite, b.isFinite, a >= 0, b > a, b <= 86400 else { return }
            let title = (speaker?.isEmpty == false ? "[\(speaker!)] " : "") + value
            cues.append(TimelineCue(title: title, start: a, end: b, kind: 3))
        }
        if let json = try? JSONSerialization.jsonObject(with: data) {
            typealias Record = [String:Any]
            func read(_ object: Any, _ inherited: String?, _ depth: Int) {
                guard depth < 8 else { return }
                if let items = object as? [Record] {
                    for r in items { read(r, inherited, depth+1) }
                    return
                }
                guard let item = object as? Record else { return }
                let rawSpeaker = item["speaker"] ?? item["speaker_id"]
                let speaker = (rawSpeaker as? String) ?? (rawSpeaker as? NSNumber)?.stringValue ?? inherited
                if let children = (item["words"] ?? item["segments"]) as? [Record], !children.isEmpty {
                    read(children, speaker, depth+1)
                } else {
                    add((item["word"] ?? item["text"]) as? String,
                        item["start"] as? Double, item["end"] as? Double, speaker)
                }
            }
            read(json,nil,0)
        } else {
            func stamp(_ value: Substring) -> Double? {
                let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":")
                guard (2...3).contains(parts.count),
                      let seconds = Double(parts.last!), (0..<60).contains(seconds),
                      let minutes = Double(parts[parts.count-2]), (0..<60).contains(minutes),
                      let hours = Double(parts.count == 3 ? parts[0] : "0") else { return nil }
                return hours * 3600 + minutes * 60 + seconds
            }
            let lines = source.replacingOccurrences(of: "\r\n",with:"\n").replacingOccurrences(of: "\r",with:"\n")
                .components(separatedBy:"\n")
            var i = 0
            while i < lines.count {
                let tokens = lines[i].split(whereSeparator: \.isWhitespace)
                i += 1
                guard tokens.count >= 3, tokens[1] == "-->" else { continue }
                var text = [String]()
                while i < lines.count && !lines[i].trimmingCharacters(in:.whitespaces).isEmpty && !lines[i].contains("-->") {
                    text.append(lines[i]); i += 1
                }
                let value = text.joined(separator:" ")
                    .replacingOccurrences(of: "<v ([^>]+)>", with: "[$1] ", options: .regularExpression)
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                add(value,stamp(tokens[0]),stamp(tokens[2]))
            }
        }
        guard !cues.isEmpty, cues.count <= 100000 else {
            throw StemFailure("Choose SRT, WebVTT or JSON with start and end times for each phrase or word. Plain text cannot locate an edit.")
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func matches(_ cues: [TimelineCue], query: String) -> [TimelineCue] {
        let search = query.lowercased().split(whereSeparator:\.isWhitespace).joined(separator:" ")
        guard !search.isEmpty else { return cues }
        func prefix(_ title: String) -> Substring {
            guard title.first == "[", let end = title.firstIndex(of:"]") else { return "" }
            return title[...end]
        }
        let leading = search.firstIndex(of:" ").map { String(search[..<$0]) }
        var hits = [TimelineCue]()
        for i in cues.indices {
            if i % 128 == 0 && Task.isCancelled { return [] }
            var item = cues[i]
            let local = item.title.lowercased()
            if local.contains(search) { hits.append(item); continue }
            // A hit spanning multiple timed words has to begin here.
            guard let leading, local.contains(leading) else { continue }
            let speaker = prefix(item.title)
            var j = i + 1
            while j < min(i + 40,cues.count), cues[j].start - item.end < 0.8 {
                let title = cues[j].title
                guard prefix(title) == speaker else { break }
                item.title += " " + String(title.dropFirst(speaker.count)).trimmingCharacters(in:.whitespaces)
                item.end = max(item.end, cues[j].end)
                if let span = item.title.range(of: search, options: .caseInsensitive) {
                    if item.title.distance(from: item.title.startIndex, to: span.lowerBound) < cues[i].title.count {
                        hits.append(item)
                    }
                    break
                }
                if item.title.count > search.count + cues[i].title.count { break }
                j += 1
            }
        }
        return hits
    }
}
