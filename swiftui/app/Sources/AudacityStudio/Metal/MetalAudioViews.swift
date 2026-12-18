import SwiftUI
import AppKit
import Metal
import MetalKit
import simd

// ============================================================================
// Shared Metal Pipeline Context (compiles AudioShaders.metal once on Apple Silicon)
// ============================================================================

@MainActor
final class MetalAudioContext {
    static let shared = MetalAudioContext()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let waveformPipeline: MTLRenderPipelineState?
    let spectrogramPipeline: MTLRenderPipelineState?

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            device = nil
            commandQueue = nil
            waveformPipeline = nil
            spectrogramPipeline = nil
            return
        }
        device = dev
        commandQueue = queue

        // Load compiled metallib or compile AudioShaders.metal source cleanly (both SPM and .app bundle)
        var library: MTLLibrary? = nil
        if let url = Bundle.module.url(forResource: "AudioShaders", withExtension: "metal"),
           let src = try? String(contentsOf: url, encoding: .utf8) {
            library = try? dev.makeLibrary(source: src, options: nil)
        }
        if library == nil {
            library = try? dev.makeDefaultLibrary(bundle: Bundle.module)
        }
        if library == nil, let resURL = Bundle.main.resourceURL {
            let candidates = [
                resURL.appendingPathComponent("AudacityStudio_AudacityStudio.bundle/Contents/Resources/default.metallib"),
                resURL.appendingPathComponent("AudacityStudio_AudacityStudio.bundle/default.metallib"),
                resURL.appendingPathComponent("default.metallib")
            ]
            for c in candidates where FileManager.default.fileExists(atPath: c.path) {
                if let lib = try? dev.makeLibrary(URL: c) {
                    library = lib
                    break
                }
            }
        }

        guard let lib = library,
              let vertFn = lib.makeFunction(name: "fullscreen_quad_vertex"),
              let waveFn = lib.makeFunction(name: "waveform_fragment"),
              let specFn = lib.makeFunction(name: "spectrogram_fragment") else {
            fputs("[AudacityStudio] Warning: Failed to initialize Metal shader library\n", stderr)
            waveformPipeline = nil
            spectrogramPipeline = nil
            return
        }

        let wfDesc = MTLRenderPipelineDescriptor()
        wfDesc.vertexFunction = vertFn
        wfDesc.fragmentFunction = waveFn
        wfDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        waveformPipeline = try? dev.makeRenderPipelineState(descriptor: wfDesc)

        let spDesc = MTLRenderPipelineDescriptor()
        spDesc.vertexFunction = vertFn
        spDesc.fragmentFunction = specFn
        spDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        spectrogramPipeline = try? dev.makeRenderPipelineState(descriptor: spDesc)
    }
}

private struct WaveformUniforms {
    var peakColor: SIMD4<Float>
    var rmsColor: SIMD4<Float>
    var bgColor: SIMD4<Float>
    var zeroLineColor: SIMD4<Float>
    var columnCount: UInt32
    var gainScale: Float
    var fadeInFrac: Float
    var fadeOutFrac: Float
}

private struct SpectrogramUniforms {
    var colormap: Int32
    var contrast: Float
    var brightness: Float
    var selX0: Float
    var selX1: Float
    var selY0: Float
    var selY1: Float
    var hasSelection: Int32
}

private func colorToSIMD4(_ color: Color, alpha: Float = 1.0) -> SIMD4<Float> {
    let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.cyan
    return SIMD4<Float>(Float(ns.redComponent), Float(ns.greenComponent), Float(ns.blueComponent), alpha)
}

// ============================================================================
// Metal GPU Waveform View (120fps anti-aliased Peak + RMS renderer)
// ============================================================================

struct MetalWaveformView: NSViewRepresentable {
    let peaks: [Float]          // interleaved [min, max, rms, ...]
    let accentColor: Color
    let backgroundColor: Color
    var gainScale: Float = 1.0
    var fadeInFraction: Float = 0.0
    var fadeOutFraction: Float = 0.0

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MetalAudioContext.shared.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.08, green: 0.095, blue: 0.115, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.layer?.isOpaque = true
        view.delegate = context.coordinator
        context.coordinator.update(
            peaks: peaks,
            accent: accentColor,
            bg: backgroundColor,
            gain: gainScale,
            fadeIn: fadeInFraction,
            fadeOut: fadeOutFraction
        )
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.update(
            peaks: peaks,
            accent: accentColor,
            bg: backgroundColor,
            gain: gainScale,
            fadeIn: fadeInFraction,
            fadeOut: fadeOutFraction
        )
        nsView.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private var peakBuffer: MTLBuffer?
        private var columnCount: UInt32 = 0
        private var uniforms = WaveformUniforms(
            peakColor: SIMD4(0.15, 0.85, 0.68, 0.82),
            rmsColor: SIMD4(0.32, 0.96, 0.82, 0.96),
            bgColor: SIMD4(0.08, 0.10, 0.12, 1.0),
            zeroLineColor: SIMD4(1, 1, 1, 0.14),
            columnCount: 0,
            gainScale: 1.0,
            fadeInFrac: 0.0,
            fadeOutFrac: 0.0
        )
        private var lastHash: Int = 0

        func update(peaks: [Float], accent: Color, bg: Color, gain: Float, fadeIn: Float, fadeOut: Float) {
            let base = colorToSIMD4(accent, alpha: 0.78)
            let rms = SIMD4<Float>(min(1, base.x * 1.25 + 0.12), min(1, base.y * 1.2 + 0.12), min(1, base.z * 1.2 + 0.12), 0.95)
            uniforms.peakColor = base
            uniforms.rmsColor = rms
            uniforms.bgColor = colorToSIMD4(bg, alpha: 1.0)
            uniforms.zeroLineColor = SIMD4<Float>(base.x, base.y, base.z, 0.25)
            uniforms.gainScale = gain
            uniforms.fadeInFrac = fadeIn
            uniforms.fadeOutFrac = fadeOut

            let cols = UInt32(peaks.count / 3)
            uniforms.columnCount = cols

            var hasher = Hasher()
            hasher.combine(peaks.count)
            if let f = peaks.first { hasher.combine(f.bitPattern) }
            if let l = peaks.last { hasher.combine(l.bitPattern) }
            if peaks.count > 6 { hasher.combine(peaks[peaks.count / 2].bitPattern) }
            let h = hasher.finalize()

            if h != lastHash || peakBuffer == nil {
                lastHash = h
                columnCount = cols
                if let dev = MetalAudioContext.shared.device, !peaks.isEmpty {
                    peakBuffer = dev.makeBuffer(bytes: peaks, length: peaks.count * MemoryLayout<Float>.stride, options: .storageModeShared)
                }
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard let pipe = MetalAudioContext.shared.waveformPipeline,
                  let queue = MetalAudioContext.shared.commandQueue,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }

            enc.setRenderPipelineState(pipe)
            if let buf = peakBuffer, columnCount > 0 {
                enc.setFragmentBuffer(buf, offset: 0, index: 0)
            } else {
                var dummy: Float = 0
                enc.setFragmentBytes(&dummy, length: MemoryLayout<Float>.stride, index: 0)
            }
            var u = uniforms
            enc.setFragmentBytes(&u, length: MemoryLayout<WaveformUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

// ============================================================================
// Metal GPU Spectral Frequency Display (Adobe Audition Magma/Thermal STFT)
// ============================================================================

struct MetalSpectrogramView: NSViewRepresentable {
    let pixels: [Float]
    let texWidth: Int
    let texHeight: Int
    var colormap: Int = 0
    var selectionNormalized: CGRect? = nil // x: 0..1, y: 0..1 (0=bottom low freq, 1=top high freq)

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MetalAudioContext.shared.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.04, green: 0.045, blue: 0.06, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.update(pixels: pixels, w: texWidth, h: texHeight, colormap: colormap, selection: selectionNormalized)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.update(pixels: pixels, w: texWidth, h: texHeight, colormap: colormap, selection: selectionNormalized)
        nsView.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private var texture: MTLTexture?
        private var lastKey: Int = 0
        private var uniforms = SpectrogramUniforms(
            colormap: 0, contrast: 1.15, brightness: 0.04,
            selX0: 0, selX1: 0, selY0: 0, selY1: 0, hasSelection: 0
        )

        func update(pixels: [Float], w: Int, h: Int, colormap: Int, selection: CGRect?) {
            uniforms.colormap = Int32(colormap)
            if let s = selection {
                uniforms.hasSelection = 1
                uniforms.selX0 = Float(s.minX)
                uniforms.selX1 = Float(s.maxX)
                uniforms.selY0 = Float(s.minY)
                uniforms.selY1 = Float(s.maxY)
            } else {
                uniforms.hasSelection = 0
            }

            guard w > 0, h > 0, pixels.count >= w * h,
                  let dev = MetalAudioContext.shared.device else { return }

            var hasher = Hasher()
            hasher.combine(w); hasher.combine(h); hasher.combine(pixels.count)
            if let f = pixels.first { hasher.combine(f.bitPattern) }
            hasher.combine(pixels[pixels.count / 2].bitPattern)
            let key = hasher.finalize()

            if key != lastKey || texture == nil || texture?.width != w || texture?.height != h {
                lastKey = key
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
                desc.usage = [.shaderRead]
                if let tex = dev.makeTexture(descriptor: desc) {
                    pixels.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            tex.replace(
                                region: MTLRegionMake2D(0, 0, w, h),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: w * MemoryLayout<Float>.stride
                            )
                        }
                    }
                    texture = tex
                }
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard let pipe = MetalAudioContext.shared.spectrogramPipeline,
                  let queue = MetalAudioContext.shared.commandQueue,
                  let tex = texture,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }

            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(tex, index: 0)
            var u = uniforms
            enc.setFragmentBytes(&u, length: MemoryLayout<SpectrogramUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

// ============================================================================
// Pro Studio Hardware Controls: Rotary Knob & Multi-Zone dB Level Meter
// ============================================================================

struct StudioRotaryKnob: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var defaultValue: Double = 0.0
    var accent: Color = StudioTheme.auditionCyan
    var size: CGFloat = 28
    var label: String? = nil
    var onEditingEnd: (() -> Void)? = nil

    @State private var dragStartVal: Double? = nil

    private var normalized: Double {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return max(0, min(1, (value - range.lowerBound) / span))
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                // Track arc (-135 deg to +135 deg)
                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(90))

                // Active arc
                if range.lowerBound < 0 && range.upperBound > 0 {
                    // Bipolar pan/gain arc centered at 0.5
                    let center = (0.0 - range.lowerBound) / (range.upperBound - range.lowerBound)
                    let lo = min(center, normalized)
                    let hi = max(center, normalized)
                    Circle()
                        .trim(from: 0.125 + lo * 0.75, to: 0.125 + hi * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(90))
                } else {
                    Circle()
                        .trim(from: 0.125, to: 0.125 + normalized * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(90))
                }

                // Brushed dial cap
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(white: 0.28), Color(white: 0.13)],
                            center: .topLeading,
                            startRadius: 1,
                            endRadius: size * 0.6
                        )
                    )
                    .padding(4)
                    .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 0.75).padding(4))

                // Pointer notch
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 1.6, height: size * 0.26)
                    .offset(y: -size * 0.19)
                    .rotationEffect(.degrees(-135 + normalized * 270))
            }
            .frame(width: size, height: size)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStartVal == nil { dragStartVal = value }
                        let delta = Double(-g.translation.height) / 110.0 * (range.upperBound - range.lowerBound)
                        value = max(range.lowerBound, min(range.upperBound, (dragStartVal ?? value) + delta))
                    }
                    .onEnded { _ in
                        dragStartVal = nil
                        onEditingEnd?()
                    }
            )
            .onTapGesture(count: 2) {
                value = defaultValue
                onEditingEnd?()
            }

            if let label {
                Text(label)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(1)
            }
        }
    }
}

struct StudioLevelMeter: View {
    let peakL: Float
    let peakR: Float
    var rmsL: Float = -120
    var rmsR: Float = -120
    var holdL: Float = -120
    var holdR: Float = -120
    var vertical: Bool = true
    var showScale: Bool = false

    private func dbToNorm(_ db: Float) -> CGFloat {
        // Calibrated studio meter scale: -60 dB .. 0 dB
        let clamped = max(-60.0, min(0.0, db))
        return CGFloat((clamped + 60.0) / 60.0)
    }

    var body: some View {
        if vertical {
            HStack(spacing: 2) {
                meterColumn(peak: peakL, rms: rmsL, hold: holdL)
                meterColumn(peak: peakR, rms: rmsR, hold: holdR)
                if showScale {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(["0", "-6", "-12", "-24", "-48", "-∞"], id: \.self) { t in
                            Text(t)
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                            if t != "-∞" { Spacer(minLength: 0) }
                        }
                    }
                    .frame(width: 22)
                }
            }
        } else {
            VStack(spacing: 2) {
                meterRow(peak: peakL, hold: holdL)
                meterRow(peak: peakR, hold: holdR)
            }
        }
    }

    private func meterColumn(peak: Float, rms: Float, hold: Float) -> some View {
        GeometryReader { geo in
            let pFrac = dbToNorm(peak)
            let hFrac = dbToNorm(hold)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.black.opacity(0.65))

                // Gradient bar clipped to peak height
                LinearGradient(
                    stops: [
                        .init(color: StudioTheme.meterGreen, location: 0.0),
                        .init(color: StudioTheme.meterGreen, location: 0.72),
                        .init(color: StudioTheme.meterYellow, location: 0.88),
                        .init(color: StudioTheme.meterRed, location: 1.0)
                    ],
                    startPoint: .bottom,
                    endPoint: .top
                )
                .frame(height: max(0, geo.size.height * pFrac))
                .clipShape(RoundedRectangle(cornerRadius: 1.5))

                // Peak hold marker
                if hold > -58 {
                    Rectangle()
                        .fill(hold >= -1 ? StudioTheme.meterRed : Color.white.opacity(0.9))
                        .frame(height: 1.5)
                        .offset(y: -geo.size.height * hFrac + 1)
                }
            }
        }
    }

    private func meterRow(peak: Float, hold: Float) -> some View {
        GeometryReader { geo in
            let pFrac = dbToNorm(peak)
            let hFrac = dbToNorm(hold)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.black.opacity(0.65))
                LinearGradient(
                    stops: [
                        .init(color: StudioTheme.meterGreen, location: 0.0),
                        .init(color: StudioTheme.meterGreen, location: 0.72),
                        .init(color: StudioTheme.meterYellow, location: 0.88),
                        .init(color: StudioTheme.meterRed, location: 1.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: max(0, geo.size.width * pFrac))
                .clipShape(RoundedRectangle(cornerRadius: 1.5))

                if hold > -58 {
                    Rectangle()
                        .fill(hold >= -1 ? StudioTheme.meterRed : Color.white.opacity(0.9))
                        .frame(width: 2)
                        .offset(x: geo.size.width * hFrac - 1)
                }
            }
        }
    }
}
