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
    let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemTeal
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
        view.clearColor = MTLClearColor(red: 0.065, green: 0.065, blue: 0.072, alpha: 1.0)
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
            peakColor: SIMD4(0.20, 0.72, 0.64, 0.74),
            rmsColor: SIMD4(0.38, 0.88, 0.82, 0.92),
            bgColor: SIMD4(0.065, 0.065, 0.072, 1.0),
            zeroLineColor: SIMD4(1, 1, 1, 0.14),
            columnCount: 0,
            gainScale: 1.0,
            fadeInFrac: 0.0,
            fadeOutFrac: 0.0
        )
        private var lastHash: Int = 0

        func update(peaks: [Float], accent: Color, bg: Color, gain: Float, fadeIn: Float, fadeOut: Float) {
            let base = colorToSIMD4(accent, alpha: 0.72)
            let rms = SIMD4<Float>(
                min(1, base.x * 1.18 + 0.16),
                min(1, base.y * 1.18 + 0.16),
                min(1, base.z * 1.18 + 0.16),
                0.92
            )
            uniforms.peakColor = base
            uniforms.rmsColor = rms
            uniforms.bgColor = colorToSIMD4(bg, alpha: 1.0)
            uniforms.zeroLineColor = SIMD4<Float>(base.x * 0.7 + 0.3, base.y * 0.7 + 0.3, base.z * 0.7 + 0.3, 0.25)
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
// Metal GPU Spectral Frequency Display
// ============================================================================

struct MetalSpectrogramView: NSViewRepresentable {
    let pixels: [Float]
    let texWidth: Int
    let texHeight: Int
    var colormap: Int = 0
    var selectionNormalized: CGRect? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MetalAudioContext.shared.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1.0)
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
// Machined Apple Pro Hardware Controls: Precision Rotary Dial & Segmented dB Meter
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
    @State private var isHovering: Bool = false

    private var normalized: Double {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return max(0, min(1, (value - range.lowerBound) / span))
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                // Recessed outer dial ring track (-135° .. +135°)
                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.black.opacity(0.65), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                    .rotationEffect(.degrees(90))

                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.white.opacity(0.11), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    .rotationEffect(.degrees(90))

                // Active arc
                if range.lowerBound < 0 && range.upperBound > 0 {
                    let center = (0.0 - range.lowerBound) / (range.upperBound - range.lowerBound)
                    let lo = min(center, normalized)
                    let hi = max(center, normalized)
                    Circle()
                        .trim(from: 0.125 + lo * 0.75, to: 0.125 + hi * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(90))
                } else {
                    Circle()
                        .trim(from: 0.125, to: 0.125 + normalized * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(90))
                }

                // Brushed anodized aluminum dial cap (double-bezel)
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(white: 0.27),
                                Color(white: 0.17),
                                Color(white: 0.31),
                                Color(white: 0.15),
                                Color(white: 0.27)
                            ],
                            center: .center
                        )
                    )
                    .padding(3.5)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(isHovering ? 0.34 : 0.22), Color.black.opacity(0.75)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.85
                            )
                            .padding(3.5)
                    )
                    .shadow(color: .black.opacity(0.55), radius: 2, y: 1)

                // Etched pointer line
                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 1.5, height: size * 0.24)
                    .offset(y: -size * 0.20)
                    .rotationEffect(.degrees(-135 + normalized * 270))
            }
            .frame(width: size, height: size)
            .onHover { isHovering = $0 }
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
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioTheme.textMuted)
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
        let clamped = max(-60.0, min(0.0, db))
        return CGFloat((clamped + 60.0) / 60.0)
    }

    var body: some View {
        if vertical {
            HStack(spacing: 2) {
                meterColumn(peak: peakL, hold: holdL)
                meterColumn(peak: peakR, hold: holdR)
                if showScale {
                    let ticks = ["0", "-6", "-12", "-24", "-48", "-∞"]
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(ticks.enumerated()), id: \.offset) { idx, t in
                            Text(t)
                                .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                            if idx < ticks.count - 1 { Spacer(minLength: 0) }
                        }
                    }
                    .frame(width: 20)
                }
            }
        } else {
            VStack(spacing: 2) {
                meterRow(peak: peakL, hold: holdL)
                meterRow(peak: peakR, hold: holdR)
            }
        }
    }

    private func meterColumn(peak: Float, hold: Float) -> some View {
        GeometryReader { geo in
            let pFrac = dbToNorm(peak)
            let hFrac = dbToNorm(hold)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.black.opacity(0.75))
                    .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).stroke(Color.white.opacity(0.06), lineWidth: 0.5))

                // Logic Pro / Final Cut Pro smooth studio gradient bar
                LinearGradient(
                    stops: [
                        .init(color: StudioTheme.meterGreen, location: 0.0),
                        .init(color: StudioTheme.meterGreen, location: 0.70),
                        .init(color: StudioTheme.meterYellow, location: 0.87),
                        .init(color: StudioTheme.meterRed, location: 1.0)
                    ],
                    startPoint: .bottom,
                    endPoint: .top
                )
                .frame(height: max(0, geo.size.height * pFrac))
                .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))

                // Subtle segmented LED overlay slits
                Canvas { ctx, sz in
                    var y: CGFloat = 3
                    while y < sz.height {
                        ctx.fill(Path(CGRect(x: 0, y: y, width: sz.width, height: 1)), with: .color(.black.opacity(0.32)))
                        y += 4
                    }
                }
                .allowsHitTesting(false)

                if hold > -58 {
                    Rectangle()
                        .fill(hold >= -1 ? StudioTheme.meterRed : Color.white.opacity(0.92))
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
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.black.opacity(0.75))
                    .overlay(RoundedRectangle(cornerRadius: 1.5, style: .continuous).stroke(Color.white.opacity(0.06), lineWidth: 0.5))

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
                .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))

                if hold > -58 {
                    Rectangle()
                        .fill(hold >= -1 ? StudioTheme.meterRed : Color.white.opacity(0.92))
                        .frame(width: 2)
                        .offset(x: geo.size.width * hFrac - 1)
                }
            }
        }
    }
}
