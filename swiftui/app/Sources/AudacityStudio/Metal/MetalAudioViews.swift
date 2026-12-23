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
    var previewStart: Float = 0
    var previewEnd: Float = 0
    var previewGain: Float = 1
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
// Metal GPU Waveform View (Revision-Tracked — Zero Fragile Hash Collisions!)
// ============================================================================

struct MetalWaveformView: NSViewRepresentable {
    let peaks: [Float]          // interleaved [min, max, rms, ...]
    let revision: UInt64
    let accentColor: Color
    let backgroundColor: Color
    var gainScale: Float = 1.0
    var preview: (range: Range<Float>, gain: Float)?
    var fadeInFraction: Float = 0.0
    var fadeOutFraction: Float = 0.0

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MetalAudioContext.shared.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.075, green: 0.078, blue: 0.090, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.wantsLayer = true
        view.layer?.isOpaque = true
        view.delegate = context.coordinator
        context.coordinator.update(
            peaks: peaks,
            revision: revision,
            accent: accentColor,
            bg: backgroundColor,
            gain: gainScale,
            preview: preview,
            fadeIn: fadeInFraction,
            fadeOut: fadeOutFraction
        )
        view.needsDisplay = true
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        if context.coordinator.update(
            peaks: peaks,
            revision: revision,
            accent: accentColor,
            bg: backgroundColor,
            gain: gainScale,
            preview: preview,
            fadeIn: fadeInFraction,
            fadeOut: fadeOutFraction
        ) {
            nsView.needsDisplay = true
        }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private var peakBuffer: MTLBuffer?
        private var columnCount: UInt32 = 0
        private var uniforms = WaveformUniforms(
            peakColor: SIMD4(0.325, 0.620, 0.612, 0.88),
            rmsColor: SIMD4(0.494, 0.784, 0.757, 0.42),
            bgColor: SIMD4(0.075, 0.078, 0.090, 1.0),
            zeroLineColor: SIMD4(1, 1, 1, 0.24),
            columnCount: 0,
            gainScale: 1.0,
            fadeInFrac: 0.0,
            fadeOutFrac: 0.0
        )
        private var lastRevision: UInt64 = 0
        private var lastUniformHash: Int = 0

        @discardableResult
        func update(peaks: [Float], revision: UInt64, accent: Color, bg: Color, gain: Float,
                    preview: (range: Range<Float>, gain: Float)?, fadeIn: Float, fadeOut: Float) -> Bool {
            let base = colorToSIMD4(accent, alpha: 0.88)
            // Calm, subtly brighter RMS core (Logic Pro / Audition inspired)
            let rms = SIMD4<Float>(
                min(1, base.x * 1.18 + 0.11),
                min(1, base.y * 1.18 + 0.11),
                min(1, base.z * 1.18 + 0.11),
                0.42
            )
            let bgVec = colorToSIMD4(bg, alpha: 1.0)
            let cols = UInt32(peaks.count / 3)

            var uHasher = Hasher()
            uHasher.combine(base.x.bitPattern); uHasher.combine(base.y.bitPattern); uHasher.combine(base.z.bitPattern)
            uHasher.combine(bgVec.x.bitPattern); uHasher.combine(bgVec.y.bitPattern); uHasher.combine(bgVec.z.bitPattern); uHasher.combine(cols)
            uHasher.combine(gain.bitPattern); uHasher.combine(fadeIn.bitPattern); uHasher.combine(fadeOut.bitPattern)
            uHasher.combine(preview?.range)
            uHasher.combine(preview?.gain)
            let uh = uHasher.finalize()

            var changed = false
            if uh != lastUniformHash {
                lastUniformHash = uh
                uniforms.peakColor = base
                uniforms.rmsColor = rms
                uniforms.bgColor = bgVec
                uniforms.zeroLineColor = SIMD4<Float>(1, 1, 1, 0.24)
                uniforms.gainScale = gain
                uniforms.previewStart = preview?.range.lowerBound ?? 0
                uniforms.previewEnd = preview?.range.upperBound ?? 0
                uniforms.previewGain = preview?.gain ?? 1
                uniforms.fadeInFrac = fadeIn
                uniforms.fadeOutFrac = fadeOut
                uniforms.columnCount = cols
                changed = true
            }

            if revision != lastRevision || peakBuffer == nil || columnCount != cols {
                lastRevision = revision
                columnCount = cols
                if let dev = MetalAudioContext.shared.device, !peaks.isEmpty {
                    let byteLen = peaks.count * MemoryLayout<Float>.stride
                    // Allocate fresh immutable buffer so in-flight GPU command buffers never race with CPU writes!
                    peakBuffer = dev.makeBuffer(bytes: peaks, length: byteLen, options: .storageModeShared)
                } else {
                    peakBuffer = nil
                }
                changed = true
            }
            return changed
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard view.drawableSize.width >= 1, view.drawableSize.height >= 1,
                  let pipe = MetalAudioContext.shared.waveformPipeline,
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
// Metal GPU Spectral Frequency Display (Revision-Tracked!)
// ============================================================================

struct MetalSpectrogramView: NSViewRepresentable {
    let pixels: [Float]
    let texWidth: Int
    let texHeight: Int
    let revision: UInt64
    var colormap: Int = 0
    var contrast: Float = 1.15
    var brightness: Float = 0.03
    var selectionNormalized: CGRect? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MetalAudioContext.shared.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.wantsLayer = true
        view.layer?.isOpaque = true
        view.delegate = context.coordinator
        context.coordinator.update(
            pixels: pixels, w: texWidth, h: texHeight, revision: revision,
            colormap: colormap, contrast: contrast, brightness: brightness,
            selection: selectionNormalized
        )
        view.needsDisplay = true
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        if context.coordinator.update(
            pixels: pixels, w: texWidth, h: texHeight, revision: revision,
            colormap: colormap, contrast: contrast, brightness: brightness,
            selection: selectionNormalized
        ) {
            nsView.needsDisplay = true
        }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private var texture: MTLTexture?
        private var lastRevision: UInt64 = 0
        private var lastUniformKey: Int = 0
        private var uniforms = SpectrogramUniforms(
            colormap: 0, contrast: 1.15, brightness: 0.03,
            selX0: 0, selX1: 0, selY0: 0, selY1: 0, hasSelection: 0
        )

        @discardableResult
        func update(
            pixels: [Float], w: Int, h: Int, revision: UInt64,
            colormap: Int, contrast: Float, brightness: Float, selection: CGRect?
        ) -> Bool {
            var uHasher = Hasher()
            uHasher.combine(colormap)
            uHasher.combine(contrast.bitPattern)
            uHasher.combine(brightness.bitPattern)
            if let s = selection {
                uHasher.combine(1); uHasher.combine(s.minX.bitPattern); uHasher.combine(s.maxX.bitPattern)
                uHasher.combine(s.minY.bitPattern); uHasher.combine(s.maxY.bitPattern)
            } else {
                uHasher.combine(0)
            }
            let uk = uHasher.finalize()
            var changed = false
            if uk != lastUniformKey {
                lastUniformKey = uk
                uniforms.colormap = Int32(colormap)
                uniforms.contrast = contrast
                uniforms.brightness = brightness
                if let s = selection {
                    uniforms.hasSelection = 1
                    uniforms.selX0 = Float(s.minX)
                    uniforms.selX1 = Float(s.maxX)
                    uniforms.selY0 = Float(s.minY)
                    uniforms.selY1 = Float(s.maxY)
                } else {
                    uniforms.hasSelection = 0
                }
                changed = true
            }

            guard w > 0, h > 0, pixels.count >= w * h,
                  let dev = MetalAudioContext.shared.device else {
                if texture != nil {
                    texture = nil
                    lastRevision = 0
                    return true
                }
                return changed
            }

            // Zero marks an incomplete slice. Two retries can contain different tiles.
            if revision == 0 || revision != lastRevision || texture == nil || texture?.width != w || texture?.height != h {
                // Allocate fresh texture to avoid mutating a texture currently being sampled by an in-flight GPU pass!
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
                    lastRevision = revision
                } else {
                    texture = nil
                    lastRevision = 0
                }
                changed = true
            }
            return changed
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard view.drawableSize.width >= 1, view.drawableSize.height >= 1,
                  let queue = MetalAudioContext.shared.commandQueue,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }

            if let pipe = MetalAudioContext.shared.spectrogramPipeline, let tex = texture {
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(tex, index: 0)
                var u = uniforms
                enc.setFragmentBytes(&u, length: MemoryLayout<SpectrogramUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

// ============================================================================
// Precision Rotary Knob
// ============================================================================

struct StudioRotaryKnob: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var defaultValue: Double = 0.0
    var accent: Color = StudioTheme.auditionBlue
    var size: CGFloat = 28
    var label: String? = nil
    let adjustmentName: String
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
                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.black.opacity(0.65), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                    .rotationEffect(.degrees(90))

                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.white.opacity(0.11), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    .rotationEffect(.degrees(90))

                if range.lowerBound < 0 && range.upperBound > 0 {
                    let center = (0.0 - range.lowerBound) / (range.upperBound - range.lowerBound)
                    let lo = min(center, normalized)
                    let hi = max(center, normalized)
                    Circle()
                        .trim(from: 0.125 + lo * 0.75, to: 0.125 + hi * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                        .rotationEffect(.degrees(90))
                } else {
                    Circle()
                        .trim(from: 0.125, to: 0.125 + normalized * 0.75)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                        .rotationEffect(.degrees(90))
                }

                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: isHovering ? 0.30 : 0.25), Color(white: 0.15)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .padding(3.5)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(isHovering ? 0.26 : 0.14), lineWidth: 0.7)
                            .padding(3.5)
                    )

                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 1.5, height: size * 0.24)
                    .offset(y: -size * 0.20)
                    .rotationEffect(.degrees(-135 + normalized * 270))
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .studioCursor(.resizeUpDown)
            .onHover { isHovering = $0 }
            .onTapGesture(count: 2) {
                value = defaultValue
                onEditingEnd?()
            }
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { g in
                        if dragStartVal == nil { dragStartVal = value }
                        let fineScale = NSEvent.modifierFlags.contains(.shift) ? 0.25 : 1.0
                        let delta = Double(-g.translation.height) / 110.0 * (range.upperBound - range.lowerBound) * fineScale
                        value = max(range.lowerBound, min(range.upperBound, (dragStartVal ?? value) + delta))
                    }
                    .onEnded { _ in
                        dragStartVal = nil
                        onEditingEnd?()
                    }
            )

            if let label {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
            }
        }
        .modifier(StudioAdjustment(
            name: adjustmentName,
            display: range == -1...1 ? studioPanDescription(value) : String(format: "%+.1f dB", value),
            value: value, range: range, step: range == -1...1 ? 0.01 : 0.5, reset: defaultValue
        ) { next in
            value = next
            onEditingEnd?()
        })
    }
}

// ============================================================================
// Calibrated IEC / Logic Pro Masked Stereo Peak + RMS + Hold Level Meter
// P0.3 FIX: Masks a FULL-HEIGHT calibrated gradient (green < -12 dB, yellow -12..-3 dB,
// red > -3 dB) so quiet signals NEVER show a false red tip, renders distinct RMS inner
// bars, and aligns scale ticks to the EXACT CalibratedMeterScale curve!
// ============================================================================

struct StudioLevelMeter: View {
    let peakL: Float
    let peakR: Float
    var rmsL: Float = -120
    var rmsR: Float = -120
    var holdL: Float = -120
    var holdR: Float = -120
    var vertical: Bool = true
    var showScale: Bool = false

    // Threshold stops on CalibratedMeterScale.dbToNorm:
    // -12 dB = 0.68, -6 dB = 0.84, -3 dB = 0.92, 0 dB = 1.00
    private static let peakGradientStops: [Gradient.Stop] = [
        .init(color: StudioTheme.meterGreen.opacity(0.68), location: 0.00),
        .init(color: StudioTheme.meterGreen.opacity(0.76), location: 0.68), // -12 dB
        .init(color: StudioTheme.meterYellow.opacity(0.84), location: 0.84), // -6 dB
        .init(color: StudioTheme.meterRed.opacity(0.92), location: 0.93),   // -3 dB
        .init(color: StudioTheme.meterRed, location: 1.00)                  // 0 dB
    ]

    private static let rmsGradientStops: [Gradient.Stop] = [
        .init(color: StudioTheme.meterGreen, location: 0.00),
        .init(color: StudioTheme.meterGreen, location: 0.68),
        .init(color: StudioTheme.meterYellow, location: 0.84),
        .init(color: StudioTheme.meterRed, location: 0.93),
        .init(color: StudioTheme.meterRed, location: 1.00)
    ]

    var body: some View {
        if vertical {
            HStack(spacing: 2) {
                meterColumn(peak: peakL, rms: rmsL, hold: holdL)
                meterColumn(peak: peakR, rms: rmsR, hold: holdR)
                if showScale {
                    calibratedVerticalScale
                        .frame(width: 22)
                }
            }
        } else {
            VStack(spacing: 2) {
                meterRow(peak: peakL, rms: rmsL, hold: holdL)
                meterRow(peak: peakR, rms: rmsR, hold: holdR)
            }
        }
    }

    private var calibratedVerticalScale: some View {
        GeometryReader { geo in
            let h = geo.size.height
            ZStack(alignment: .topLeading) {
                ForEach(CalibratedMeterScale.tickMarks, id: \.db) { tick in
                    let norm = CalibratedMeterScale.dbToNorm(tick.db)
                    let y = max(4, min(h - 5, h * (1.0 - norm)))
                    Text(tick.label)
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tick.db >= -3 ? StudioTheme.textSecondary : StudioTheme.textMuted)
                        .position(x: 11, y: y)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func meterColumn(peak: Float, rms: Float, hold: Float) -> some View {
        GeometryReader { geo in
            let h = geo.size.height
            let pFrac = CalibratedMeterScale.dbToNorm(peak)
            let rFrac = CalibratedMeterScale.dbToNorm(min(rms, peak))
            let hFrac = CalibratedMeterScale.dbToNorm(hold)

            ZStack(alignment: .bottom) {
                // Dark recessed well
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.black.opacity(0.78))
                    .overlay(
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                    )

                // FULL-HEIGHT calibrated peak gradient MASKED to pFrac!
                LinearGradient(stops: Self.peakGradientStops, startPoint: .bottom, endPoint: .top)
                    .mask(alignment: .bottom) {
                        Rectangle().frame(height: max(0, h * pFrac))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))

                // Brighter FULL-HEIGHT calibrated RMS core MASKED to rFrac!
                if rFrac > 0.005 {
                    LinearGradient(stops: Self.rmsGradientStops, startPoint: .bottom, endPoint: .top)
                        .mask(alignment: .bottom) {
                            Rectangle().frame(height: max(0, h * rFrac))
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))
                }

                // Subtle 3px segmented bar slits
                Canvas { ctx, sz in
                    var y: CGFloat = 3
                    while y < sz.height {
                        ctx.fill(Path(CGRect(x: 0, y: y, width: sz.width, height: 0.75)), with: .color(.black.opacity(0.32)))
                        y += 3.5
                    }
                }
                .allowsHitTesting(false)

                // Calibrated 1.5px Peak Hold Indicator
                if hold > -58 && h > 2 {
                    let holdColor: Color = hold >= -1.0 ? StudioTheme.meterRed : (hold >= -6.0 ? StudioTheme.meterYellow : Color.white.opacity(0.9))
                    Rectangle()
                        .fill(holdColor)
                        .frame(height: 1.5)
                        .offset(y: -min(max(0, h - 1.5), max(0, h * hFrac - 0.75)))
                }
            }
        }
    }

    private func meterRow(peak: Float, rms: Float, hold: Float) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let pFrac = CalibratedMeterScale.dbToNorm(peak)
            let rFrac = CalibratedMeterScale.dbToNorm(min(rms, peak))
            let hFrac = CalibratedMeterScale.dbToNorm(hold)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.black.opacity(0.78))
                    .overlay(
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                    )

                // FULL-WIDTH calibrated gradient MASKED to pFrac!
                LinearGradient(stops: Self.peakGradientStops, startPoint: .leading, endPoint: .trailing)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: max(0, w * pFrac))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))

                if rFrac > 0.005 {
                    LinearGradient(stops: Self.rmsGradientStops, startPoint: .leading, endPoint: .trailing)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, w * rFrac))
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))
                }

                if hold > -58 && w > 2 {
                    let holdColor: Color = hold >= -1.0 ? StudioTheme.meterRed : (hold >= -6.0 ? StudioTheme.meterYellow : Color.white.opacity(0.9))
                    Rectangle()
                        .fill(holdColor)
                        .frame(width: 1.5)
                        .offset(x: min(max(0, w - 1.5), max(0, w * hFrac - 0.75)))
                }
            }
        }
    }
}
