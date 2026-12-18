import SwiftUI

struct BottomDockView: View {
    @Bindable var store: StudioStore

    var body: some View {
        VStack(spacing: 0) {
            // Top: Adobe Audition Transport + Digital Emerald Timecode Bar (always visible!)
            TransportBarView(store: store)

            // Expandable Bottom Dock (Real-Time Multitrack Mixer OR Precision Meters/FFT/Phase Scope)
            if store.showBottomDock {
                VStack(spacing: 0) {
                    // Dock Tab Header
                    HStack(spacing: 10) {
                        ForEach(BottomDockTab.allCases) { tab in
                            let active = store.activeBottomTab == tab
                            Button {
                                store.activeBottomTab = tab
                            } label: {
                                Text(tab.rawValue.uppercased())
                                    .font(.system(size: 10, weight: .bold))
                                    .tracking(0.7)
                                    .foregroundStyle(active ? StudioTheme.auditionCyan : StudioTheme.textMuted)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(active ? StudioTheme.bgPanel : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        Text(store.statusMessage)
                            .font(.system(size: 10.5))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(StudioTheme.bgVoid)
                    .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

                    Group {
                        switch store.activeBottomTab {
                        case .mixer:
                            MultitrackMixerView(store: store)
                        case .analysis:
                            PrecisionAnalysisDockView(store: store)
                        }
                    }
                    .frame(height: 215)
                }
            }
        }
        .background(StudioTheme.bgPanel)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }
}

// ============================================================================
// Adobe Audition Transport & Emerald-Cyan Digital Timecode Bar
// ============================================================================

struct TransportBarView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 14) {
            // Iconic Recessed Matte Digital Timecode Display
            HStack(spacing: 8) {
                Text(formatTimecode(store.transport.playhead, format: store.timeFormat, tempo: store.snapshot.tempo, sampleRate: store.snapshot.sampleRate))
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .foregroundStyle(store.transport.recording ? StudioTheme.recordRed : StudioTheme.timecodeGreen)
                    .frame(minWidth: 122, alignment: .leading)

                if store.transport.recording {
                    Circle()
                        .fill(StudioTheme.recordRed)
                        .frame(width: 8, height: 8)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))

            // Transport Buttons (Rewind, Stop, Play/Pause, Record, Loop, Monitor)
            HStack(spacing: 5) {
                transportBtn(icon: "backward.end.fill", active: false) { store.seek(to: 0) }
                    .help("Return to Start (Home)")

                transportBtn(icon: "stop.fill", active: false) { store.stopTransport() }
                    .help("Stop")

                transportBtn(
                    icon: (store.transport.playing && !store.transport.paused) ? "pause.fill" : "play.fill",
                    active: store.transport.playing && !store.transport.paused,
                    activeColor: StudioTheme.meterGreen
                ) { store.togglePlayPause() }
                .help("Play / Pause (Space)")

                transportBtn(
                    icon: "record.circle.fill",
                    active: store.transport.recording,
                    activeColor: StudioTheme.recordRed
                ) { store.toggleRecord() }
                .help("Record (⇧R)")

                transportBtn(
                    icon: "repeat",
                    active: store.loopEnabled,
                    activeColor: StudioTheme.auditionCyan
                ) { store.loopEnabled.toggle() }
                .help("Loop Playback (L)")

                transportBtn(
                    icon: "mic.fill",
                    active: store.transport.monitoring,
                    activeColor: StudioTheme.auditionBlue
                ) { store.toggleMonitoring() }
                .help("Live Input Monitoring")
            }

            // Playback Speed Shuttle
            HStack(spacing: 4) {
                Text(String(format: "%.2fx", store.transport.speed))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .frame(width: 38, alignment: .trailing)
                Slider(
                    value: Binding(
                        get: { store.transport.speed },
                        set: { store.setPlaybackSpeed($0) }
                    ),
                    in: 0.25...2.0
                )
                .frame(width: 72)
                .controlSize(.mini)
                .onTapGesture(count: 2) { store.setPlaybackSpeed(1.0) }
            }
            .help("Playback Speed Shuttle (Double-click to reset 1.0x)")

            Spacer(minLength: 8)

            // Selection Start / End / Duration Readout (Audition HUD)
            HStack(spacing: 10) {
                timeField("START", store.snapshot.selection.t0)
                timeField("END", store.snapshot.selection.t1)
                timeField("DUR", store.snapshot.selection.duration)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.borderSubtle, lineWidth: 1))

            // Compact Live Master Stereo Output Meter + Resettable CLIP LED
            HStack(spacing: 6) {
                StudioLevelMeter(
                    peakL: store.meters.master.peakL,
                    peakR: store.meters.master.peakR,
                    holdL: store.masterPeakHoldL,
                    holdR: store.masterPeakHoldR,
                    vertical: false
                )
                .frame(width: 110, height: 16)

                Button {
                    store.masterClipped = false
                } label: {
                    Text("CLIP")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(store.masterClipped ? .white : StudioTheme.textMuted)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(store.masterClipped ? StudioTheme.recordRed : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help("Click to reset Master Clip Indicator")
            }

            // Timeline Horizontal Zoom Controls
            HStack(spacing: 4) {
                Button { store.pixelsPerSecond = max(15, store.pixelsPerSecond * 0.75) } label: {
                    Image(systemName: "minus.magnifyingglass").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                Slider(value: $store.pixelsPerSecond, in: 15...400)
                    .frame(width: 72)
                    .controlSize(.mini)
                Button { store.pixelsPerSecond = min(400, store.pixelsPerSecond * 1.33) } label: {
                    Image(systemName: "plus.magnifyingglass").font(.system(size: 11))
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(StudioTheme.textSecondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func transportBtn(icon: String, active: Bool, activeColor: Color = StudioTheme.auditionCyan, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 30, height: 26)
                .foregroundStyle(active ? StudioTheme.bgVoid : StudioTheme.textPrimary)
                .background(active ? activeColor : StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(active ? activeColor : StudioTheme.border, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
    }

    private func timeField(_ title: String, _ seconds: Double) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(StudioTheme.textMuted)
            Text(formatTimecode(seconds))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(StudioTheme.textPrimary)
        }
    }
}

// ============================================================================
// Adobe Audition Real-Time Multitrack Mixer (Channel Strips + Master Bus)
// ============================================================================

private struct MultitrackMixerView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 0) {
            // Scrollable Audio Track Channel Strips
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 6) {
                    ForEach(store.snapshot.tracks.filter(\.isWave)) { track in
                        MixerChannelStripView(store: store, track: track)
                    }

                    // Add track button right inside mixer
                    Button {
                        store.addWaveTrack(channels: 2)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 18))
                            Text("Add Track")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(StudioTheme.textMuted)
                        .frame(width: 78, height: 196)
                        .background(StudioTheme.bgVoid.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioTheme.borderSubtle, style: StrokeStyle(lineWidth: 1, dash: [4])))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }

            Rectangle().fill(StudioTheme.border).frame(width: 1)

            // Pinned Studio MASTER Bus Strip
            MasterChannelStripView(store: store)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(StudioTheme.bgVoid.opacity(0.45))
        }
    }
}

private struct MixerChannelStripView: View {
    @Bindable var store: StudioStore
    let track: TrackModel

    private var accent: Color { StudioTheme.trackColor(track.colorIndex) }
    private var reading: ChannelMeterReading {
        store.meters.tracks[String(track.id)] ?? ChannelMeterReading()
    }

    var body: some View {
        VStack(spacing: 5) {
            // Track Color Banner + Name
            HStack(spacing: 4) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(track.name)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(StudioTheme.bgHeader, in: RoundedRectangle(cornerRadius: 4))

            // Mini FX Insert Slots (Audition Mixer Rack Preview!)
            VStack(spacing: 2) {
                let slots = track.rack?.slots ?? []
                ForEach(0..<2, id: \.self) { i in
                    if i < slots.count {
                        Button {
                            store.openEffectEditor(slots[i].pluginId, trackId: track.id, slotIndex: slots[i].index)
                        } label: {
                            HStack(spacing: 3) {
                                Circle().fill(slots[i].active ? StudioTheme.auditionCyan : StudioTheme.textMuted).frame(width: 5, height: 5)
                                Text(slots[i].name)
                                    .font(.system(size: 8.5, weight: .medium))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 4)
                            .frame(height: 15)
                            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            store.selectedTrackId = track.id
                            store.rackTargetMaster = false
                            store.activeSidebarTab = .effects
                            store.showSidebar = true
                        } label: {
                            Text("+ FX Slot")
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(maxWidth: .infinity, maxHeight: 15)
                                .background(StudioTheme.bgVoid.opacity(0.4), in: RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Rotary Pan Knob + M / S Buttons
            HStack(spacing: 6) {
                StudioRotaryKnob(
                    value: Binding(
                        get: { Double(track.pan ?? 0) },
                        set: { store.setTrackPan(track.id, pan: Float($0)) }
                    ),
                    range: -1...1,
                    defaultValue: 0,
                    accent: accent,
                    size: 24
                )
                VStack(spacing: 3) {
                    miniBtn("M", active: track.mute ?? false, color: StudioTheme.muteOrange) { store.toggleMute(track.id) }
                    miniBtn("S", active: track.solo ?? false, color: StudioTheme.soloYellow) { store.toggleSolo(track.id) }
                }
            }

            // Vertical Studio dB Fader + Dual Stereo Meter
            HStack(spacing: 8) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(track.gainDb ?? 0) },
                        set: { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                    ),
                    accent: accent
                )
                .frame(width: 28, height: 84)

                StudioLevelMeter(peakL: reading.peakL, peakR: reading.peakR, vertical: true)
                    .frame(width: 14, height: 84)
            }

            Text(String(format: "%+.1f dB", track.gainDb ?? 0))
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(StudioTheme.timecodeGreen)
        }
        .padding(6)
        .frame(width: 96, height: 198)
        .background(store.selectedTrackId == track.id ? StudioTheme.bgElevated : StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(store.selectedTrackId == track.id ? accent.opacity(0.75) : StudioTheme.border, lineWidth: 1))
        .onTapGesture { store.selectOnlyWaveTrack(track.id) }
    }

    private func miniBtn(_ title: String, active: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .frame(width: 22, height: 14)
                .foregroundStyle(active ? StudioTheme.bgVoid : StudioTheme.textSecondary)
                .background(active ? color : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
    }
}

private struct MasterChannelStripView: View {
    @Bindable var store: StudioStore

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text("MASTER")
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .foregroundStyle(StudioTheme.auditionCyan)
                Spacer()
                Button {
                    store.rackTargetMaster = true
                    store.activeSidebarTab = .effects
                    store.showSidebar = true
                } label: {
                    Text("FX \(store.snapshot.masterRack.slots.count)")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.bgVoid)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(StudioTheme.auditionCyan, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(StudioTheme.bgHeader, in: RoundedRectangle(cornerRadius: 4))

            HStack(spacing: 10) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(store.snapshot.masterGainDb) },
                        set: { store.setMasterGainDb(Float($0)) }
                    ),
                    accent: StudioTheme.auditionCyan
                )
                .frame(width: 30, height: 132)

                StudioLevelMeter(
                    peakL: store.meters.master.peakL,
                    peakR: store.meters.master.peakR,
                    holdL: store.masterPeakHoldL,
                    holdR: store.masterPeakHoldR,
                    vertical: true,
                    showScale: true
                )
                .frame(width: 44, height: 132)
            }

            Text(String(format: "%+.1f dB", store.snapshot.masterGainDb))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(StudioTheme.timecodeGreen)
        }
        .padding(7)
        .frame(width: 118, height: 198)
        .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.auditionCyan.opacity(0.5), lineWidth: 1))
    }
}

private struct VerticalStudioFader: View {
    @Binding var valueDb: Double
    let accent: Color

    private let minDb: Double = -48.0
    private let maxDb: Double = 12.0

    private var norm: CGFloat {
        CGFloat(max(0, min(1, (valueDb - minDb) / (maxDb - minDb))))
    }

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let capH: CGFloat = 16
            let travel = max(1, h - capH)
            let yPos = travel * (1.0 - norm)

            ZStack(alignment: .top) {
                // Fader rail groove
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.black.opacity(0.8))
                    .frame(width: 5, height: h)
                    .overlay(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(accent.opacity(0.75))
                            .frame(width: 3, height: max(0, h * norm))
                    }

                // 0 dB unity tick mark
                let zeroY = h * CGFloat(maxDb / (maxDb - minDb))
                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 18, height: 1)
                    .offset(y: zeroY)

                // Hardware fader cap
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Color(white: 0.42), Color(white: 0.22)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 24, height: capH)
                    .overlay {
                        Rectangle().fill(Color.white.opacity(0.9)).frame(width: 16, height: 1.5)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.7), lineWidth: 1))
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    .offset(y: yPos)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let frac = 1.0 - max(0, min(1, Double((val.location.y - capH * 0.5) / travel)))
                        valueDb = minDb + frac * (maxDb - minDb)
                    }
            )
            .onTapGesture(count: 2) {
                valueDb = 0.0
            }
        }
    }
}

// ============================================================================
// Precision Meters + Live 60fps FFT Spectrum Analyzer + Stereo Phase Scope
// ============================================================================

private struct PrecisionAnalysisDockView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 12) {
            // 1. Live 60fps Real-Time Frequency Spectrum Analyzer (RTA)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("REAL-TIME FREQUENCY ANALYSIS (RTA)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(StudioTheme.auditionCyan)
                    Spacer()
                    Button("Full Plot Spectrum…") { store.showPlotSpectrumSheet = true }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                }

                Canvas { ctx, size in
                    let bars = store.liveSpectrumDb
                    guard bars.count > 2 else { return }

                    // Horizontal dB grid
                    for frac in [0.2, 0.4, 0.6, 0.8] {
                        var g = Path()
                        let y = size.height * frac
                        g.move(to: CGPoint(x: 0, y: y))
                        g.addLine(to: CGPoint(x: size.width, y: y))
                        ctx.stroke(g, with: .color(Color.white.opacity(0.06)), lineWidth: 1)
                    }

                    // Filled spectrum area + bright neon curve
                    var fillPath = Path()
                    var linePath = Path()
                    for (i, db) in bars.enumerated() {
                        let x = size.width * CGFloat(i) / CGFloat(bars.count - 1)
                        let norm = CGFloat(max(0, min(1, (db + 96.0) / 96.0)))
                        let y = size.height * (1.0 - norm)
                        if i == 0 {
                            fillPath.move(to: CGPoint(x: 0, y: size.height))
                            fillPath.addLine(to: CGPoint(x: x, y: y))
                            linePath.move(to: CGPoint(x: x, y: y))
                        } else {
                            fillPath.addLine(to: CGPoint(x: x, y: y))
                            linePath.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                    fillPath.closeSubpath()

                    ctx.fill(fillPath, with: .linearGradient(
                        Gradient(colors: [StudioTheme.auditionCyan.opacity(0.45), StudioTheme.auditionBlue.opacity(0.05)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    ))
                    ctx.stroke(linePath, with: .color(StudioTheme.auditionCyan), lineWidth: 1.5)
                }
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
            }
            .frame(maxWidth: .infinity)

            // 2. Stereo Phase Correlation Meter + Lissajous Goniometer
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("PHASE SCOPE")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(StudioTheme.auditionCyan)
                    Spacer()
                    Text(String(format: "φ %+.2f", store.stereoCorrelation))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(store.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed)
                }

                Canvas { ctx, size in
                    let cx = size.width * 0.5
                    let cy = size.height * 0.5
                    let r = min(cx, cy) - 6

                    // Crosshair & circle
                    ctx.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                               with: .color(Color.white.opacity(0.1)), lineWidth: 1)
                    var axes = Path()
                    axes.move(to: CGPoint(x: cx - r, y: cy))
                    axes.addLine(to: CGPoint(x: cx + r, y: cy))
                    axes.move(to: CGPoint(x: cx, y: cy - r))
                    axes.addLine(to: CGPoint(x: cx, y: cy + r))
                    ctx.stroke(axes, with: .color(Color.white.opacity(0.08)), lineWidth: 1)

                    // Mid/Side Lissajous plot
                    let count = min(256, min(store.scopeLeft.count, store.scopeRight.count))
                    var p = Path()
                    for i in 0..<count {
                        let l = CGFloat(store.scopeLeft[i])
                        let ri = CGFloat(store.scopeRight[i])
                        let x = cx + (l - ri) * 0.65 * r
                        let y = cy - (l + ri) * 0.65 * r
                        if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                        else { p.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    ctx.stroke(p, with: .color(StudioTheme.timecodeGreen.opacity(0.85)), lineWidth: 1.2)
                }
                .frame(width: 170)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))

                // Phase correlation bar (-1 .. 0 .. +1)
                GeometryReader { geo in
                    let norm = CGFloat((store.stereoCorrelation + 1.0) * 0.5)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(StudioTheme.bgVoid)
                        Rectangle()
                            .fill(store.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed)
                            .frame(width: 6)
                            .offset(x: max(0, min(geo.size.width - 6, geo.size.width * norm - 3)))
                    }
                }
                .frame(width: 170, height: 8)
            }

            // 3. Large Studio Master Precision Meters
            VStack(alignment: .leading, spacing: 4) {
                Text("MASTER dBFS")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(StudioTheme.auditionCyan)
                StudioLevelMeter(
                    peakL: store.meters.master.peakL,
                    peakR: store.meters.master.peakR,
                    holdL: store.masterPeakHoldL,
                    holdR: store.masterPeakHoldR,
                    vertical: true,
                    showScale: true
                )
                .frame(width: 56)
                .padding(6)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
            }
        }
        .padding(10)
    }
}
