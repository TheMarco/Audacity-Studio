import SwiftUI
import AVFAudio
import Accelerate
import StemKit

/// Keep previews short and independent of project transport. Selecting A/B
/// transfers the playback cursor instead of restarting at the beginning.
@MainActor @Observable
final class AudioComparison {
    private var before: AVAudioPlayer?
    private var after: AVAudioPlayer?
    private var original: [Float] = []
    private var processed: [Float] = []
    private var scratch: AudioWorker?
    private(set) var playing = false
    private(set) var useResult = false
    var hasResult: Bool { after != nil }
    var isReady: Bool { before != nil }
    var peaks: [Float] { useResult ? processed : original }
    var scale: Float { max(0.1, max(original.max() ?? 0, processed.max() ?? 0)) }
    private var player: AVAudioPlayer? { useResult ? after : before }
    var duration: Double { player?.duration ?? 0 }
    var fraction: Double { duration > 0 ? (player?.currentTime ?? 0) / duration : 0 }

    func prepare(_ target: AudioToolTarget, includingEnvelope: Bool = false) async throws {
        pause()
        before = nil
        original = []
        let n = target.previewFrames
        var l = [Float](), r = [Float]()
        l.reserveCapacity(n)
        r.reserveCapacity(n)
        try await target.focus.readBlocks(frames: n, includingEnvelope: includingEnvelope) { _, left, right in
            l.append(contentsOf: left)
            r.append(contentsOf: right)
        }
        scratch = try AudioWorker()
        try l.withUnsafeBufferPointer { left in
            try r.withUnsafeBufferPointer { right in
                try load(left.baseAddress!, right.baseAddress!, n, target.focus.rate, wet: false)
            }
        }
    }

    func compare(_ render: AudioRender, part: Int = 0) throws {
        let n = render.report.frames
        let position = player?.currentTime ?? 0
        let resume = player?.isPlaying == true
        pause()
        useResult = false
        before?.currentTime = position
        after = nil
        try render.samples(part).withUnsafeBytes { bytes in
            guard let l = bytes.baseAddress?.assumingMemoryBound(to: Float.self) else {
                throw StemFailure("The preview is empty.")
            }
            try load(l, l.advanced(by: n), n, render.report.rate, wet: true)
        }
        select(true)
        if resume { toggle() }
    }

    func audition(_ samples: [Float], channels: Int, rate: Int) throws {
        guard channels == 1 || channels == 2, !samples.isEmpty, samples.count % channels == 0 else {
            throw StemFailure("The preview has no audio.")
        }
        pause()
        before = nil
        after = nil
        useResult = false
        scratch = try AudioWorker()
        let n = samples.count / channels
        try samples.withUnsafeBufferPointer { pcm in
            let l = pcm.baseAddress!
            try load(l, channels == 1 ? l : l.advanced(by: n), n, rate, wet: false)
        }
        toggle()
    }

    private func load(_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
                      _ n: Int, _ rate: Int, wet: Bool) throws {
        guard let directory = scratch?.directory,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let planes = buffer.floatChannelData else { throw StemFailure("Cannot prepare this audio preview.") }
        buffer.frameLength = AVAudioFrameCount(n)
        planes[0].update(from: left, count: n)
        planes[1].update(from: right, count: n)
        let url = directory.appendingPathComponent(wet ? "after.caf" : "before.caf")
        do {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        let sound = try AVAudioPlayer(contentsOf: url)
        let width = min(900, n)
        let data = (0..<width).map { i -> Float in
            let start = i*n/width
            let count = vDSP_Length((i+1)*n/width-start)
            var l: Float = 0, r: Float = 0
            vDSP_maxmgv(left.advanced(by: start), 1, &l, count)
            vDSP_maxmgv(right.advanced(by: start), 1, &r, count)
            return max(l, r)
        }
        if wet { after = sound; processed = data }
        else { before = sound; original = data }
    }

    func discardResult() {
        pause()
        select(false)
        after = nil
        processed = []
    }

    func select(_ result: Bool) {
        guard result != useResult, !result || hasResult else { return }
        let position = player?.currentTime ?? 0
        let resume = player?.isPlaying == true
        pause()
        useResult = result
        player?.currentTime = position
        if resume { playing = player?.play() == true }
    }

    func pause() { player?.pause(); playing = false }
    func toggle() {
        if playing { pause() } else { playing = player?.play() == true }
    }

    func seek(_ fraction: Double) {
        player?.currentTime = min(0.9999, max(0, fraction)) * duration
    }

    func checkPlayback() {
        if playing && player?.isPlaying != true { playing = false }
    }
}

struct AudioComparisonView: View {
    let sound: AudioComparison
    let report: AudioReport?
    let frames: Int
    let rate: Int
    @State private var cursor = 0.0

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                Button { sound.toggle() } label: {
                    Image(systemName: sound.playing ? "pause.fill" : "play.fill")
                        .frame(width: 20, height: 18)
                }.help(sound.playing ? "Pause preview" : "Play preview")
                    .accessibilityLabel(sound.playing ? "Pause preview" : "Play preview")
                    .disabled(!sound.isReady)
                Picker("Listen", selection: Binding(get: { sound.useResult }, set: { sound.select($0) })) {
                    Text("Original").tag(false)
                    Text("Result").tag(true).disabled(!sound.hasResult)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 156).disabled(!sound.hasResult)
                Spacer()
                Text(String(format: "%.1f s / %.1f s", cursor * Double(frames)/Double(rate), Double(frames)/Double(rate)))
                    .font(StudioTheme.valueFont).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                Canvas { context, size in
                    let peaks = sound.peaks
                    guard !peaks.isEmpty else { return }
                    let middle = size.height/2
                    let color = sound.useResult ? StudioTheme.timecodeGreen : StudioTheme.auditionCyan
                    let width = size.width/CGFloat(peaks.count)
                    let scale = CGFloat(sound.scale)
                    var wave = Path()
                    for (i, value) in peaks.enumerated() {
                        let x = width * CGFloat(i)
                        let level = max(0.45, 0.84*middle*CGFloat(value)/scale)
                        wave.move(to: CGPoint(x: x, y: middle-level))
                        wave.addLine(to: CGPoint(x: x, y: middle+level))
                    }
                    context.stroke(wave, with: .color(color), lineWidth: max(0.65, width))
                    for pair in report?.markers ?? [] where pair.count == 2 {
                        let a = CGFloat(pair[0])/CGFloat(frames) * size.width
                        let b = CGFloat(pair[1])/CGFloat(frames) * size.width
                        var flag = Path()
                        flag.move(to: CGPoint(x: a, y: 2))
                        flag.addLine(to: CGPoint(x: b, y: 10))
                        flag.addLine(to: CGPoint(x: b, y: size.height))
                        context.stroke(flag, with: .color(StudioTheme.soloYellow.opacity(0.8)), lineWidth: 1)
                    }
                    context.fill(Path(CGRect(x: cursor * size.width, y: 0, width: 1.5, height: size.height)),
                                 with: .color(.white))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    sound.seek(event.location.x / max(1, geo.size.width))
                    cursor = sound.fraction
                })
            }.frame(height: 65).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Preview position")
                .accessibilityValue("\(Int(cursor * 100)) percent")
                .accessibilityAdjustableAction { direction in
                    sound.seek(cursor + (direction == .increment ? 0.05 : -0.05))
                    cursor = sound.fraction
                }
        }
        .task(id: sound.playing) {
            while !Task.isCancelled && sound.playing {
                sound.checkPlayback()
                cursor = sound.fraction
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }
}
