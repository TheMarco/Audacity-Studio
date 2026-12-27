import Foundation
import StemKit

#if arch(arm64)
import Accelerate

/// Process one bounded editor window at a time. All requested instruments
/// share the segment's FFT and normalization, including fine-tuned passes.
final class DemucsSeparator {
    private let graph: DemucsGraph
    private let fft: vDSP.DiscreteFourierTransform<Float>
    private let inverse: vDSP.DiscreteFourierTransform<Float>
    private let window: [Float]
    private let size = DemucsGraph.length
    private let bins = DemucsGraph.bins
    private let frameCount = DemucsGraph.frames
    private let hop = 1024
    private let padding = 1536

    init?(weights: URL, rate: UInt32, mode: StemMode) throws {
        // Limit the polyphase table even for unusual, coprime sample rates.
        guard rate <= 384_000,
              let graph = try autoreleasepool(invoking: { try DemucsGraph(weights: weights, mode: mode) })
        else { return nil }
        self.graph = graph
        fft = try vDSP.DiscreteFourierTransform(count: 4096, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        inverse = try vDSP.DiscreteFourierTransform(count: 4096, direction: .inverse, transformType: .complexComplex, ofType: Float.self)
        window = (0..<4096).map { 0.5 * (1 - cos(Float($0) * (2 * Float.pi / 4096))) }
    }

    func predict(_ audio: [[Float]], start: Int, count: Int, progress: (Double) -> Void) throws -> [[Float]] {
        var time = [Float](repeating: 0, count: size * 2)
        for i in 0..<count {
            time[2*i] = audio[0][start+i]
            time[2*i+1] = audio[1][start+i]
        }
        var freq = [Float](repeating: 0, count: frameCount * bins * 4)
        let zero = [Float](repeating: 0, count: bins * 2)
        var real = zero, imag = zero, a = zero, b = zero
        for frame in 0..<frameCount {
            for channel in 0..<2 {
                for i in window.indices {
                    let position = abs(frame * hop - padding + i)
                    let index = position < size ? position : 2 * (size - 1) - position
                    real[i] = time[2 * index + channel] * window[i]
                }
                fft.transform(inputReal: real, inputImaginary: zero, outputReal: &a, outputImaginary: &b)
                for bin in 0..<bins {
                    let index = (frame * bins + bin) * 4 + channel * 2
                    freq[index] = a[bin] / 64
                    freq[index + 1] = b[bin] / 64
                }
            }
        }
        let f = normalize(&freq), t = normalize(&time)
        var planes = [[Float]]()
        try graph.predict(freq, time) { spectrum, waveform, pass in
            for stem in graph.heads {
                for channel in (2 * stem)...(2 * stem + 1) {
                    var values = [Float](repeating: 0, count: count)
                    for frame in 0..<frameCount {
                        let start = frame * hop - padding
                        if start >= count { break }
                        for bin in 0..<bins {
                            let index = (frame * bins + bin) * (graph.sourceCount * 4) + channel * 2
                            real[bin] = spectrum[index] * f.std + f.mean
                            imag[bin] = spectrum[index + 1] * f.std + f.mean
                            if bin > 0 {
                                real[2 * bins - bin] = real[bin]
                                imag[2 * bins - bin] = -imag[bin]
                            }
                        }
                        real[bins] = 0
                        imag[bins] = 0
                        imag[0] = 0
                        inverse.transform(inputReal: real, inputImaginary: imag, outputReal: &a, outputImaginary: &b)
                        // Four overlapping periodic Hann windows have squared sum
                        // 1.5, including the two implicit zero frames at each end.
                        for i in max(0, -start)..<min(2 * bins, count - start) {
                            values[start + i] += a[i] * window[i] / (64 * 1.5)
                        }
                    }
                    for i in values.indices { values[i] += waveform[graph.sourceCount * 2 * i + channel] * t.std + t.mean }
                    guard values.allSatisfy(\.isFinite) else {
                        throw StemFailure("Invalid samples from the GPU. Try the original engine.")
                    }
                    planes.append(values)
                }
            }
            progress(Double(pass + 1) / Double(graph.passes))
        }
        return planes
    }

    private func normalize(_ values: inout [Float]) -> (mean: Float, std: Float) {
        let mean = vDSP.mean(values)
        vDSP.add(-mean, values, result: &values)
        let std = sqrt(vDSP.sumOfSquares(values) / Float(values.count - 1))
        vDSP.divide(values, std + 1e-5, result: &values)
        return (mean, std)
    }
}
#endif

/// Both backends process one 44.1 kHz segment at a time. The original
/// library's internal overlap window drops the first and last samples of
/// longer clips, so perform the same overlap and rate conversion here.
enum DemucsSegments {
    static let size = 343_980  // 7.8 seconds at 44.1 kHz
    typealias Progress = @Sendable (Double) -> Void
    typealias Predict = ([[Float]], Int, Int, @escaping Progress) async throws -> [[Float]]

    static func separate(_ audio: [[Float]], rate: Int, channels: Int, predict: Predict,
                         progress: @escaping Progress) async throws -> [[Float]] {
        let frames = audio[0].count
        let length = (frames * 44100 + rate - 1) / rate
        let step = size * 3 / 4
        let chunks = 1 + (max(0, length - size) + step - 1) / step
        let input = Resampler(from: rate, to: 44100).apply(audio, count: length)
        let output = Resampler(from: 44100, to: rate)
        func segment(_ start: Int, _ count: Int, _ report: @escaping Progress) async throws -> [[Float]] {
            let values = try await predict(input, start, count, report)
            guard values.count == channels, values.allSatisfy({ $0.count == count }) else {
                throw StemFailure("The model returned incomplete audio.")
            }
            return values
        }
        if chunks == 1 {
            let planes = try await segment(0, length, progress)
            return output.apply(planes, count: frames)
        }
        var planes = Array(repeating: [Float](repeating: 0, count: length), count: channels)
        var sums = [Float](repeating: 0, count: length)
        for chunk in 0..<chunks {
            let offset = chunk * step
            let count = min(size, length - offset)
            let result = try await segment(offset, count) { fraction in
                progress((Double(chunk) + fraction) / Double(chunks))
            }
            // The outer samples have no neighbouring segment to contribute
            // to the sum. Start and end the triangle one step above zero.
            let peak = Float((count + 1) / 2)
            let weights = (0..<count).map { Float(min($0 + 1, count - $0)) / peak }
            for i in 0..<count { sums[offset + i] += weights[i] }
            for channel in planes.indices {
                planes[channel].withUnsafeMutableBufferPointer { dst in
                    let src = result[channel]
                    for i in 0..<count { dst[offset + i] += src[i] * weights[i] }
                }
            }
        }
        for channel in planes.indices {
            planes[channel].withUnsafeMutableBufferPointer { dst in
                for i in sums.indices { dst[i] /= sums[i] }
            }
        }
        return output.apply(planes, count: frames)
    }
}

/// Polyphase Hann-windowed sinc with the same cutoff and six zero crossings
/// as the original worker. Store only nonzero taps, even for unusual rates.
private struct Resampler {
    private let inputStep: Int
    private let outputStep: Int
    private let width: Int
    private let scale: Double

    init(from: Int, to: Int) {
        var a = from, b = to
        while b > 0 { (a, b) = (b, a % b) }
        inputStep = from / a
        outputStep = to / a
        scale = 0.99 * Double(min(from, to)) / Double(from)
        width = Int(ceil(6 / scale))
    }

    func apply(_ input: [[Float]], count: Int) -> [[Float]] {
        guard inputStep != outputStep else { return input }
        let phases = min(outputStep, count)
        let taps = 2 * width + 1
        var table = [Float]()
        var starts = [Int]()
        table.reserveCapacity(phases * taps)
        for phase in 0..<phases {
            let center = Double(Float(phase) / Float(outputStep)) * Double(inputStep)
            // Use the exact integer position for indexing, even when the
            // model's float phase rounds up at the end of a block.
            let origin = phase * inputStep / outputStep
            let first = origin - width
            starts.append(origin)
            for tap in 0..<taps {
                let x = (Double(first + tap) - center) * scale
                let a = x * .pi, h = cos(a / 12)
                table.append(abs(x) >= 6 ? 0 : Float(scale * h * h * (a == 0 ? 1 : sin(a) / a)))
            }
        }
        // Visit consecutive frames together instead of streaming through the
        // entire recording once per phase (160 passes at 44.1 → 48 kHz).
        return input.map { plane in
            let padding = [Float](repeating: 0, count: width)
            let source = padding + plane + padding
            var result = [Float](repeating: 0, count: count)
            var pos = 0
            for block in stride(from: 0, to: count, by: outputStep) {
                for phase in 0..<min(phases, count - block) {
                    let start = pos + starts[phase]
                    var sum: Float = 0
                    for j in 0..<taps { sum += source[start + j] * table[phase * taps + j] }
                    result[block + phase] = sum
                }
                pos += inputStep
            }
            return result
        }
    }
}
