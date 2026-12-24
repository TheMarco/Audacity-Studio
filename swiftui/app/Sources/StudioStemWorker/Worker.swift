import Foundation
import Demucs
import StemKit

@main
struct StudioStemWorker {
    static func main() async {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let parent = getppid()
        guard parent > 1 else { exit(1) }
        let parentExit = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        parentExit.setEventHandler { _exit(1) }
        parentExit.resume()
        defer { parentExit.cancel() }
        guard getppid() == parent else { exit(1) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        do {
            let request = try Data(contentsOf: directory.appendingPathComponent("request.json"))
            let job = try JSONDecoder().decode(StemJob.self, from: request)
            guard job.frames > 0, job.frames <= Int32.max, job.rate > 0, job.directory.path == directory.path,
                  let model = job.mode.model else { throw StemFailure("Invalid separation job.") }
            if let cache = ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] {
                DemucsEngine.configureCacheDirectory(URL(fileURLWithPath: cache, isDirectory: true))
            }
            #if arch(arm64)
            if job.engine != .original, let weights = DemucsEngine.downloadedFileURL(for: model),
               let fast = try? DemucsSeparator(weights: weights, rate: job.rate, mode: job.mode) {
                FileHandle.standardError.write(Data("Demucs \(job.mode.rawValue) · MPSGraph\n".utf8))
                try await run(job) { audio, progress in
                    try fast.separate(audio, progress: progress)
                }
                return
            }
            #endif
            FileHandle.standardError.write(Data("Demucs · original\n".utf8))
            let engine = DemucsEngine()
            _ = try await engine.load(model)
            try await run(job) { audio, progress in
                let result = try await engine.separate(left: audio[0], right: audio[1], sampleRate: job.rate) {
                    progress($0.fraction)
                }
                return try job.mode.nativeOrder.flatMap { kind -> [[Float]] in
                    guard let stem = result.first(where: { $0.kind == kind }) else {
                        throw StemFailure("The model returned incomplete audio.")
                    }
                    // Conversion to 44.1 kHz and back rounds up twice. Only
                    // trim that known rounding tail, never pad short stems.
                    let count = audio[0].count
                    let modelFrames = (count * 44100 + Int(job.rate) - 1) / Int(job.rate)
                    let roundTrip = (modelFrames * Int(job.rate) + 44099) / 44100
                    if roundTrip > count, stem.left.count == roundTrip, stem.right.count == roundTrip {
                        return [Array(stem.left.prefix(count)), Array(stem.right.prefix(count))]
                    }
                    return [stem.left, stem.right]
                }
            }
        } catch {
            try? Data(error.localizedDescription.utf8).write(to: directory.appendingPathComponent("failure"), options: .atomic)
            exit(1)
        }
    }

    static func run(_ job: StemJob, separate: ([[Float]], @escaping @Sendable (Double) -> Void) async throws -> [[Float]]) async throws {
        let order = job.mode.nativeOrder
        let parts = order.count == 1 ? [0, job.mode.names.count - 1] : Array(order.indices)
        let input = try [job.mapped(0), job.mapped(1)]
        let writers = try parts.flatMap { part in try [job.writer(0, part: part), job.writer(1, part: part)] }
        defer { for writer in writers { try? writer.close() } }
        let windows = StemWindows(frames: job.frames, rate: job.rate)
        var tails = Array(repeating: [Float](), count: writers.count)
        for range in windows {
            let audio = input.map { plane in
                plane.withUnsafeBytes { Array($0.bindMemory(to: Float.self)[range]) }
            }
            let result = try await separate(audio) { fraction in
                let done = windows.progress(in: range, fraction: fraction)
                try? Data(String(done).utf8).write(to: job.progress, options: .atomic)
            }
            let keep = range.upperBound == job.frames ? 0 : windows.overlap
            guard result.count == order.count * 2, result.allSatisfy({ $0.count == range.count }) else {
                throw StemFailure("The model returned incomplete audio.")
            }
            for (plane, samples) in result.enumerated() {
                var values = samples
                StemWindows.blend(&values, previous: tails[plane])
                tails[plane] = Array(values.suffix(keep))
                let count = range.count - keep
                try values.withUnsafeBytes { try writers[plane].write(contentsOf: $0.prefix(count * 4)) }
                if order.count == 1 {
                    // Subtract after blending to preserve exact reconstruction across joins.
                    for i in 0..<count { values[i] = audio[plane][i] - values[i] }
                    try values.withUnsafeBytes { try writers[2 + plane].write(contentsOf: $0.prefix(count * 4)) }
                }
            }
        }
        for writer in writers { try writer.synchronize() }
    }
}
