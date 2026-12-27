#if arch(arm64)
import CryptoKit
import Demucs
import Foundation
import MetalPerformanceShadersGraph
import StemKit

// Demucs 0.1.0 ships three different checkpoint layouts. Pin the exact files
// before interpreting their tensor offsets. Updated models use the SDK loader.
private struct Checkpoint {
    let sources: Int
    let prefixes: [String]
    let heads: [Int]

    init?(mode: StemMode, data: Data) {
        let order: [StemKind] = [.drums, .bass, .other, .vocals, .guitar, .piano]
        let requested = mode.nativeOrder.compactMap { order.firstIndex(of: $0) }
        guard !requested.isEmpty, requested.count == mode.nativeOrder.count else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        switch (mode.model, digest) {
        case (.sixStem, "f56fe666f0bbf3a645764856ed90f8c5dd8cf4430b1d9649b94e29ec45aa9057"):
            sources = 6
            prefixes = ["5c90dfd2"]
        case (.fourStem, "8193504cdfb3943adaf039b8acb524a46e87ebf232c383ac7a32c80a6578423e"):
            sources = 4
            prefixes = ["955717e8"]
        case (.fineTuned, "255c2650d26537ce4887c9c4cf08c6d4896fad2fecc0b78dc5b875b117bcc575"):
            // Each fine-tuned model predicts four sources. Keep head i from
            // model i, in editor order. Vocals alone loads just the last model.
            let signatures = ["f7e0c4bc", "d12395a8", "92cfc3b6", "04573f0d"]
            guard requested.allSatisfy(signatures.indices.contains) else { return nil }
            sources = 4
            prefixes = requested.map { signatures[$0] }
        default: return nil
        }
        heads = requested
        guard requested.allSatisfy({ $0 < sources }) else { return nil }
    }
}

// Compile one network per clip. Fine-tuned passes share the graph and inputs,
// switching the parameter buffers and selected output head on the same queue.
final class DemucsGraph {
    private typealias Tensor = MPSGraphTensor
    private let graph = MPSGraph()
    private let queue: MTLCommandQueue
    private let device: MPSGraphDevice
    private let spectrum: Tensor
    private let samples: Tensor
    private let outputs: [Tensor]
    private let feeds: [[Tensor: MPSGraphTensorData]]
    let heads: [Int]
    let sourceCount: Int
    var passes: Int { feeds.count }
    static let length = DemucsSegments.size
    static let frames = 336       // ceil(length / 1024)
    static let bins = 2048        // omit Nyquist

    init?(weights url: URL, mode: StemMode) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let model = Checkpoint(mode: mode, data: data),
              let gpu = MTLCreateSystemDefaultDevice(), let commands = gpu.makeCommandQueue() else { return nil }
        queue = commands
        let device = MPSGraphDevice(mtlDevice: gpu)
        self.device = device
        let offset = 8 + data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt64.self)) }
        let header = try JSONSerialization.jsonObject(with: data[8..<offset]) as! [String: Any]
        var tensors = [String: Tensor]()
        var passes = Array(repeating: [Tensor: MPSGraphTensorData](), count: model.prefixes.count)
        for (pass, prefix) in model.prefixes.enumerated() {
            for (key, item) in header where key.hasPrefix(prefix + ".") {
                let name = String(key.dropFirst(prefix.count + 1))
                let info = item as! [String: Any]
                let range = info["data_offsets"] as! [Int]
                var shape = info["shape"] as! [NSNumber]
                if shape.count == 3 { shape.insert(1, at: 2) } // temporal kernels as 1 x W
                let values = data.withUnsafeBytes { bytes in
                    bytes[(offset + range[0])..<(offset + range[1])].bindMemory(to: Float16.self).map(Float.init)
                }
                let buffer = values.withUnsafeBytes { Data($0) }
                if passes.count == 1 {
                    tensors[name] = graph.constant(buffer, shape: shape, dataType: .float32)
                } else {
                    let input = tensors[name] ?? graph.placeholder(shape: shape, dataType: .float32, name: name)
                    tensors[name] = input
                    passes[pass][input] = MPSGraphTensorData(device: device, data: buffer, shape: shape, dataType: .float32)
                }
            }
        }
        let layers = Layers(graph: graph, weights: tensors, sources: model.sources)
        spectrum = graph.placeholder(shape: [1, 336, 2048, 4], dataType: .float32, name: "spectrum")
        samples = graph.placeholder(shape: [1, 1, 343980, 2], dataType: .float32, name: "stereo")
        let result = layers.network(spectrum, samples)
        if model.heads.count == 1 || passes.count > 1 {
            // Select just the requested stereo pair before GPU readback.
            let index = graph.placeholder(shape: [1], dataType: .int32, name: "source")
            for pass in passes.indices {
                let value = [Int32(model.heads[pass])].withUnsafeBytes { Data($0) }
                passes[pass][index] = MPSGraphTensorData(device: device, data: value, shape: [1], dataType: .int32)
            }
            let graph = self.graph
            outputs = result.enumerated().map { i, tensor in
                let split = graph.reshape(tensor, shape: [-1, NSNumber(value: model.sources), i == 0 ? 4 : 2], name: nil)
                return graph.gather(withUpdatesTensor: split, indicesTensor: index, axis: 1, batchDimensions: 0, name: nil)
            }
            heads = [0]
            sourceCount = 1
        } else {
            outputs = result
            heads = model.heads
            sourceCount = model.sources
        }
        self.feeds = passes
    }

    func predict(_ frequency: [Float], _ time: [Float], consume: ([Float], [Float], Int) throws -> Void) throws {
        func input(_ values: [Float], _ tensor: Tensor) -> MPSGraphTensorData {
            values.withUnsafeBytes {
                MPSGraphTensorData(device: device, data: Data($0), shape: tensor.shape!, dataType: .float32)
            }
        }
        let f = input(frequency, spectrum), t = input(time, samples)
        for (pass, weights) in feeds.enumerated() {
            try autoreleasepool {
                var inputs = weights
                inputs[spectrum] = f
                inputs[samples] = t
                let result = graph.run(with: queue, feeds: inputs, targetTensors: outputs, targetOperations: nil)
                func read(_ tensor: Tensor, count: Int) throws -> [Float] {
                    guard let value = result[tensor], value.shape.reduce(1, { $0 * $1.intValue }) == count else {
                        throw StemFailure("The GPU returned incomplete stems. Try the original engine.")
                    }
                    var values = [Float](repeating: 0, count: count)
                    values.withUnsafeMutableBytes { value.mpsndarray().readBytes($0.baseAddress!, strideBytes: nil) }
                    return values
                }
                try consume(read(outputs[0], count: Self.frames * Self.bins * sourceCount * 4),
                            read(outputs[1], count: Self.length * sourceCount * 2), pass)
            }
        }
    }
}

private struct Layers {
    typealias Tensor = MPSGraphTensor
    let graph: MPSGraph
    let weights: [String: Tensor]
    let sources: Int
    private var width: Int { sources == 6 ? 384 : 512 }

    private func add(_ x: Tensor, _ y: Tensor) -> Tensor { graph.addition(x, y, name: nil) }
    private func mul(_ x: Tensor, _ y: Tensor) -> Tensor { graph.multiplication(x, y, name: nil) }
    private func scale(_ x: Tensor, _ k: Double) -> Tensor { mul(x, graph.constant(k, dataType: .float32)) }
    private func reshape(_ x: Tensor, _ shape: [NSNumber]) -> Tensor { graph.reshape(x, shape: shape, name: nil) }
    private func swap(_ x: Tensor) -> Tensor { graph.transpose(x, permutation: [0, 2, 1, 3], name: nil) }
    private func gelu(_ x: Tensor) -> Tensor {
        let erf = graph.erf(with: scale(x, 1 / sqrt(2)), name: nil)
        return mul(scale(x, 0.5), add(erf, graph.constant(1, dataType: .float32)))
    }

    private func glu(_ x: Tensor) -> Tensor {
        let parts = graph.split(x, numSplits: 2, axis: 3, name: nil)
        return mul(parts[0], graph.sigmoid(with: parts[1], name: nil))
    }

    private func norm(_ x: Tensor, _ key: String, axes: [NSNumber]) -> Tensor {
        let mean, variance: Tensor
        if axes.count == 2 && x.shape![axes[0].intValue].intValue > 1024 {
            // A single Metal reduction over millions of values can return
            // different statistics for the same audio. Each row has the same
            // width, so reducing channels first preserves the group average.
            func average(_ values: Tensor) -> Tensor {
                let rows = graph.mean(of: values, axes: [axes[1]], name: nil)
                return graph.mean(of: rows, axes: [axes[0]], name: nil)
            }
            mean = average(x)
            let centered = graph.subtraction(x, mean, name: nil)
            variance = average(mul(centered, centered))
        } else {
            mean = graph.mean(of: x, axes: axes, name: nil)
            variance = graph.variance(of: x, mean: mean, axes: axes, name: nil)
        }
        return graph.normalize(x, mean: mean, variance: variance, gamma: weights[key + ".weight"]!,
                               beta: weights[key + ".bias"]!, epsilon: 1e-5, name: nil)
    }

    // NHWC means temporal convolutions and group norms work independently
    // on every frequency band, without shuffling features between layers.
    private func conv(_ x: Tensor, _ key: String, dilation: Int = 1, output: [NSNumber]? = nil) -> Tensor {
        let w = weights[key + ".weight"]!
        let height = w.shape![2].intValue, width = w.shape![3].intValue
        let sx = width == 8 ? 4 : 1, sy = height == 8 ? 4 : 1
        let px = width == 8 ? 2 : width / 2 * dilation, py = height == 8 ? 2 : height / 2
        let length = (output ?? x.shape!)[2].intValue
        let pad = (sx - length % sx) % sx
        let desc = MPSGraphConvolution2DOpDescriptor(strideInX: sx, strideInY: sy, dilationRateInX: dilation,
            dilationRateInY: 1, groups: 1, paddingLeft: px, paddingRight: px + pad, paddingTop: py,
            paddingBottom: py, paddingStyle: .explicit, dataLayout: .NHWC, weightsLayout: .OIHW)!
        let result: Tensor
        if let output {
            result = graph.convolutionTranspose2D(x, weights: w, outputShape: output, descriptor: desc, name: nil)
        } else {
            result = graph.convolution2D(x, weights: w, descriptor: desc, name: nil)
        }
        return add(result, weights[key + ".bias"]!)
    }

    private func residual(_ input: Tensor, _ key: String) -> Tensor {
        var x = input
        for i in 0...1 {
            let layer = key + ".dconv.layers.\(i)."
            let y = gelu(norm(conv(x, layer + "0", dilation: i + 1), layer + "1", axes: [2, 3]))
            let z = glu(norm(conv(y, layer + "3"), layer + "4", axes: [2, 3]))
            x = add(x, mul(z, weights[layer + "6.scale"]!))
        }
        return x
    }

    private func encode(_ input: Tensor, _ prefix: String) -> [Tensor] {
        var x = input
        var skips = [Tensor]()
        for i in 0..<4 {
            let key = prefix + "encoder.\(i)"
            let y = residual(gelu(conv(x, key + ".conv")), key)
            x = glu(conv(y, key + ".rewrite"))
            if i == 0 && prefix.isEmpty {
                let embedding = reshape(weights["freq_emb.embedding.weight"]!, [1, 512, 1, 48])
                x = add(x, scale(embedding, 2)) // ScaledEmbedding × 10, then × 0.2
            }
            skips.append(x)
        }
        return skips
    }

    private func decode(_ input: Tensor, _ prefix: String, skips: [Tensor], shape: [NSNumber]) -> Tensor {
        var x = input
        for i in 0..<4 {
            let key = prefix + "decoder.\(i)"
            x = residual(glu(conv(add(x, skips[3 - i]), key + ".rewrite")), key)
            x = conv(x, key + ".conv_tr", output: i == 3 ? shape : skips[2 - i].shape!)
            if i < 3 { x = gelu(x) }
        }
        return x
    }

    private func positions(spectral: Bool) -> Tensor {
        let count = spectral ? 2688 : 1344
        let half = width / 2, quarter = half / 2
        var values = [Float](repeating: 0, count: count * width)
        for i in 0..<half {
            let step = exp(-2 * Float(i % quarter) * log(Float(10000)) / Float(half))
            let divisor = pow(Float(10000), Float(i) / Float(half - 1))
            for row in 0..<count {
                let index = row * width
                if spectral {
                    let angle = Float(i < quarter ? row / 8 : row % 8) * step
                    values[index + 2 * i] = sin(angle)
                    values[index + 2 * i + 1] = cos(angle)
                } else {
                    let angle = Float(row) / divisor
                    values[index + i] = cos(angle)
                    values[index + half + i] = sin(angle)
                }
            }
        }
        return graph.constant(values.withUnsafeBytes { Data($0) }, shape: [1, NSNumber(value: count), NSNumber(value: width)], dataType: .float32)
    }

    private func linear(_ x: Tensor, _ weight: Tensor, _ bias: Tensor) -> Tensor {
        let w = graph.transpose(weight, permutation: [1, 0], name: nil)
        return add(graph.matrixMultiplication(primary: x, secondary: w, name: nil), bias)
    }

    private func dense(_ x: Tensor, _ name: String) -> Tensor {
        linear(x, weights[name + ".weight"]!, weights[name + ".bias"]!)
    }

    private func attention(_ x: Tensor, context: Tensor?, key: String) -> Tensor {
        let headSize = width / 8
        let q = norm(x, key + ".norm1", axes: [2])
        let kv = context.map { norm($0, key + ".norm2", axes: [2]) } ?? q
        let name = key + (context == nil ? ".self_attn." : ".cross_attn.")
        let w = graph.split(weights[name + "in_proj_weight"]!, numSplits: 3, axis: 0, name: nil)
        let b = graph.split(weights[name + "in_proj_bias"]!, numSplits: 3, axis: 0, name: nil)
        func heads(_ tensor: Tensor, _ i: Int) -> Tensor {
            swap(reshape(linear(tensor, w[i], b[i]), [1, -1, 8, NSNumber(value: headSize)]))
        }
        let query = heads(q, 0), k = heads(kv, 1), v = heads(kv, 2)
        let mix: Tensor
        if #available(macOS 15, *) {
            mix = graph.scaledDotProductAttention(query: query, key: k, value: v, scale: 1 / sqrt(Float(headSize)), name: nil)
        } else {
            let kt = graph.transpose(k, permutation: [0, 1, 3, 2], name: nil)
            let scores = graph.matrixMultiplication(primary: query, secondary: kt, name: nil)
            let probs = graph.softMax(with: scale(scores, 1 / sqrt(Double(headSize))), axis: 3, name: nil)
            mix = graph.matrixMultiplication(primary: probs, secondary: v, name: nil)
        }
        let projection = dense(reshape(swap(mix), [1, -1, NSNumber(value: width)]), name + "out_proj")
        let y = add(x, mul(projection, weights[key + ".gamma_1.scale"]!))
        let z = norm(y, key + (context == nil ? ".norm2" : ".norm3"), axes: [2])
        let update = dense(gelu(dense(z, key + ".linear1")), key + ".linear2")
        return norm(add(y, mul(update, weights[key + ".gamma_2.scale"]!)), key + ".norm_out", axes: [1, 2])
    }

    func network(_ spectrum: Tensor, _ samples: Tensor) -> [Tensor] {
        let f = encode(swap(spectrum), ""), t = encode(samples, "t")
        let key = "crosstransformer."
        let channels = NSNumber(value: width)
        // Four-source checkpoints project both encoder streams to 512
        // transformer channels, then back to 384 for the decoder skips.
        func project(_ x: Tensor, _ name: String) -> Tensor {
            sources == 6 ? x : conv(x, "channel_" + name)
        }
        let fIn = project(f[3], "upsampler")
        let tIn = project(t[3], "upsampler_t")
        var freq = add(norm(reshape(swap(fIn), [1, 2688, channels]), key + "norm_in", axes: [2]), positions(spectral: true))
        var time = add(norm(reshape(tIn, [1, 1344, channels]), key + "norm_in_t", axes: [2]), positions(spectral: false))
        for layer in 0..<5 {
            let cross = layer % 2 == 1
            let previous = freq
            freq = attention(freq, context: cross ? time : nil, key: key + "layers.\(layer)")
            time = attention(time, context: cross ? previous : nil, key: key + "layers_t.\(layer)")
        }
        let fOut = project(swap(reshape(freq, [1, 336, 8, channels])), "downsampler")
        let tOut = project(reshape(time, [1, 1, 1344, channels]), "downsampler_t")
        let freqOut = decode(fOut, "", skips: f, shape: [1, 2048, 336, NSNumber(value: sources * 4)])
        let timeOut = decode(tOut, "t", skips: t, shape: [1, 1, 343980, NSNumber(value: sources * 2)])
        return [swap(freqOut), timeOut]
    }
}
#endif
