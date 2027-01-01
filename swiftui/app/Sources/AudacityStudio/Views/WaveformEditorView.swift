import SwiftUI
#if canImport(NeuralHub)
import NeuralHub
#endif
import AppKit

/// Kept outside the drag surface so the selection never moves under the pointer.
struct SpectralBandActions: View {
    let store: StudioStore
    let compact: Bool

    var body: some View {
        let band = store.snapshot.selection
        HStack(spacing: 8) {
            if !compact {
                Text(String(format: "%.0f–%.0f Hz", band.f0, band.f1))
                    .font(StudioTheme.valueFont).monospacedDigit()
                    .foregroundStyle(StudioTheme.auditionCyan)
                    .fixedSize()
            }
            Menu("Band EQ") {
                ForEach([-18, -12, -6, -3, 3, 6, 12], id: \.self) { gain in
                    Button(String(format: "%+d dB", gain)) {
                        store.editSpectralBand(gainDB: Double(gain))
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Boost or reduce the selected frequencies with a parametric EQ")
            Button {
                store.editSpectralBand()
            } label: {
                Label("Spectral Delete", systemImage: "delete.left")
                    .font(StudioTheme.labelFont)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(height: 23)
                    .foregroundStyle(.white)
                    .background(StudioTheme.actionBlue, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Remove this band without shortening the track (Delete)")
            ProIconButton(systemName: "xmark", size: 20, iconSize: 10, helpText: "Clear selection (Esc)") {
                store.deselectAll()
            }
        }
        .controlSize(.small)
        .disabled(!band.hasTimeRange)
    }
}

private enum NavDragMode {
    case zoomBox(anchorFrac: Double)
    case pan(startLo: Double, startHi: Double)
    case resizeLeft(startLo: Double, fixedHi: Double)
    case resizeRight(fixedLo: Double, startHi: Double)
}

/// Adobe Audition / SpectraLayers Style Full-Track Split Waveform & Spectral Frequency Editor
/// - Renders the ENTIRE active track across all clips & gaps (no single-clip blindness!)
/// - Full Overview Navigator with locked zoom-box, edge-resize, and relative pan modes
/// - .global coordinate space drags (ZERO oscillation!) & AppKit cursor rects (ZERO cursor leaks!)
/// - Calibrated Per-Channel dB Amplitude Ruler + Scale-Matched Hz Frequency Ruler (Linear / Log / Mel)
/// - Draggable selection boundary handles, Shift+Click selection extension, & click-to-seek spectrogram
/// - Targeted Floating Gain HUD + Isolated 60Hz Playhead Overlays
struct WaveformEditorView: View {
    @Bindable var store: StudioStore

    @State private var hudGainDb: Double = 0.0
    @State private var hudOffset: CGSize? = nil
    @State private var hudDragStartOffset: CGSize? = nil
    @State private var dragStartSplitRatio: CGFloat? = nil
    @State private var hoverTimeSec: Double? = nil
    @State private var hoverFreqHz: Double? = nil
    @State private var navDragMode: NavDragMode? = nil
    @State private var selEdgeStartT0: Double? = nil
    @State private var selEdgeStartT1: Double? = nil
    @State private var pressPlayheadSnapshot: Double? = nil
    @State private var heldSelections = [Range<Double>]()

    private var activeTrack: TrackModel? { store.selectedTrack }

    private func trackDuration(for track: TrackModel) -> Double {
        max(0.000001, store.trackEndTime(track))
    }

    private func viewRange(for track: TrackModel) -> (Double, Double) {
        let dur = trackDuration(for: track)
        let f0 = max(0.0, min(1.0 - store.minimumWaveformSpan, store.waveformViewStartFrac))
        let f1 = max(f0 + store.minimumWaveformSpan, min(1.0, store.waveformViewEndFrac))
        return (f0 * dur, f1 * dur)
    }

    // Exact forward/inverse frequency transforms matching C++ `freqForRow` in `engine_transport.cpp`!
    private func freqForNormY(_ u: Double, scaleMode: Int, minHz: Double, nyquist: Double) -> Double {
        let clamped = max(0.0, min(1.0, u))
        switch scaleMode {
        case 1: // Logarithmic
            let lo = max(10.0, minHz)
            let hi = max(lo + 1.0, nyquist)
            return lo * pow(hi / lo, clamped)
        case 2: // Mel
            func hzToMel(_ f: Double) -> Double { 2595.0 * log10(1.0 + f / 700.0) }
            func melToHz(_ m: Double) -> Double { 700.0 * (pow(10.0, m / 2595.0) - 1.0) }
            let m0 = hzToMel(minHz)
            let m1 = hzToMel(nyquist)
            return melToHz(m0 + clamped * (m1 - m0))
        default: // Linear
            return minHz + clamped * (nyquist - minHz)
        }
    }

    private func normYForFreq(_ hz: Double, scaleMode: Int, minHz: Double, nyquist: Double) -> Double {
        let f = max(minHz, min(nyquist, hz))
        switch scaleMode {
        case 1: // Logarithmic
            let lo = max(10.0, minHz)
            let hi = max(lo + 1.0, nyquist)
            return log(max(lo, f) / lo) / log(hi / lo)
        case 2: // Mel
            func hzToMel(_ x: Double) -> Double { 2595.0 * log10(1.0 + x / 700.0) }
            let m0 = hzToMel(minHz)
            let m1 = hzToMel(nyquist)
            return (hzToMel(f) - m0) / max(1e-6, m1 - m0)
        default: // Linear
            return (f - minHz) / max(1e-6, nyquist - minHz)
        }
    }

    private struct AdaptiveActionLabel: LabelStyle {
        let compact: Bool
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 4) {
                configuration.icon
                if !compact { configuration.title }
            }
            .font(StudioTheme.labelFont)
            .foregroundStyle(StudioTheme.textPrimary)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 23)
            .background(StudioTheme.bgControl, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    @ViewBuilder
    private var spectralOptions: some View {
        Picker("Frequency scale", selection: $store.spectrogramScaleMode) {
            Text("Log").tag(1)
            Text("Lin").tag(0)
            Text("Mel").tag(2)
        }.help("Spectrogram Frequency Scale")
        Picker("FFT size", selection: $store.spectrogramFftSize) {
            ForEach([512, 1024, 2048, 4096], id: \.self) { n in Text(String(n)).tag(n) }
        }.help("Spectrogram FFT Window Size")
        Picker("Color map", selection: $store.spectrogramColormap) {
            Text("Magma").tag(0)
            Text("Glacier").tag(1)
            Text("Mono").tag(2)
        }.help("Spectrogram Color Map")
    }

    private func waveformTools(width: CGFloat, hasClips: Bool) -> some View {
        let compact = width < 730
        let range = store.snapshot.selection
        return HStack(spacing: 8) {
            if let tr = activeTrack {
                Circle()
                    .fill(StudioTheme.trackColor(tr.colorIndex))
                    .frame(width: 7, height: 7)
                Text(tr.name)
                    .font(StudioTheme.titleFont)
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if width > 840 {
                    Text("\(Int(tr.sampleRate ?? store.snapshot.sampleRate)) Hz · \((tr.channels ?? 2) == 1 ? "Mono" : "Stereo")")
                        .font(StudioTheme.captionFont)
                        .foregroundStyle(StudioTheme.textMuted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
            } else {
                Text("No Audio Track Selected")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                WaveSelectionActions(store: store)
                // Waveform Zoom controls (playhead-anchored!)
                HStack(spacing: 2) {
                    ProIconButton(systemName: "minus.magnifyingglass", size: 22, iconSize: 10.5, helpText: "Zoom Out Waveform (-)") {
                        store.zoom(by: 0.65)
                    }
                    Button("Fit") {
                        store.waveformViewStartFrac = 0.0
                        store.waveformViewEndFrac = 1.0
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                    .guideTarget("fit")
                    ProIconButton(systemName: "plus.magnifyingglass", size: 22, iconSize: 10.5, helpText: "Zoom In Waveform (+)") {
                        store.zoom(by: 1.55)
                    }
                    .guideTarget("zoom")
                }
                .disabled(!hasClips)
                .opacity(hasClips ? 1 : 0.4)

                Rectangle().fill(StudioTheme.borderSubtle).frame(width: 1, height: 15)

                ProIconButton(
                    systemName: "waveform.path.ecg.rectangle",
                    isActive: store.showSpectralDisplay,
                    activeColor: StudioTheme.muteOrange,
                    size: 22,
                    iconSize: 10.5,
                    helpText: "Toggle Spectral Frequency Display (⌘⇧D)"
                ) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        store.showSpectralDisplay.toggle()
                    }
                }

                if store.showSpectralDisplay {
                    ProIconButton(systemName:"paintbrush.pointed",size:22,iconSize:12,helpText:"Open Spectral Brush") {
                        store.activeSheet = .spectralBrush
                    }.disabled(!hasClips || store.telemetry.hasRecordingTake)
                    if compact {
                        Menu { spectralOptions } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .fixedSize()
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel("Spectrogram settings")
                        .help("Frequency scale, FFT size and color map")
                    } else {
                        spectralOptions
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .fixedSize()
                    }
                }
                if hasClips && range.hasTimeRange && !range.hasSpectralRange {
                    Button { store.captureNoisePrint() } label: {
                        Label("Noise Print", systemImage: "waveform.badge.magnifyingglass")
                            .labelStyle(AdaptiveActionLabel(compact: compact))
                    }
                    .guideTarget("noise")
                    .help("Capture Noise Print from Selection")
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(StudioTheme.bgPanel)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    // Bind each menu to its own visible clip. Moving the pointer into a menu
    // ends the hover gesture, so hoverTimeSec cannot identify the target.
    private func waveformTargets(_ track: TrackModel, from start: Double, to end: Double, width: CGFloat) -> some View {
        let scale = width / CGFloat(max(0.001, end - start))
        return ZStack(alignment: .leading) {
            Color.clear
            ForEach(track.clips ?? []) { clip in
                let lo = max(start, clip.start)
                let hi = min(end, clip.end)
                if hi > lo {
                    Color.clear
                        .frame(width: CGFloat(hi - lo) * scale)
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button("Punch Recording & Loop Takes…") {
                                store.selectPart(track,clip)
                                store.activeSheet = .punchRecording
                            }.disabled(store.telemetry.hasRecordingTake)
                            if (clip.takeFolders ?? 0) > 0 {
                                Button("Choose Takes…") {
                                    store.selectPart(track,clip)
                                    store.activeSheet = .takeEditor
                                }.disabled(store.telemetry.hasRecordingTake)
                            }
                            Button("Split Stems…") { store.openStemSplit(track: track, clip: clip) }
                                .disabled(store.telemetry.hasRecordingTake)
                            Button("AI Audio Tools…") { store.openAudioTools(.speech, track: track, clip: clip) }
                                .disabled(store.telemetry.hasRecordingTake)
                            Button("Neural Quantize…") { store.openAudioTools(.timing, track: track, clip: clip) }
                                .disabled(store.telemetry.hasRecordingTake)
                            Button("Restore Audio") { store.openRestoration(track: track, clip: clip) }
                                .disabled(store.telemetry.hasRecordingTake)
                            Button("Repair…") {
                                store.selectOnlyWaveTrack(track.id)
                                store.openEffectEditor("builtin:Repair")
                            }.disabled(store.telemetry.hasRecordingTake)
                        }
                        .offset(x: CGFloat(lo - start) * scale)
                }
            }
        }
    }

    var body: some View {
        let hasClips = !(activeTrack?.clips ?? []).isEmpty
        return VStack(spacing: 0) {
            GeometryReader { bar in
                waveformTools(width: bar.size.width, hasClips: hasClips)
            }
            .frame(height: 36)

            if let track = activeTrack, !(track.clips ?? []).isEmpty {
                GeometryReader { geo in
                    let specEnabled = store.showSpectralDisplay
                    let navH: CGFloat = 34
                    let rulerH: CGFloat = 26
                    let bandBarH: CGFloat = specEnabled ? 32 : 0
                    let usableH = max(140, geo.size.height - navH - rulerH - bandBarH)
                    let specH: CGFloat = specEnabled ? max(64, min(usableH - 72, usableH * store.spectralSplitRatio - 6)) : 0
                    let waveH: CGFloat = specEnabled ? max(64, usableH - specH - 6) : usableH
                    let axisW: CGFloat = 46
                    let canvasW = max(200, geo.size.width - axisW)
                    let accent = StudioTheme.trackColor(track.colorIndex)
                    let isStereo = (track.channels ?? 2) >= 2
                    let fullDur = trackDuration(for: track)
                    let (viewT0, viewT1) = viewRange(for: track)
                    let viewDur = max(0.001, viewT1 - viewT0)
                    let nyquist = (track.sampleRate ?? store.snapshot.sampleRate) * 0.5
                    let defaultHudOffset = CGSize(width: max(12, canvasW - 238), height: 10)
                    let curHudOffset = hudOffset ?? defaultHudOffset

                    VStack(spacing: 0) {
                        // 1. Overview Navigator Strip (Full Track Minimap across ALL clips + Locked Drag Modes!)
                        HStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                let navSlice = store.fetchTrackWaveformSlice(
                                    track: track, channel: 0,
                                    t0: 0.0, t1: fullDur, columns: max(128, min(1024, Int(canvasW)))
                                )
                                MetalWaveformView(
                                    peaks: navSlice.peaks,
                                    revision: navSlice.revision,
                                    accentColor: accent.opacity(0.65),
                                    backgroundColor: StudioTheme.bgVoid
                                )
                                .allowsHitTesting(false)

                                // Dimmed regions outside zoomed viewport
                                let winX0 = CGFloat(store.waveformViewStartFrac) * canvasW
                                let winX1 = CGFloat(store.waveformViewEndFrac) * canvasW
                                if winX0 > 1 {
                                    Rectangle().fill(Color.black.opacity(0.55))
                                        .frame(width: winX0, height: navH)
                                        .allowsHitTesting(false)
                                }
                                if canvasW - winX1 > 1 {
                                    Rectangle().fill(Color.black.opacity(0.55))
                                        .frame(width: canvasW - winX1, height: navH)
                                        .offset(x: winX1)
                                        .allowsHitTesting(false)
                                }
                                // Active viewport window bracket + left/right resize grips
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .strokeBorder(StudioTheme.auditionBlue.opacity(0.9), lineWidth: 1.5)
                                    .frame(width: max(8, winX1 - winX0), height: navH - 2)
                                    .offset(x: winX0, y: 1)
                                    .allowsHitTesting(false)

                                WaveformPlayheadLine(telemetry: store.telemetry, viewT0: 0.0, viewDur: fullDur, canvasW: canvasW, height: navH)
                            }
                            .frame(width: canvasW, height: navH)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { val in
                                        let w = max(1, canvasW)
                                        if navDragMode == nil {
                                            let lo = store.waveformViewStartFrac
                                            let hi = store.waveformViewEndFrac
                                            let span = hi - lo
                                            let startX = val.startLocation.x
                                            let winX0 = CGFloat(lo) * w
                                            let winX1 = CGFloat(hi) * w
                                            let boxW = winX1 - winX0
                                            let startFrac = max(0, min(1, Double(startX / w)))
                                            if span >= 0.995 {
                                                navDragMode = .zoomBox(anchorFrac: startFrac)
                                            } else if boxW >= 24 && abs(startX - winX0) <= 7 {
                                                navDragMode = .resizeLeft(startLo: lo, fixedHi: hi)
                                            } else if boxW >= 24 && abs(startX - winX1) <= 7 {
                                                navDragMode = .resizeRight(fixedLo: lo, startHi: hi)
                                            } else if startX >= winX0 - 4 && startX <= winX1 + 4 {
                                                navDragMode = .pan(startLo: lo, startHi: hi)
                                            } else {
                                                // Click outside window: center viewport here and allow panning!
                                                let nextLo = max(0, min(1.0 - span, startFrac - span * 0.5))
                                                store.waveformViewStartFrac = nextLo
                                                store.waveformViewEndFrac = nextLo + span
                                                navDragMode = .pan(startLo: nextLo, startHi: nextLo + span)
                                            }
                                        }

                                        let curFrac = max(0, min(1, Double(val.location.x / w)))
                                        let deltaFrac = Double(val.translation.width / w)
                                        switch navDragMode {
                                        case .zoomBox(let anchor):
                                            if abs(curFrac - anchor) > 0.012 {
                                                store.waveformViewStartFrac = min(anchor, curFrac)
                                                store.waveformViewEndFrac = max(anchor, curFrac)
                                            }
                                        case .pan(let startLo, let startHi):
                                            let span = startHi - startLo
                                            let nextLo = max(0, min(1.0 - span, startLo + deltaFrac))
                                            store.waveformViewStartFrac = nextLo
                                            store.waveformViewEndFrac = nextLo + span
                                        case .resizeLeft(let startLo, let fixedHi):
                                            let nextLo = max(0, min(fixedHi - store.minimumWaveformSpan, startLo + deltaFrac))
                                            store.waveformViewStartFrac = nextLo
                                        case .resizeRight(let fixedLo, let startHi):
                                            let nextHi = min(1, max(fixedLo + store.minimumWaveformSpan, startHi + deltaFrac))
                                            store.waveformViewEndFrac = nextHi
                                        case .none:
                                            break
                                        }
                                    }
                                    .onEnded { val in
                                        navDragMode = nil
                                        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 && abs(val.translation.width) < 4 {
                                            store.waveformViewStartFrac = 0.0
                                            store.waveformViewEndFrac = 1.0
                                        }
                                    }
                            )

                            Text("NAV")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(width: axisW, height: navH)
                                .background(StudioTheme.bgPanel)
                                .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                        }
                        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

                        // 2. Interactive Scrubbable Time Ruler (Preserves selection while scrubbing!)
                        HStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                Canvas { ctx, size in
                                    let pps = size.width / CGFloat(viewDur)
                                    let stepCandidates: [Double] = [0.005, 0.01, 0.02, 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
                                    let majorSec = stepCandidates.first(where: { CGFloat($0) * pps >= 86 }) ?? 300

                                    // Draw active loop region bar on Waveform ruler too!
                                    if store.telemetry.loopEnabled && store.telemetry.loopEnd > store.telemetry.loopStart + 0.01 {
                                        let u0 = max(0, min(1, (store.telemetry.loopStart - viewT0) / viewDur))
                                        let u1 = max(0, min(1, (store.telemetry.loopEnd - viewT0) / viewDur))
                                        if u1 > u0 {
                                            let rect = CGRect(x: CGFloat(u0) * size.width, y: 0, width: CGFloat(u1 - u0) * size.width, height: 5)
                                            ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(StudioTheme.soloYellow.opacity(0.9)))
                                        }
                                    }

                                    let firstTick = ceil(viewT0 / majorSec) * majorSec
                                    var t = firstTick
                                    while t <= viewT1 {
                                        let x = CGFloat((t - viewT0) / viewDur) * size.width
                                        var p = Path()
                                        p.move(to: CGPoint(x: x, y: size.height - 9))
                                        p.addLine(to: CGPoint(x: x, y: size.height))
                                        ctx.stroke(p, with: .color(Color.white.opacity(0.24)), lineWidth: 0.75)
                                        let lbl = store.formatTime(t)
                                        ctx.draw(
                                            Text(lbl).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(StudioTheme.textSecondary),
                                            at: CGPoint(x: x + 4, y: 6),
                                            anchor: .topLeading
                                        )
                                        t += majorSec
                                    }
                                }

                                WaveformRulerPlayheadCap(telemetry: store.telemetry, viewT0: viewT0, viewDur: viewDur, canvasW: canvasW)
                            }
                            .frame(width: canvasW, height: rulerH)
                            .background(StudioTheme.bgVoid)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { val in
                                        let u = max(0, min(1, Double(val.location.x / max(1, canvasW))))
                                        store.seek(to: store.pictureTime(viewT0 + u * viewDur, bypass: NSEvent.modifierFlags.contains(.option)), coalesced: true)
                                    }
                                    .onEnded { val in
                                        let u = max(0, min(1, Double(val.location.x / max(1, canvasW))))
                                        store.seek(to: store.pictureTime(viewT0 + u * viewDur, bypass: NSEvent.modifierFlags.contains(.option)), coalesced: false)
                                    }
                            )

                            Rectangle()
                                .fill(StudioTheme.bgPanel)
                                .frame(width: axisW, height: rulerH)
                                .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                        }
                        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

                        // Share a display scale across both channels and their calibrated axes.
                        let cols = max(128, min(2048, Int(canvasW * 1.5)))
                        let sliceL = store.fetchTrackWaveformSlice(track: track, channel: 0, t0: viewT0, t1: viewT1, columns: cols)
                        let sliceR = isStereo ? store.fetchTrackWaveformSlice(track: track, channel: 1, t0: viewT0, t1: viewT1, columns: cols) : nil
                        let verticalScale = store.waveformMagnification.scale(
                            zoom: store.waveformTimeZoom,
                            left: sliceL, right: sliceR)
                        let gainTarget = store.waveformGainRange
                        let preview = gainPreview(target: gainTarget, start: viewT0, duration: viewDur)
                        HStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 1) {
                                    MetalWaveformView(
                                        peaks: sliceL.peaks,
                                        revision: sliceL.revision,
                                        accentColor: accent,
                                        backgroundColor: StudioTheme.bgVoid,
                                        gainScale: verticalScale,
                                        preview: store.focusedChannel == .right ? nil : preview
                                    )
                                    if let sliceR {
                                        MetalWaveformView(
                                            peaks: sliceR.peaks,
                                            revision: sliceR.revision,
                                            accentColor: accent,
                                            backgroundColor: StudioTheme.bgVoid,
                                            gainScale: verticalScale,
                                            preview: store.focusedChannel == .left ? nil : preview
                                        )
                                    }
                                }
                                .allowsHitTesting(false)

                                // Subtle Clip Seam Indicators when track has multiple clips
                                if let clips = track.clips, clips.count > 1 {
                                    Canvas { ctx, size in
                                        for c in clips {
                                            for edge in [c.start, c.end] where edge > viewT0 && edge < viewT1 {
                                                let x = CGFloat((edge - viewT0) / viewDur) * size.width
                                                var p = Path()
                                                p.move(to: CGPoint(x: x, y: 0))
                                                p.addLine(to: CGPoint(x: x, y: size.height))
                                                ctx.stroke(p, with: .color(Color.white.opacity(0.24)), style: StrokeStyle(lineWidth: 0.75, dash: [4, 3]))
                                            }
                                        }
                                    }
                                    .allowsHitTesting(false)
                                }

                                // Selection/Seek hit-test surface sits UNDERNEATH draggable selection edges & Floating Gain HUD!
                                waveformTargets(track, from: viewT0, to: viewT1, width: canvasW)
                                    .contentShape(Rectangle())
                                    .onContinuousHover { phase in
                                        switch phase {
                                        case .active(let loc):
                                            hoverTimeSec = viewT0 + Double(max(0, min(1, loc.x / max(1, canvasW)))) * viewDur
                                            hoverFreqHz = nil
                                        case .ended:
                                            hoverTimeSec = nil
                                        }
                                    }
                                    .gesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { val in
                                                if pressPlayheadSnapshot == nil {
                                                    pressPlayheadSnapshot = store.telemetry.playhead
                                                    heldSelections = NSEvent.modifierFlags.contains(.command) ? store.waveformSelections : []
                                                }
                                                let tA = store.pictureTime(viewT0 + Double(max(0, min(1, val.startLocation.x / canvasW))) * viewDur, bypass: NSEvent.modifierFlags.contains(.option))
                                                let tB = store.pictureTime(viewT0 + Double(max(0, min(1, val.location.x / canvasW))) * viewDur, bypass: NSEvent.modifierFlags.contains(.option))
                                                if abs(val.translation.width) >= 6 {
                                                    store.setSelection(t0: min(tA, tB), t1: max(tA, tB))
                                                    store.collectedRanges = heldSelections
                                                } else if !NSEvent.modifierFlags.contains(.shift) {
                                                    store.seek(to: tB, coalesced: true)
                                                }
                                            }
                                            .onEnded { val in
                                                if abs(val.translation.width) < 6 {
                                                    let tB = store.pictureTime(viewT0 + Double(max(0, min(1, val.location.x / canvasW))) * viewDur, bypass: NSEvent.modifierFlags.contains(.option))
                                                    if NSEvent.modifierFlags.contains(.shift) {
                                                        let sel = store.snapshot.selection
                                                        let prevPh = pressPlayheadSnapshot ?? store.telemetry.playhead
                                                        let anchor = sel.hasTimeRange ? (abs(tB - sel.t0) < abs(tB - sel.t1) ? sel.t1 : sel.t0) : prevPh
                                                        store.setSelection(t0: anchor, t1: tB)
                                                    } else {
                                                        store.focusWaveform(at: tB)
                                                    }
                                                    store.seek(to: tB, coalesced: false)
                                                }
                                                if !heldSelections.isEmpty && abs(val.translation.width) >= 6 {
                                                    store.accumulate(store.waveformSelections)
                                                }
                                                heldSelections = []
                                                pressPlayheadSnapshot = nil
                                            }
                                    )

                                OtherRanges(ranges: store.collectedRanges, start: viewT0, span: viewDur, width: canvasW, height: waveH)
                                // Selection Overlay + Draggable Left/Right Boundary Handles
                                if store.snapshot.selection.hasTimeRange {
                                    let sel = store.snapshot.selection
                                    let u0 = (sel.t0 - viewT0) / viewDur
                                    let u1 = (sel.t1 - viewT0) / viewDur
                                    if u1 > 0 && u0 < 1 {
                                        let x0 = CGFloat(max(0, min(1, u0))) * canvasW
                                        let x1 = CGFloat(max(0, min(1, u1))) * canvasW
                                        Rectangle()
                                            .fill(StudioTheme.auditionBlue.opacity(0.18))
                                            .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.auditionBlue.opacity(0.85)).frame(width: 1.5) }
                                            .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.auditionBlue.opacity(0.85)).frame(width: 1.5) }
                                            .frame(width: max(2, x1 - x0), height: waveH)
                                            .offset(x: x0)
                                            .allowsHitTesting(false)

                                        if u0 >= 0 && u0 <= 1 {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.001))
                                                .frame(width: 9, height: waveH)
                                                .studioCursor(.resizeLeftRight)
                                                .offset(x: x0 - 4.5)
                                                .gesture(
                                                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                                        .onChanged { val in
                                                            if selEdgeStartT0 == nil { selEdgeStartT0 = sel.t0; selEdgeStartT1 = sel.t1 }
                                                            let dt = Double(val.translation.width / max(1, canvasW)) * viewDur
                                                            let nextT = max(0, (selEdgeStartT0 ?? sel.t0) + dt)
                                                            let fixedT1 = selEdgeStartT1 ?? sel.t1
                                                            let lo = min(nextT, fixedT1)
                                                            let hi = max(nextT, fixedT1, lo + 1 / max(1, 2 * nyquist))
                                                            store.setSelection(t0: lo, t1: hi, f0: sel.f0, f1: sel.f1)
                                                        }
                                                        .onEnded { _ in selEdgeStartT0 = nil; selEdgeStartT1 = nil }
                                                )
                                                .onDisappear { selEdgeStartT0 = nil; selEdgeStartT1 = nil }
                                        }
                                        if u1 >= 0 && u1 <= 1 {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.001))
                                                .frame(width: 9, height: waveH)
                                                .studioCursor(.resizeLeftRight)
                                                .offset(x: x1 - 4.5)
                                                .gesture(
                                                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                                        .onChanged { val in
                                                            if selEdgeStartT0 == nil { selEdgeStartT0 = sel.t0; selEdgeStartT1 = sel.t1 }
                                                            let dt = Double(val.translation.width / max(1, canvasW)) * viewDur
                                                            let fixedT0 = selEdgeStartT0 ?? sel.t0
                                                            let nextT = max(0, (selEdgeStartT1 ?? sel.t1) + dt)
                                                            let lo = min(fixedT0, nextT)
                                                            let hi = max(fixedT0, nextT, lo + 1 / max(1, 2 * nyquist))
                                                            store.setSelection(t0: lo, t1: hi, f0: sel.f0, f1: sel.f1)
                                                        }
                                                        .onEnded { _ in selEdgeStartT0 = nil; selEdgeStartT1 = nil }
                                                )
                                                .onDisappear { selEdgeStartT0 = nil; selEdgeStartT1 = nil }
                                        }
                                    }
                                }

                                WaveformPlayheadLine(telemetry: store.telemetry, viewT0: viewT0, viewDur: viewDur, canvasW: canvasW, height: waveH)

                                // Non-shifting Floating Cursor Readout (Time + Hz)
                                if let ht = hoverTimeSec {
                                    HStack(spacing: 8) {
                                        Text(store.formatTime(ht))
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(StudioTheme.timecodeGreen)
                                        if let hz = hoverFreqHz {
                                            Text(hz >= 1000 ? String(format: "%.2f kHz", hz / 1000.0) : String(format: "%.0f Hz", hz))
                                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                                .monospacedDigit()
                                                .foregroundStyle(StudioTheme.auditionCyan)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(StudioTheme.bgVoid.opacity(0.88), in: Capsule())
                                    .overlay(Capsule().strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                                    .offset(x: 10, y: max(8, waveH - 28))
                                    .allowsHitTesting(false)
                                }

                                // Contextual Draggable Floating Gain HUD (.global coordinate space = ZERO oscillation!)
                                let hudW: CGFloat = abs(hudGainDb) > 0.05 ? 290 : 210
                                floatingGainHud(canApply: gainTarget?.overlaps(viewT0..<viewT1) == true,
                                                defaultOffset: defaultHudOffset, maxW: canvasW, maxH: waveH)
                                    .offset(x: max(8, min(max(8, canvasW - hudW), curHudOffset.width)),
                                            y: max(8, min(max(8, waveH - 44), curHudOffset.height)))
                            }
                            .frame(width: canvasW, height: waveH)

                            // Calibrated Per-Channel dB Amplitude Axis (0, -6, -12, -∞, -12, -6, 0 for EACH channel!)
                            VStack(spacing: 1) {
                                channelAmplitudeAxis(label: isStereo ? "L" : "M", scale: verticalScale)
                                    .background(store.focusedChannel == .left ? StudioTheme.auditionCyan.opacity(0.24) : .clear)
                                    .contentShape(Rectangle())
                                    .onTapGesture { if isStereo { store.editingChannel = store.editingChannel == .left ? .both : .left } }
                                    .help(isStereo ? "Select left channel. Click again for both." : "Mono")
                                if isStereo {
                                    channelAmplitudeAxis(label: "R", scale: verticalScale)
                                        .background(store.focusedChannel == .right ? StudioTheme.auditionCyan.opacity(0.24) : .clear)
                                        .contentShape(Rectangle())
                                        .onTapGesture { store.editingChannel = store.editingChannel == .right ? .both : .right }
                                        .help("Select right channel. Click again for both.")
                                }
                            }
                            .frame(width: axisW, height: waveH)
                            .background(StudioTheme.bgPanel)
                            .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                        }

                        // 4. Fixed Non-Oscillating Split Divider (.global coordinate space + CursorRectView!)
                        if specEnabled {
                            Rectangle()
                                .fill(StudioTheme.bgHeader)
                                .frame(height: 6)
                                .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
                                .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
                                .overlay {
                                    Capsule()
                                        .fill(Color.white.opacity(0.22))
                                        .frame(width: 36, height: 2)
                                }
                                .studioCursor(.resizeUpDown)
                                .onTapGesture(count: 2) { store.spectralSplitRatio = 0.48 }
                                .modifier(StudioAdjustment(
                                    name: "Spectrogram height", display: "\(Int(store.spectralSplitRatio * 100))%",
                                    value: store.spectralSplitRatio, range: 0.2...0.8, step: 0.05, reset: 0.48,
                                    set: { store.spectralSplitRatio = $0 }
                                ))
                                .gesture(
                                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                        .onChanged { val in
                                            if dragStartSplitRatio == nil {
                                                dragStartSplitRatio = store.spectralSplitRatio
                                            }
                                            let base = dragStartSplitRatio ?? store.spectralSplitRatio
                                            let next = base - val.translation.height / max(200, usableH)
                                            store.spectralSplitRatio = max(0.20, min(0.80, next))
                                        }
                                        .onEnded { _ in
                                            dragStartSplitRatio = nil
                                        }
                                )

                            spectralBar(width: geo.size.width)
                                .frame(height: bandBarH)
                                .background(StudioTheme.bgPanel)
                            HStack(spacing: 0) {
                                ZStack(alignment: .topLeading) {
                                    let sw = max(128, min(1024, Int(canvasW)))
                                    let sh = max(96, min(384, Int(specH)))
                                    // clip: nil -> full multi-clip track spectrogram!
                                    let spec = store.fetchSpectrogramSlice(
                                        trackId: track.id, clip: nil, channel: -1,
                                        t0: viewT0, t1: viewT1, width: sw, height: sh
                                    )
                                    MetalSpectrogramView(
                                        pixels: spec.pixels,
                                        texWidth: spec.width,
                                        texHeight: spec.height,
                                        revision: spec.revision,
                                        colormap: store.spectrogramColormap,
                                        selectionNormalized: normalizedSpectralRect(viewT0: viewT0, viewT1: viewT1, nyquist: nyquist)
                                    )
                                    .allowsHitTesting(false)

                                    WaveformPlayheadLine(telemetry: store.telemetry, viewT0: viewT0, viewDur: viewDur, canvasW: canvasW, height: specH)

                                }
                                .frame(width: canvasW, height: specH)
                                .contentShape(Rectangle())
                                .studioCursor(.crosshair)
                                .accessibilityLabel("Spectrogram")
                                .accessibilityHint("Drag a rectangle to select time and frequencies. Press Delete to remove the band.")
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let loc):
                                        hoverTimeSec = viewT0 + Double(max(0, min(1, loc.x / max(1, canvasW)))) * viewDur
                                        let v = 1.0 - max(0.0, min(1.0, Double(loc.y / max(1, specH))))
                                        hoverFreqHz = freqForNormY(v, scaleMode: store.spectrogramScaleMode, minHz: 20.0, nyquist: nyquist)
                                    case .ended:
                                        hoverTimeSec = nil
                                        hoverFreqHz = nil
                                    }
                                }
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { val in
                                            let dx = abs(val.translation.width)
                                            let dy = abs(val.translation.height)
                                            if dx >= 4 || dy >= 4 {
                                                let u0 = max(0, min(1, Double(val.startLocation.x / canvasW)))
                                                let u1 = max(0, min(1, Double(val.location.x / canvasW)))
                                                let v0 = 1.0 - max(0, min(1, Double(val.startLocation.y / max(1, specH))))
                                                let v1 = 1.0 - max(0, min(1, Double(val.location.y / max(1, specH))))
                                                let bounds = SelectionModel.spectralBounds(v0, v1, height: specH)
                                                let f0 = freqForNormY(bounds.lowerBound, scaleMode: store.spectrogramScaleMode, minHz: 20.0, nyquist: nyquist)
                                                let f1 = freqForNormY(bounds.upperBound, scaleMode: store.spectrogramScaleMode, minHz: 20.0, nyquist: nyquist)
                                                store.setSelection(
                                                    t0: viewT0 + min(u0, u1) * viewDur,
                                                    t1: viewT0 + max(u0, u1) * viewDur,
                                                    f0: f0,
                                                    f1: f1
                                                )
                                            }
                                        }
                                        .onEnded { val in
                                            // Single-click in spectrogram seeks playhead cleanly!
                                            if abs(val.translation.width) < 4 && abs(val.translation.height) < 4 {
                                                let u = max(0, min(1, Double(val.location.x / max(1, canvasW))))
                                                let clickT = store.pictureTime(viewT0 + u * viewDur, bypass: NSEvent.modifierFlags.contains(.option))
                                                store.focusWaveform(at: clickT)
                                                store.seek(to: clickT, coalesced: false)
                                            }
                                        }
                                )

                                // Calibrated Frequency Axis matching actual scaleMode & sampleRate Nyquist!
                                calibratedFrequencyAxis(nyquist: nyquist, scaleMode: store.spectrogramScaleMode, height: specH)
                                    .frame(width: axisW, height: specH)
                                    .background(StudioTheme.bgPanel)
                                    .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                            }
                        }
                    }
                    .onChange(of: geo.frame(in: .global), initial: true) { _, rect in
                        let canvasRect = CGRect(x: rect.minX, y: rect.minY, width: max(1, rect.width - axisW), height: rect.height)
                        if canvasRect.width > 100 {
                            store.canvasWindowRect = canvasRect
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Waveform & Spectral Editor", systemImage: "waveform")
                } description: {
                    Text("Import an audio file or add a clip in Multitrack view to edit its waveform and spectral frequency display.")
                } actions: {
                    Button("Import Audio…") { store.importAudioPanel() }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioTheme.auditionBlue)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(StudioTheme.bgVoid)
        .onChange(of: store.snapshot.selection.hasSpectralRange) { _, _ in hudGainDb = 0 }
        .onChange(of: store.selectedTrackId) { _, _ in
            hudGainDb = 0.0
            store.waveformViewStartFrac = 0.0
            store.waveformViewEndFrac = 1.0
        }
    }

    private func spectralBar(width: CGFloat) -> some View {
        let range = store.snapshot.selection
        return HStack(spacing: 9) {
            Image(systemName: "rectangle.dashed")
                .foregroundStyle(StudioTheme.auditionCyan)
            if range.hasSpectralRange && range.hasTimeRange {
                if width > 520 {
                    Text(String(format: "%.3f–%.3f s", range.t0, range.t1))
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                SpectralBandActions(store: store, compact: width < 420)
            } else {
                Text("Drag a box over the spectrogram to remove or adjust a frequency band.")
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .font(StudioTheme.captionFont)
        .foregroundStyle(StudioTheme.textSecondary)
        .padding(.horizontal, 12)
    }

    // MARK: - Targeted Draggable Floating Gain HUD

    private func gainPreview(target: Range<Double>?, start: Double, duration: Double) -> (range: Range<Float>, gain: Float)? {
        guard !store.snapshot.selection.hasSpectralRange, abs(hudGainDb) > 0.05,
              let target, target.overlaps(start..<(start + duration)) else { return nil }
        let lo = Float(max(0, (target.lowerBound - start) / duration))
        let hi = Float(min(1, (target.upperBound - start) / duration))
        return (lo..<hi, Float(pow(10.0, hudGainDb / 20.0)))
    }

    private func floatingGainHud(canApply: Bool, defaultOffset: CGSize, maxW: CGFloat, maxH: CGFloat) -> some View {
        let hudW: CGFloat = abs(hudGainDb) > 0.05 ? 290 : 210
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10))
                .foregroundStyle(StudioTheme.textMuted)
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
                .studioCursor(.openHand)
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { val in
                            if hudDragStartOffset == nil { hudDragStartOffset = hudOffset ?? defaultOffset }
                            let base = hudDragStartOffset ?? defaultOffset
                            hudOffset = CGSize(
                                width: max(8, min(max(8, maxW - hudW), base.width + val.translation.width)),
                                height: max(8, min(max(8, maxH - 44), base.height + val.translation.height))
                            )
                        }
                        .onEnded { _ in hudDragStartOffset = nil }
                )

            Text(store.snapshot.selection.hasSpectralRange ? "Band EQ" : (store.snapshot.selection.hasTimeRange ? "Range Gain" : "Clip Gain"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            StudioRotaryKnob(
                value: $hudGainDb,
                range: -24...24,
                defaultValue: 0,
                accent: StudioTheme.auditionBlue,
                size: 24,
                adjustmentName: store.snapshot.selection.hasSpectralRange ? "Band EQ gain" : "Waveform gain"
            )

            Text(String(format: "%+.1f dB", hudGainDb))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(hudGainDb > 6.0 ? StudioTheme.muteOrange : StudioTheme.timecodeGreen)
                .frame(width: 56, alignment: .trailing)

            if abs(hudGainDb) > 0.05 {
                Button("Apply") {
                    if store.applyWaveformGain(hudGainDb) {
                        hudGainDb = 0
                        #if canImport(NeuralHub)
                        store.help.completed("gain")
                        #endif
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canApply)
                .help(canApply ? "Apply to the highlighted audio" : "Click a visible clip or select audio first")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(canApply ? StudioTheme.auditionBlue : StudioTheme.textMuted, in: Capsule())

                Button { hudGainDb = 0 } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(StudioTheme.bgHeader.opacity(0.94), in: Capsule())
        .overlay(Capsule().strokeBorder(StudioTheme.borderLight, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .guideTarget("gain")
    }

    // MARK: - Calibrated Per-Channel dB & Scale-Matched Hz Rulers

    private func channelAmplitudeAxis(label: String, scale: Float) -> some View {
        GeometryReader { geo in
            let h = geo.size.height
            let ticks: [CGFloat] = h < 62 ? [1, 0, -1] : [1, 0.5, 0, -0.5, -1]
            ZStack(alignment: .topLeading) {
                Text(label)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(StudioTheme.auditionCyan)
                    .position(x: 10, y: 10)
                ForEach(Array(ticks.enumerated()), id: \.offset) { _, t in
                    let y = max(7, min(h - 7, h * (1.0 - t) * 0.5))
                    Text(WaveformMagnification.decibelLabel(Double(t), scale: scale))
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(StudioTheme.textMuted)
                        .position(x: 28, y: y)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func calibratedFrequencyAxis(nyquist: Double, scaleMode: Int, height: CGFloat) -> some View {
        let candidates: [Double] = {
            switch scaleMode {
            case 0: return [nyquist, nyquist * 0.75, nyquist * 0.5, nyquist * 0.25, 20]
            case 2: return [20000, 10000, 4000, 2000, 1000, 500, 200, 80]
            default: return [20000, 10000, 5000, 2000, 1000, 500, 200, 100, 40]
            }
        }()
        // Enforce >= 14px vertical clearance so Mel & compact Log ticks never collide!
        var placed: [(hz: Double, y: CGFloat)] = []
        for hz in candidates where hz <= nyquist + 1 {
            let norm = normYForFreq(hz, scaleMode: scaleMode, minHz: 20.0, nyquist: nyquist)
            let y = max(8, min(height - 8, height * CGFloat(1.0 - norm)))
            if placed.allSatisfy({ abs($0.y - y) >= 14 }) {
                placed.append((hz, y))
            }
        }
        return ZStack(alignment: .topLeading) {
            ForEach(Array(placed.enumerated()), id: \.offset) { _, item in
                let hz = item.hz
                let lbl: String = {
                    if hz >= 1000 {
                        let k = hz / 1000.0
                        return abs(k - k.rounded()) < 0.08 ? String(format: "%.0fk", k) : String(format: "%.1fk", k)
                    }
                    return String(format: "%.0f", hz)
                }()
                Text(lbl)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
                    .position(x: 23, y: item.y)
            }
        }
    }

    private func normalizedSpectralRect(viewT0: Double, viewT1: Double, nyquist: Double) -> CGRect? {
        let sel = store.snapshot.selection
        guard sel.hasTimeRange && sel.hasSpectralRange else { return nil }
        let dur = max(0.001, viewT1 - viewT0)
        let x0 = max(0, min(1, (sel.t0 - viewT0) / dur))
        let x1 = max(0, min(1, (sel.t1 - viewT0) / dur))
        guard x1 > x0 else { return nil }
        let y0 = max(0, min(1, normYForFreq(sel.f0, scaleMode: store.spectrogramScaleMode, minHz: 20.0, nyquist: nyquist)))
        let y1 = max(0, min(1, normYForFreq(sel.f1, scaleMode: store.spectrogramScaleMode, minHz: 20.0, nyquist: nyquist)))
        return CGRect(x: x0, y: min(y0, y1), width: max(0.004, x1 - x0), height: max(0.008, abs(y1 - y0)))
    }
}

// Isolated 60Hz Playhead Leaf Views for Waveform Editor
private struct WaveformPlayheadLine: View {
    let telemetry: PlaybackTelemetryStore
    let viewT0: Double
    let viewDur: Double
    let canvasW: CGFloat
    let height: CGFloat

    var body: some View {
        let u = (telemetry.playhead - viewT0) / max(0.001, viewDur)
        if u >= 0 && u <= 1 {
            Rectangle()
                .fill(StudioTheme.recordRed)
                .frame(width: 1.5, height: height)
                .offset(x: CGFloat(u) * canvasW)
                .allowsHitTesting(false)
        }
    }
}

private struct WaveformRulerPlayheadCap: View {
    let telemetry: PlaybackTelemetryStore
    let viewT0: Double
    let viewDur: Double
    let canvasW: CGFloat

    var body: some View {
        let u = (telemetry.playhead - viewT0) / max(0.001, viewDur)
        if u >= 0 && u <= 1 {
            let rx = CGFloat(u) * canvasW
            Path { p in
                p.move(to: CGPoint(x: rx - 5, y: 1))
                p.addLine(to: CGPoint(x: rx + 5, y: 1))
                p.addLine(to: CGPoint(x: rx + 5, y: 8))
                p.addLine(to: CGPoint(x: rx, y: 14))
                p.addLine(to: CGPoint(x: rx - 5, y: 8))
                p.closeSubpath()
            }
            .fill(StudioTheme.recordRed)
            .allowsHitTesting(false)
        }
    }
}
