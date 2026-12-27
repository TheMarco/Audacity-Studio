import XCTest
import AVFoundation
import StemKit
@testable import AudacityStudio

final class StemWorkerTests: XCTestCase {
    func testWatchdog() throws {
        var limits = StemLimits()
        limits.bytes = 500
        limits.stall = 10
        try limits.observe(elapsed: 0, signal: 0, footprint: 100, pressure: .normal)
        try limits.observe(elapsed: 9, signal: 1, footprint: 100, pressure: .warning)
        try limits.observe(elapsed: 11, signal: 1, footprint: 100, pressure: .normal)
        XCTAssertThrowsError(try limits.observe(elapsed: 19, signal: 1, footprint: 100, pressure: .normal))
        XCTAssertThrowsError(try limits.observe(elapsed: 20, signal: 2, footprint: 501, pressure: .normal))
        XCTAssertThrowsError(try limits.observe(elapsed: 21, signal: 3, footprint: 100, pressure: .critical))
        try limits.observe(elapsed: 22, signal: 4, footprint: 100, pressure: .warning)
        XCTAssertThrowsError(try limits.observe(elapsed: 24, signal: 5, footprint: 100, pressure: .warning))
        XCTAssertGreaterThan(StemProcess.usage(getpid()).footprint, 0)
    }

    func testSlowSegmentCanKeepComputingButCannotRunForever() throws {
        var limits = StemLimits()
        try limits.observe(elapsed: 0, signal: 0, footprint: 0, pressure: .normal)
        try limits.observe(elapsed: 121, signal: 0, footprint: 0, pressure: .normal, cpuTime: 83)
        var blocked = limits
        XCTAssertThrowsError(try blocked.observe(elapsed: 127, signal: 0, footprint: 0, pressure: .normal, cpuTime: 83))
        var spinning = limits
        XCTAssertThrowsError(try spinning.observe(elapsed: 361, signal: 0, footprint: 0, pressure: .normal, cpuTime: 340))
        limits.timeout = 140
        try limits.observe(elapsed: 132, signal: 1, footprint: 0, pressure: .normal, cpuTime: 90)
        XCTAssertThrowsError(try limits.observe(elapsed: 141, signal: 2, footprint: 0, pressure: .normal, cpuTime: 93))
    }

    func testWindowsAndBlend() {
        for frames in [1, 28, 29, 54, 55, 4523] {
            let windows = StemWindows(frames: frames, rate: 1)
            var rendered = [Float]()
            var previous = [Float]()
            var lastProgress = 0.0
            for range in windows {
                XCTAssertEqual(windows.progress(in: range, fraction: 0), lastProgress)
                for pass in 1...20 {
                    let next = windows.progress(in: range, fraction: Double(pass) / 20)
                    XCTAssertGreaterThan(next, lastProgress)
                    lastProgress = next
                }
                var current = range.map { Float($0) }
                StemWindows.blend(&current, previous: previous)
                let keep = range.upperBound == frames ? 0 : windows.overlap
                previous = Array(current.suffix(keep))
                rendered += current.dropLast(keep)
            }
            XCTAssertEqual(lastProgress, 1)
            XCTAssertEqual(rendered.count, frames)
            for (index, value) in rendered.enumerated() { XCTAssertEqual(value, Float(index), accuracy: 0.001) }
        }
        var next: [Float] = [1, 1, 1, 1]
        StemWindows.blend(&next, previous: [0, 0, 0])
        XCTAssertEqual(next, [0.25, 0.5, 0.75, 1])
    }

    private func fixture(_ mode: StemMode = .vocals, frames: Int = 44100, rate: UInt32 = 44100) throws -> StemJob {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return StemJob(mode: mode, frames: frames, rate: rate, directory: dir)
    }

    func testCancelledModelDownloadRemovesOnlyItsOwnPartialFile() async throws {
        let job = try fixture()
        let cache = job.directory.appendingPathComponent("model cache")
        let fm = FileManager.default
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let other = cache.appendingPathComponent(".other.partial")
        try Data([1]).write(to: other)
        let run = Task {
            try await StemProcess.launch(URL(fileURLWithPath: "/bin/sh"),
                                         arguments: ["-c", #": > "$STUDIO_STEM_CACHE/$STUDIO_MODEL_PARTIAL"; exec /bin/sleep 15"#],
                                         directory: job.directory, audioCache: cache) { _, _ in }
        }
        defer { run.cancel() }
        for _ in 0..<100 {
            if try fm.contentsOfDirectory(atPath: cache.path).count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: cache.path).count, 2)
        run.cancel()
        do { try await run.value; XCTFail("Cancelled download finished") } catch is CancellationError {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: cache.path), [other.lastPathComponent])
    }

    func testAudioToolFailurePreservesWorkerMessage() async throws {
        let job = try fixture()
        do {
            try await StemProcess.launch(URL(fileURLWithPath: "/bin/sh"),
                                         arguments: ["-c", "printf 'Check the workflow port.' > failure; exit 1"],
                                         directory: job.directory, audioCache: job.directory) { _, _ in }
            XCTFail("The failed worker reported success")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Check the workflow port.")
        }
    }

    func testCancellationAndStallKillUnresponsiveChild() async throws {
        let job = try fixture()
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        let clock = ContinuousClock()
        let began = clock.now
        let run = Task {
            try await StemProcess.run(sleep, arguments: ["15"], job: job) { _ in }
        }
        try await Task.sleep(for: .milliseconds(300))
        run.cancel()
        do { try await run.value; XCTFail("Cancelled job finished") } catch is CancellationError {}
        var limits = StemLimits()
        limits.stall = 0.3
        do {
            try await StemProcess.run(sleep, arguments: ["15"], job: job, limits: limits) { _ in }
            XCTFail("Stalled job finished")
        } catch let failure as StemFailure {
            XCTAssertTrue(failure.message.contains("responding"))
        }
        XCTAssertLessThan(began.duration(to: clock.now), .seconds(5))
    }

    func testCancelLoadedWorker() async throws {
        guard ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] != nil else {
            throw XCTSkip("Requires cached Demucs models and Metal.")
        }
        let job = try fixture(.six, frames: 44100 * 60)
        for ch in 0...1 { try Data(count: job.frames * 4).write(to: job.plane(ch)) }
        try JSONEncoder().encode(job).write(to: job.request)
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
        let run = Task {
            try await StemProcess.run(helper, arguments: [job.directory.path], job: job) { _ in }
        }
        defer { run.cancel() }
        // Output files are created after the model loads, before inference.
        let started = job.plane(0, part: 0)
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: started.path) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        let clock = ContinuousClock()
        let began = clock.now
        run.cancel()
        do { try await run.value; XCTFail("Cancelled separation finished") } catch is CancellationError {}
        XCTAssertLessThan(began.duration(to: clock.now), .seconds(5))
        XCTAssertThrowsError(try job.mapped(0, part: 0))
    }

    #if arch(arm64)
    func testStandardStemRouting() async throws {
        try await checkStemRouting(fineTuned: false)
    }

    func testFineTunedStemRouting() async throws {
        try await checkStemRouting(fineTuned: true)
    }

    private func checkStemRouting(fineTuned: Bool) async throws {
        let file = fineTuned ? "htdemucs_ft.safetensors" : "htdemucs.safetensors"
        guard let cache = ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"],
              FileManager.default.fileExists(atPath: URL(fileURLWithPath: cache).appendingPathComponent(file).path)
        else { throw XCTSkip("Requires cached \(file) and Metal.") }

        // Include a model segment boundary and a partial tail. Using a stereo
        // recording also catches swapped channels and silent residual tracks.
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let input = try AVAudioFile(forReading: root.appendingPathComponent("au3/tests/samples/FifeAndDrumsStereo.wav"))
        let format = input.processingFormat
        let frames = AVAudioFrameCount(8.25 * format.sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        input.framePosition = AVAudioFramePosition(13 * format.sampleRate)
        try input.read(into: buffer, frameCount: frames)
        XCTAssertEqual(buffer.frameLength, frames)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
        func render(_ mode: StemMode) async throws -> StemJob {
            let job = try fixture(mode, frames: Int(frames), rate: UInt32(format.sampleRate))
            for ch in 0..<2 {
                try Data(bytes: channels[ch], count: job.frames * 4).write(to: job.plane(ch))
            }
            try JSONEncoder().encode(job).write(to: job.request)
            try await StemProcess.run(helper, arguments: [job.directory.path], job: job) { _ in }
            let log = try String(contentsOf: job.directory.appendingPathComponent("separator.log"), encoding: .utf8)
            XCTAssertTrue(log.contains("MPSGraph"), "\(mode) silently used the original backend")
            return job
        }
        let all = try await render(fineTuned ? .fineFour : .four)
        // The fixture starts and ends mid-signal. A zero-ended overlap window
        // silently dropped both of those frames in every multi-segment split.
        for ch in 0..<2 {
            let drums = try all.mapped(ch, part: 1)
            drums.withUnsafeBytes { bytes in
                let samples = bytes.bindMemory(to: Float.self)
                XCTAssertNotEqual(samples[0], 0)
                XCTAssertNotEqual(samples[all.frames - 1], 0)
            }
        }
        let modes: [StemMode] = fineTuned ? [.fineVocals] : [.vocals, .drums, .harmonies]
        for mode in modes {
            let single = try await render(mode)
            for ch in 0..<2 {
                let full = try all.mapped(ch, part: mode == .drums ? 1 : 0)
                let solo = try single.mapped(ch, part: 0)
                let rest = try single.mapped(ch, part: mode.names.count - 1)
                full.withUnsafeBytes { a in
                    solo.withUnsafeBytes { b in
                        rest.withUnsafeBytes { c in
                            let expected = a.bindMemory(to: Float.self)
                            let part = b.bindMemory(to: Float.self)
                            let residual = c.bindMemory(to: Float.self)
                            XCTAssertTrue(part.contains { abs($0) > 1e-6 })
                            XCTAssertTrue(part.indices.allSatisfy { abs(expected[$0] - part[$0]) < 1e-4 })
                            XCTAssertTrue(part.indices.allSatisfy { abs(part[$0] + residual[$0] - channels[ch][$0]) < 1e-6 })
                        }
                    }
                }
            }
        }
    }
    #endif

    func testSpecialistOutputsAndSampleRate() async throws {
        // By default substitute only the CLI. Opt in to the installed
        // models explicitly, since they may trigger large downloads.
        let installed = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_SEPARATOR"]
        for mode in [StemMode.drums, .harmonies, .roformer] {
            let job = try fixture(mode)
            let runner = job.directory.appendingPathComponent("audio-separator")
            let script = """
            #!/bin/sh
            set -e
            case "$*" in
              *DrumSep*) for n in 0 1 2 3 4 5; do cp "$1" "split-$n.wav"; done ;;
              *roformer*) cp "$1" split-0.wav ;;
              *) exit 2 ;;
            esac
            """
            try script.write(to: runner, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
            for ch in 0...1 {
                let data = Data(count: job.frames * 4)
                try data.write(to: job.plane(ch))
                if mode != .roformer {
                    try data.write(to: job.plane(ch, part: 0))
                    try data.write(to: job.plane(ch, part: mode.names.count - 1))
                }
            }
            do {
                try await SpecialistStems.run(job, executable: installed.map { URL(fileURLWithPath: $0) } ?? runner)
            } catch {
                if installed != nil, let data = try? Data(contentsOf: job.directory.appendingPathComponent("separator.log")) {
                    XCTFail("\(mode) failed. \(String(decoding: data.suffix(700), as: UTF8.self))")
                }
                throw error
            }
            for part in job.mode.names.indices {
                for ch in 0...1 { XCTAssertEqual(try job.mapped(ch, part: part).count, 44100 * 4) }
            }
            let other = try fixture(.drums, frames: 48000, rate: 48000)
            let file = job.directory.appendingPathComponent("split-0.wav")
            try SpecialistStems.readPart(other, index: 0, from: file)
            XCTAssertEqual(try other.mapped(0, part: 0).count, 48000 * 4)
            let tooShort = try fixture(.drums, frames: 12000)
            XCTAssertThrowsError(try SpecialistStems.readPart(tooShort, index: 0, from: file))
        }
    }
}
