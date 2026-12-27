import AVFoundation
import AudioToolbox
import StemKit

// Optional local Audio Separator CLI. The user supplies the installation.
// Only the selected model and temporary audio filenames go to the runner.
enum SpecialistStems {
    static func executable(custom: String) -> URL? {
        let fm = FileManager.default
        let paths = custom.isEmpty ? [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/audio-separator").path,
            "/opt/homebrew/bin/audio-separator", "/usr/local/bin/audio-separator"
        ] : [custom]
        guard let path = paths.first(where: { fm.isExecutableFile(atPath: $0) }) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func run(_ job: StemJob, executable: URL) async throws {
        let model: String
        switch job.mode {
        case .roformer: model = "model_bs_roformer_ep_317_sdr_12.9755.ckpt"
        case .harmonies: model = "mel_band_roformer_karaoke_aufr33_viperx_sdr_10.1956.ckpt"
        case .drums: model = "MDX23C-DrumSep-aufr33-jarredou.ckpt"
        default: throw StemFailure("Choose a specialist model.")
        }
        let input = job.directory.appendingPathComponent("mix.wav")
        let source = job.mode == .roformer ? nil : 0
        try writeMix(job, source: source, to: input)
        let outputs = job.mode == .drums ? ["kick", "snare", "toms", "hh", "ride", "crash"] : ["Vocals"]
        let names = Dictionary(uniqueKeysWithValues: outputs.enumerated().map { ($0.element, "split-\($0.offset)") })
        let mapping = String(decoding: try JSONEncoder().encode(names), as: UTF8.self)
        let cache: URL
        if let custom = ProcessInfo.processInfo.environment["AUDIO_SEPARATOR_MODEL_DIR"], !custom.isEmpty {
            cache = URL(fileURLWithPath: custom, isDirectory: true)
        } else {
            cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("AudacityStudio/AudioSeparator", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: cache.appendingPathComponent(model).path),
           let available = try cache.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           available < 1_200_000_000 {
            throw StemFailure("Free at least 1.2 GB on the model drive before the first download.")
        }
        var args = [input.path, "--model_filename", model, "--model_file_dir", cache.path,
                    "--output_dir", job.directory.path, "--output_format", "WAV", "--use_soundfile",
                    "--chunk_duration", "30", "--mdxc_batch_size", "1", "--normalization", "1.0",
                    "--custom_output_names", mapping]
        if job.mode != .drums { args += ["--single_stem", "Vocals"] }
        var limits = StemLimits()
        limits.stall = 300
        try await StemProcess.run(executable, arguments: args, job: job,
                                  externalModel: cache.appendingPathComponent(model), limits: limits) { _ in }
        for index in outputs.indices {
            let file = job.directory.appendingPathComponent("split-\(index).wav")
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw StemFailure("Audio Separator didn’t return \(job.mode.names[index]). Check the installed CLI version and model.")
            }
            try readPart(job, index: index, from: file)
        }
    }

    static func writeMix(_ job: StemJob, source: Int?, to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(job.rate), channels: 2) else {
            throw StemFailure("Unsupported sample rate for stem separation.")
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: url, settings: settings)
        let planes = try [job.mapped(0, part: source), job.mapped(1, part: source)]
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768),
              let channels = buffer.floatChannelData else { throw StemFailure("Couldn’t prepare the input audio.") }
        for start in stride(from: 0, to: job.frames, by: Int(buffer.frameCapacity)) {
            try Task.checkCancellation()
            let n = min(Int(buffer.frameCapacity), job.frames - start)
            buffer.frameLength = AVAudioFrameCount(n)
            for ch in 0..<2 {
                planes[ch].copyBytes(to: UnsafeMutableRawBufferPointer(start: channels[ch], count: n * 4),
                                     from: (start * 4)..<((start + n) * 4))
            }
            try output.write(from: buffer)
        }
    }

    // The models normally run at 44.1 kHz. Restore the source clock and
    // reject shortened output instead of silently stretching a partial take.
    static func readPart(_ job: StemJob, index: Int, from url: URL) throws {
        let invalid = StemFailure("The separator returned incomplete or unreadable audio. No tracks were added for this clip.")
        var ref: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &ref) == noErr, let file = ref else { throw invalid }
        defer { ExtAudioFileDispose(file) }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(job.rate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768),
              let channels = buffer.floatChannelData else { throw invalid }
        var stream = format.streamDescription.pointee
        guard ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                     UInt32(MemoryLayout.size(ofValue: stream)), &stream) == noErr else { throw invalid }
        let splitPair = job.mode != .drums
        // In harmony mode part 0 still holds the isolated vocals. Never
        // truncate a backing file while its samples are mapped for reading.
        let input = try splitPair ? [job.mapped(0, part: job.mode == .harmonies ? 0 : nil),
                                     job.mapped(1, part: job.mode == .harmonies ? 0 : nil)] : []
        let output = try [job.writer(0, part: 7), job.writer(1, part: 7)]
        let residual = try splitPair ? [job.writer(0, part: 1), job.writer(1, part: 1)] : []
        defer { for writer in output + residual { try? writer.close() } }
        var offset = 0
        var decoded = 0
        while true {
            try Task.checkCancellation()
            var n = buffer.frameCapacity
            buffer.frameLength = n
            guard ExtAudioFileRead(file, &n, buffer.mutableAudioBufferList) == noErr else { throw invalid }
            if n == 0 { break }
            decoded += Int(n)
            guard decoded <= job.frames + 32 else { throw invalid }
            let count = min(Int(n), job.frames - offset)
            if count == 0 { continue }
            for ch in 0..<2 {
                let samples = UnsafeMutableBufferPointer(start: channels[ch], count: count)
                try output[ch].write(contentsOf: UnsafeRawBufferPointer(samples))
                if splitPair {
                    input[ch].withUnsafeBytes { raw in
                        let original = raw.bindMemory(to: Float.self)
                        for i in 0..<count { samples[i] = original[offset + i] - samples[i] }
                    }
                    try residual[ch].write(contentsOf: UnsafeRawBufferPointer(samples))
                }
            }
            offset += count
        }
        // Only tolerate sample-rate converter rounding at the very end.
        guard offset > 0, job.frames - offset <= 32 else { throw invalid }
        for ch in 0..<2 {
            if offset < job.frames {
                try output[ch].write(contentsOf: Data(count: (job.frames - offset) * 4))
                if splitPair { try residual[ch].write(contentsOf: input[ch].suffix((job.frames - offset) * 4)) }
            }
            try output[ch].close()
            let destination = job.plane(ch, part: index)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: job.plane(ch, part: 7), to: destination)
        }
    }
}
