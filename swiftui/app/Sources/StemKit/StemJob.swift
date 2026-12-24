import Foundation
import Demucs

package enum StemEngine: String, Codable, Sendable {
    case automatic, original
}

package enum StemMode: String, CaseIterable, Codable, Sendable {
    case vocals, four, six, fineVocals, fineFour, roformer, harmonies, drums

    package var model: DemucsModel? {
        switch self {
        case .vocals, .four, .harmonies, .drums: return .fourStem
        case .six: return .sixStem
        case .fineVocals: return .fineTuned(stems: [.vocals])
        case .fineFour: return .fineTunedAll
        case .roformer: return nil
        }
    }

    package var specialist: Bool { self == .roformer || self == .harmonies || self == .drums }

    package var names: [String] {
        switch self {
        case .vocals, .fineVocals, .roformer: return ["Vocals", "Instrumental"]
        case .four, .fineFour: return ["Vocals", "Drums", "Bass", "Other"]
        case .six: return ["Vocals", "Drums", "Bass", "Guitar", "Piano", "Other"]
        case .harmonies: return ["Lead Vocals", "Backing Vocals", "Instrumental"]
        case .drums: return ["Kick", "Snare", "Toms", "Hi-Hat", "Ride", "Crash", "Without Drums"]
        }
    }

    package var nativeOrder: [StemKind] {
        switch self {
        case .four, .fineFour: return [.vocals, .drums, .bass, .other]
        case .six: return [.vocals, .drums, .bass, .guitar, .piano, .other]
        case .drums: return [.drums]
        case .vocals, .fineVocals, .harmonies: return [.vocals]
        case .roformer: return []
        }
    }
}

package struct StemFailure: LocalizedError {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

// Raw stereo float planes avoid serializing audio through pipes. The parent
// owns this unique working directory until the helper has exited.
package struct StemJob: Sendable, Codable {
    package let mode: StemMode
    // Jobs from earlier preview builds omit the engine. Default to automatic.
    package let engine: StemEngine?
    package let frames: Int
    package let rate: UInt32
    package let directory: URL

    package init(mode: StemMode, frames: Int, rate: UInt32, directory: URL, engine: StemEngine = .automatic) {
        self.mode = mode
        self.engine = engine
        self.frames = frames
        self.rate = rate
        self.directory = directory
    }

    package func plane(_ index: Int, part: Int? = nil) -> URL {
        let stem = part.map { "part-\($0)" } ?? "source"
        return directory.appendingPathComponent("\(stem)-\(index).f32")
    }

    package func mapped(_ index: Int, part: Int? = nil) throws -> Data {
        let data = try Data(contentsOf: plane(index, part: part), options: .alwaysMapped)
        guard data.count == frames * MemoryLayout<Float>.stride else {
            throw StemFailure("An audio channel is incomplete. No tracks were added for this clip.")
        }
        return data
    }

    package func writer(_ index: Int, part: Int? = nil) throws -> FileHandle {
        let url = plane(index, part: part)
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }

    package var progress: URL { directory.appendingPathComponent("progress") }
    package var failure: URL { directory.appendingPathComponent("failure") }
    package var request: URL { directory.appendingPathComponent("request.json") }
}

// Bound both audio and FFI allocations, even for hour-long takes. The overlap
// is part of both windows. Only the overlap is retained between calls.
package struct StemWindows: Sequence {
    package let frames: Int
    package let size: Int
    package let overlap: Int

    package init(frames: Int, rate: UInt32) {
        self.frames = frames
        size = Swift.min(28 * Int(rate), 2_688_000)
        overlap = Swift.min(Int(rate) * 2, size / 4)
    }

    package func makeIterator() -> AnyIterator<Range<Int>> {
        var start = 0
        return AnyIterator {
            guard start < frames else { return nil }
            let end = Swift.min(start + size, frames)
            defer { start = end == frames ? frames : end - overlap }
            return start..<end
        }
    }

    package func progress(in range: Range<Int>, fraction: Double) -> Double {
        // A new window reprocesses the previous tail. Count those frames
        // once so the first fine-tuned pass can't move progress backwards.
        let start = range.lowerBound == 0 ? 0 : range.lowerBound + overlap
        return (Double(start) + fraction * Double(range.upperBound - start)) / Double(frames)
    }

    package static func blend(_ samples: inout [Float], previous: [Float]) {
        for i in previous.indices {
            let t = Float(i + 1) / Float(previous.count + 1)
            samples[i] = previous[i] * (1 - t) + samples[i] * t
        }
    }
}
