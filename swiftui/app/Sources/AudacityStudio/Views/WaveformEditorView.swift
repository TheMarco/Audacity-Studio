import SwiftUI

/// Pro Studio Split Waveform + Metal Spectral Frequency Display Editor
/// with floating glass Amplitude HUD and Spectral Marquee selection
struct WaveformEditorView: View {
    @Bindable var store: StudioStore

    @State private var hudGainDb: Double = 0.0

    private var activeTrack: TrackModel? { store.selectedTrack }
    private var activeClip: ClipModel? { store.selectedClip }

    var body: some View {
        VStack(spacing: 0) {
            // Subtle Contextual Action Strip
            HStack(spacing: 10) {
                if let tr = activeTrack {
                    Circle()
                        .fill(StudioTheme.trackColor(tr.colorIndex))
                        .frame(width: 7, height: 7)
                    Text(tr.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text("\(Int(tr.sampleRate ?? store.snapshot.sampleRate)) Hz  •  \((tr.channels ?? 2) == 1 ? "Mono" : "Stereo")")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(StudioTheme.textMuted)
                } else {
                    Text("No Audio Track Selected")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.textMuted)
                }

                Spacer()

                Group {
                    Picker("FFT", selection: $store.spectrogramFftSize) {
                        Text("FFT 512").tag(512)
                        Text("FFT 1024").tag(1024)
                        Text("FFT 2048").tag(2048)
                        Text("FFT 4096").tag(4096)
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 96)

                    Picker("Palette", selection: $store.spectrogramColormap) {
                        Text("Magma Thermal").tag(0)
                        Text("Glacier Cyan").tag(1)
                        Text("Monochrome").tag(2)
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 120)

                    Button {
                        store.captureNoisePrint()
                    } label: {
                        Label("Noise Print", systemImage: "waveform.badge.magnifyingglass")
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)

                    if store.snapshot.selection.hasSpectralRange {
                        Button {
                            _ = store.applyEffect(pluginId: "nyquist:spectral-delete")
                        } label: {
                            Label("Spectral Delete", systemImage: "wand.and.stars")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .frame(height: 22)
                                .background(StudioTheme.muteOrange, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.openEffectEditor("nyquist:SpectralEditParametricEQ")
                        } label: {
                            Text("Spectral EQ…")
                                .font(.system(size: 10.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(StudioTheme.bgPanel)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            // Split Waveform (Top) + Metal Spectral Frequency Display (Bottom)
            if let track = activeTrack, let clip = activeClip {
                GeometryReader { geo in
                    let specEnabled = store.showSpectralDisplay
                    let waveH = specEnabled ? geo.size.height * (1.0 - store.spectralSplitRatio) : geo.size.height
                    let specH = specEnabled ? max(80, geo.size.height * store.spectralSplitRatio - 6) : 0
                    let axisW: CGFloat = 44
                    let canvasW = max(200, geo.size.width - axisW)
                    let accent = StudioTheme.trackColor(track.colorIndex)

                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                let cols = max(128, min(2048, Int(canvasW)))
                                let peaksL = store.fetchWaveformPeaks(trackId: track.id, clip: clip, channel: 0, columns: cols)
                                VStack(spacing: 1) {
                                    MetalWaveformView(
                                        peaks: peaksL,
                                        accentColor: accent,
                                        backgroundColor: StudioTheme.bgVoid
                                    )
                                    if (track.channels ?? 2) >= 2 {
                                        let peaksR = store.fetchWaveformPeaks(trackId: track.id, clip: clip, channel: 1, columns: cols)
                                        MetalWaveformView(
                                            peaks: peaksR,
                                            accentColor: accent,
                                            backgroundColor: StudioTheme.bgVoid
                                        )
                                    }
                                }
                                .allowsHitTesting(false)

                                if store.snapshot.selection.hasTimeRange {
                                    let u0 = (store.snapshot.selection.t0 - clip.start) / max(0.001, clip.duration)
                                    let u1 = (store.snapshot.selection.t1 - clip.start) / max(0.001, clip.duration)
                                    let x0 = CGFloat(max(0, min(1, u0))) * canvasW
                                    let x1 = CGFloat(max(0, min(1, u1))) * canvasW
                                    Rectangle()
                                        .fill(StudioTheme.auditionBlue.opacity(0.18))
                                        .frame(width: max(2, x1 - x0), height: waveH)
                                        .offset(x: x0)
                                        .allowsHitTesting(false)
                                }

                                let pu = (store.transport.playhead - clip.start) / max(0.001, clip.duration)
                                if pu >= 0 && pu <= 1 {
                                    Rectangle()
                                        .fill(StudioTheme.recordRed)
                                        .frame(width: 1.25, height: waveH)
                                        .offset(x: CGFloat(pu) * canvasW)
                                        .allowsHitTesting(false)
                                }

                                // Double-Bezel Floating Apple Pro Glass Adjust Amplitude HUD
                                HStack(spacing: 9) {
                                    Image(systemName: "speaker.wave.2")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textSecondary)
                                    Text("Gain")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                    StudioRotaryKnob(
                                        value: $hudGainDb,
                                        range: -24...24,
                                        defaultValue: 0,
                                        accent: StudioTheme.auditionBlue,
                                        size: 26
                                    )
                                    Text(String(format: "%+.1f dB", hudGainDb))
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(StudioTheme.timecodeGreen)
                                        .frame(width: 56, alignment: .trailing)
                                    if abs(hudGainDb) > 0.05 {
                                        Button("Apply") {
                                            let ok = store.applyEffect(
                                                pluginId: "builtin:Amplify",
                                                paramsJson: String(format: "{\"Ratio\":%.5f,\"AllowClipping\":true}", pow(10.0, hudGainDb / 20.0))
                                            )
                                            if ok { hudGainDb = 0 }
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(StudioTheme.auditionBlue, in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                                .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                                .padding(14)
                            }
                            .frame(width: canvasW, height: waveH)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { val in
                                        let tA = clip.start + Double(max(0, min(1, val.startLocation.x / canvasW))) * clip.duration
                                        let tB = clip.start + Double(max(0, min(1, val.location.x / canvasW))) * clip.duration
                                        if abs(tB - tA) > 0.01 {
                                            store.setSelection(t0: min(tA, tB), t1: max(tA, tB))
                                        } else {
                                            store.seek(to: tB)
                                        }
                                    }
                            )

                            let dbTicks = ["0", "-6", "-12", "-∞", "-12", "-6", "0"]
                            VStack {
                                ForEach(Array(dbTicks.enumerated()), id: \.offset) { idx, lbl in
                                    Text(lbl)
                                        .font(.system(size: 8.5, design: .monospaced))
                                        .foregroundStyle(StudioTheme.textMuted)
                                    if idx < dbTicks.count - 1 { Spacer(minLength: 0) }
                                }
                            }
                            .padding(.vertical, 6)
                            .frame(width: axisW, height: waveH)
                            .background(StudioTheme.bgPanel)
                            .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                        }

                        if specEnabled {
                            Rectangle()
                                .fill(StudioTheme.bgHeader)
                                .frame(height: 6)
                                .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 0.75) }
                                .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 0.75) }
                                .overlay {
                                    Capsule()
                                        .fill(Color.white.opacity(0.22))
                                        .frame(width: 36, height: 2)
                                }
                                .onHover { inside in
                                    if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                                }
                                .gesture(
                                    DragGesture(minimumDistance: 1)
                                        .onChanged { val in
                                            let next = store.spectralSplitRatio - val.translation.height / max(200, geo.size.height)
                                            store.spectralSplitRatio = max(0.2, min(0.8, next))
                                        }
                                )

                            HStack(spacing: 0) {
                                ZStack(alignment: .topLeading) {
                                    let sw = max(128, min(768, Int(canvasW * 0.8)))
                                    let sh = max(96, min(384, Int(specH)))
                                    let matrix = store.fetchSpectrogramMatrix(
                                        trackId: track.id, clip: clip, t0: clip.start, t1: clip.end, width: sw, height: sh
                                    )
                                    MetalSpectrogramView(
                                        pixels: matrix,
                                        texWidth: sw,
                                        texHeight: sh,
                                        colormap: store.spectrogramColormap,
                                        selectionNormalized: normalizedSpectralRect(clip: clip, nyquist: store.snapshot.sampleRate * 0.5)
                                    )
                                    .allowsHitTesting(false)

                                    let spu = (store.transport.playhead - clip.start) / max(0.001, clip.duration)
                                    if spu >= 0 && spu <= 1 {
                                        Rectangle()
                                            .fill(StudioTheme.recordRed)
                                            .frame(width: 1.25, height: specH)
                                            .offset(x: CGFloat(spu) * canvasW)
                                            .allowsHitTesting(false)
                                    }

                                    if store.snapshot.selection.hasSpectralRange {
                                        Text(String(format: "%.0f Hz – %.0f Hz   •   %.2fs – %.2fs",
                                                    store.snapshot.selection.f0, store.snapshot.selection.f1,
                                                    store.snapshot.selection.t0, store.snapshot.selection.t1))
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 4)
                                            .background(.ultraThinMaterial, in: Capsule())
                                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                                            .padding(10)
                                    }
                                }
                                .frame(width: canvasW, height: specH)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 2)
                                        .onChanged { val in
                                            let nyq = store.snapshot.sampleRate * 0.5
                                            let u0 = max(0, min(1, Double(val.startLocation.x / canvasW)))
                                            let u1 = max(0, min(1, Double(val.location.x / canvasW)))
                                            let v0 = 1.0 - max(0, min(1, Double(val.startLocation.y / max(1, specH))))
                                            let v1 = 1.0 - max(0, min(1, Double(val.location.y / max(1, specH))))
                                            let f0 = 20.0 * pow(nyq / 20.0, min(v0, v1))
                                            let f1 = 20.0 * pow(nyq / 20.0, max(v0, v1))
                                            store.setSelection(
                                                t0: clip.start + min(u0, u1) * clip.duration,
                                                t1: clip.start + max(u0, u1) * clip.duration,
                                                f0: f0,
                                                f1: f1
                                            )
                                        }
                                )

                                let hzTicks = ["20k", "8k", "3k", "1k", "300", "80", "20Hz"]
                                VStack(alignment: .leading) {
                                    ForEach(Array(hzTicks.enumerated()), id: \.offset) { idx, hz in
                                        Text(hz)
                                            .font(.system(size: 8.5, design: .monospaced))
                                            .foregroundStyle(StudioTheme.textMuted)
                                        if idx < hzTicks.count - 1 { Spacer(minLength: 0) }
                                    }
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 5)
                                .frame(width: axisW, height: specH)
                                .background(StudioTheme.bgPanel)
                                .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
                            }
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
    }

    private func normalizedSpectralRect(clip: ClipModel, nyquist: Double) -> CGRect? {
        let sel = store.snapshot.selection
        guard sel.hasTimeRange && sel.hasSpectralRange else { return nil }
        let x0 = max(0, min(1, (sel.t0 - clip.start) / max(0.001, clip.duration)))
        let x1 = max(0, min(1, (sel.t1 - clip.start) / max(0.001, clip.duration)))
        let logSpan = log(max(21.0, nyquist) / 20.0)
        let y0 = max(0, min(1, log(max(20.0, sel.f0) / 20.0) / logSpan))
        let y1 = max(0, min(1, log(max(20.0, sel.f1) / 20.0) / logSpan))
        return CGRect(x: x0, y: y0, width: max(0.005, x1 - x0), height: max(0.01, y1 - y0))
    }
}
