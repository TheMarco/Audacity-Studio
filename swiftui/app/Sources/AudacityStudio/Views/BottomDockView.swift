import SwiftUI

/// Compact Final Cut Pro Status/Zoom Bar + Logic Pro Calibrated Mixing Console & Precision Analysis Dock
struct BottomDockView: View {
    @Bindable var store: StudioStore

    var body: some View {
        VStack(spacing: 0) {
            // Compact Studio Status, Selection Readout, Shuttle & Zoom Bar (always visible)
            StudioStatusRibbon(store: store)

            if store.showBottomDock {
                Group {
                    switch store.activeBottomTab {
                    case .mixer:
                        MultitrackMixerView(store: store)
                    case .analysis:
                        PrecisionAnalysisDockView(store: store)
                    }
                }
                .frame(height: 220)
                .background(StudioTheme.bgPanel)
            }
        }
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }
}

// ============================================================================
// Compact Final Cut Pro / Logic Pro Bottom Utility & Zoom Strip
// ============================================================================

private struct StudioStatusRibbon: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 12) {
            // Segmented Dock Mode Switcher (Mixer | Meters & Scope)
            HStack(spacing: 2) {
                ForEach(BottomDockTab.allCases) { tab in
                    let active = store.showBottomDock && store.activeBottomTab == tab
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                            if store.activeBottomTab == tab && store.showBottomDock {
                                store.showBottomDock = false
                            } else {
                                store.activeBottomTab = tab
                                store.showBottomDock = true
                            }
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(
                                active ? Color(white: 0.25) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

            // Selection Range HUD
            HStack(spacing: 10) {
                rangePill("IN", store.snapshot.selection.t0)
                rangePill("OUT", store.snapshot.selection.t1)
                rangePill("LEN", store.snapshot.selection.duration)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            // Subtle Status Message
            Text(store.statusMessage)
                .font(.system(size: 10.5))
                .foregroundStyle(StudioTheme.textMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            // Playback Speed Shuttle
            HStack(spacing: 6) {
                Text(String(format: "%.2fx", store.transport.speed))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioTheme.textSecondary)
                    .frame(width: 36, alignment: .trailing)
                LightroomSlider(
                    title: "",
                    value: Binding(
                        get: { store.transport.speed },
                        set: { store.setPlaybackSpeed($0) }
                    ),
                    range: 0.25...2.0,
                    defaultValue: 1.0,
                    accent: StudioTheme.auditionCyan,
                    compact: true
                )
                .frame(width: 70)
            }
            .help("Playback Speed Shuttle (Double-click to reset 1.0x)")

            Rectangle().fill(StudioTheme.borderSubtle).frame(width: 0.75, height: 14)

            // Timeline Horizontal Zoom Control
            HStack(spacing: 5) {
                ProIconButton(systemName: "minus.magnifyingglass", size: 20, iconSize: 10, helpText: "Zoom Out (-)") {
                    store.pixelsPerSecond = max(15, store.pixelsPerSecond * 0.75)
                }
                LightroomSlider(
                    title: "",
                    value: Binding(
                        get: { Double(store.pixelsPerSecond) },
                        set: { store.pixelsPerSecond = CGFloat($0) }
                    ),
                    range: 15...400,
                    defaultValue: 95,
                    accent: Color(white: 0.65),
                    compact: true
                )
                .frame(width: 82)
                ProIconButton(systemName: "plus.magnifyingglass", size: 20, iconSize: 10, helpText: "Zoom In (+)") {
                    store.pixelsPerSecond = min(400, store.pixelsPerSecond * 1.33)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func rangePill(_ title: String, _ seconds: Double) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(StudioTheme.textMuted)
            Text(formatTimecode(seconds))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(StudioTheme.textSecondary)
        }
    }
}

// ============================================================================
// Logic Pro Mixing Console (Calibrated Channel Strips + Pinned Master Bus)
// ============================================================================

private struct MultitrackMixerView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 6) {
                    ForEach(store.snapshot.tracks.filter(\.isWave)) { track in
                        MixerChannelStripView(store: store, track: track)
                    }

                    Button {
                        store.addWaveTrack(channels: 2)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 17, weight: .light))
                            Text("Add Track")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(StudioTheme.textMuted)
                        .frame(width: 78, height: 200)
                        .background(StudioTheme.bgVoid.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, style: StrokeStyle(lineWidth: 1, dash: [4])))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
            }

            Rectangle().fill(StudioTheme.border).frame(width: 1)

            MasterChannelStripView(store: store)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(StudioTheme.bgVoid.opacity(0.4))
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
    private var isSelected: Bool { store.selectedTrackId == track.id }

    var body: some View {
        VStack(spacing: 6) {
            // Subtle Color Role Top Bar + Name
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(accent)
                    .frame(height: 2.5)
                Text(track.name)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 5)
            }
            .frame(maxWidth: .infinity)
            .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            // Audio FX Insert Slots (Logic Pro blue pills)
            VStack(spacing: 2.5) {
                let slots = track.rack?.slots ?? []
                ForEach(0..<2, id: \.self) { i in
                    if i < slots.count {
                        Button {
                            store.openEffectEditor(slots[i].pluginId, trackId: track.id, slotIndex: slots[i].index)
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(slots[i].active ? StudioTheme.auditionBlue : StudioTheme.textMuted).frame(width: 4.5, height: 4.5)
                                Text(slots[i].name)
                                    .font(.system(size: 8.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(StudioTheme.auditionBlue.opacity(slots[i].active ? 0.25 : 0.08), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(StudioTheme.auditionBlue.opacity(0.35), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            store.selectedTrackId = track.id
                            store.rackTargetMaster = false
                            store.activeSidebarTab = .effects
                            store.showSidebar = true
                        } label: {
                            Text("Audio FX")
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(maxWidth: .infinity, maxHeight: 16)
                                .background(StudioTheme.bgVoid.opacity(0.45), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Rotary Pan Knob + M / S Buttons
            HStack(spacing: 7) {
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
                    miniBtn("S", active: track.solo ?? false, color: StudioTheme.soloYellow, darkText: true) { store.toggleSolo(track.id) }
                }
            }

            // Calibrated Console Fader + Dual Segmented Stereo Meter
            HStack(spacing: 7) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(track.gainDb ?? 0) },
                        set: { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                    ),
                    accent: accent
                )
                .frame(width: 30, height: 82)

                StudioLevelMeter(peakL: reading.peakL, peakR: reading.peakR, vertical: true)
                    .frame(width: 13, height: 82)
            }

            Text(String(format: "%+.1f dB", track.gainDb ?? 0))
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 3.5))
        }
        .padding(7)
        .frame(width: 100, height: 202)
        .background(
            LinearGradient(
                colors: [isSelected ? Color(white: 0.175) : Color(white: 0.135), Color(white: 0.105)],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? accent.opacity(0.65) : StudioTheme.borderLight, lineWidth: isSelected ? 1 : 0.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        .onTapGesture { store.selectOnlyWaveTrack(track.id) }
    }

    private func miniBtn(_ title: String, active: Bool, color: Color, darkText: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: .rounded))
                .frame(width: 22, height: 14)
                .foregroundStyle(active ? (darkText ? Color.black.opacity(0.85) : .white) : StudioTheme.textSecondary)
                .background(active ? color : Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

private struct MasterChannelStripView: View {
    @Bindable var store: StudioStore

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("STEREO OUT")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                Button {
                    store.rackTargetMaster = true
                    store.activeSidebarTab = .effects
                    store.showSidebar = true
                } label: {
                    Text("FX \(store.snapshot.masterRack.slots.count)")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 3.5))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            HStack(spacing: 10) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(store.snapshot.masterGainDb) },
                        set: { store.setMasterGainDb(Float($0)) }
                    ),
                    accent: StudioTheme.auditionBlue
                )
                .frame(width: 32, height: 132)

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
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(StudioTheme.timecodeGreen)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(StudioTheme.bgVoid.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(8)
        .frame(width: 124, height: 202)
        .background(
            LinearGradient(
                colors: [Color(white: 0.165), Color(white: 0.11)],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(StudioTheme.auditionBlue.opacity(0.45), lineWidth: 0.85)
        )
        .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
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
            let capH: CGFloat = 18
            let travel = max(1, h - capH)
            let yPos = travel * (1.0 - norm)

            ZStack(alignment: .top) {
                // Calibrated console dB tick marks behind fader
                Canvas { ctx, size in
                    let marks: [Double] = [12, 6, 0, -6, -12, -24, -36, -48]
                    for db in marks {
                        let frac = 1.0 - (db - minDb) / (maxDb - minDb)
                        let y = capH * 0.5 + travel * CGFloat(frac)
                        let isZero = abs(db) < 0.1
                        let tickW: CGFloat = isZero ? 11 : 6
                        var p = Path()
                        p.move(to: CGPoint(x: 1, y: y))
                        p.addLine(to: CGPoint(x: 1 + tickW, y: y))
                        p.move(to: CGPoint(x: size.width - 1 - tickW, y: y))
                        p.addLine(to: CGPoint(x: size.width - 1, y: y))
                        ctx.stroke(p, with: .color(Color.white.opacity(isZero ? 0.55 : 0.16)), lineWidth: isZero ? 1 : 0.65)
                    }
                }
                .allowsHitTesting(false)

                // Recessed fader groove
                Capsule()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: 4, height: h)
                    .overlay(alignment: .bottom) {
                        Capsule()
                            .fill(accent.opacity(0.7))
                            .frame(width: 2.5, height: max(0, h * norm))
                    }
                    .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 0.5))

                // Machined brushed-aluminum Logic Pro fader cap
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(white: 0.48), location: 0.0),
                                .init(color: Color(white: 0.28), location: 0.44),
                                .init(color: Color(white: 0.18), location: 0.50),
                                .init(color: Color(white: 0.30), location: 0.56),
                                .init(color: Color(white: 0.42), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 24, height: capH)
                    .overlay {
                        Rectangle().fill(Color.white.opacity(0.92)).frame(width: 18, height: 1.25)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.75), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.7), radius: 2.5, y: 1.5)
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
// Mastering Analysis Dock (RTA Spectrum + Lissajous Phase Scope + Master dBFS)
// ============================================================================

private struct PrecisionAnalysisDockView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 12) {
            // 1. Live 60fps Real-Time Frequency Analyzer
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("REAL-TIME SPECTRUM (RTA)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Button("Plot Spectrum…") { store.showPlotSpectrumSheet = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                Canvas { ctx, size in
                    let bars = store.liveSpectrumDb
                    guard bars.count > 2 else { return }

                    for frac in [0.2, 0.4, 0.6, 0.8] {
                        var g = Path()
                        let y = size.height * frac
                        g.move(to: CGPoint(x: 0, y: y))
                        g.addLine(to: CGPoint(x: size.width, y: y))
                        ctx.stroke(g, with: .color(Color.white.opacity(0.05)), lineWidth: 0.75)
                    }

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
                        Gradient(colors: [StudioTheme.auditionCyan.opacity(0.35), StudioTheme.auditionBlue.opacity(0.04)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    ))
                    ctx.stroke(linePath, with: .color(StudioTheme.auditionCyan), lineWidth: 1.5)
                }
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))
            }
            .frame(maxWidth: .infinity)

            // 2. Stereo Phase Scope
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("GONIOMETER")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Text(String(format: "φ %+.2f", store.stereoCorrelation))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(store.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed)
                }

                Canvas { ctx, size in
                    let cx = size.width * 0.5
                    let cy = size.height * 0.5
                    let r = min(cx, cy) - 7

                    ctx.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                               with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)
                    var axes = Path()
                    axes.move(to: CGPoint(x: cx - r, y: cy))
                    axes.addLine(to: CGPoint(x: cx + r, y: cy))
                    axes.move(to: CGPoint(x: cx, y: cy - r))
                    axes.addLine(to: CGPoint(x: cx, y: cy + r))
                    ctx.stroke(axes, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)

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
                    ctx.stroke(p, with: .color(StudioTheme.timecodeGreen.opacity(0.88)), lineWidth: 1.2)
                }
                .frame(width: 174)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))

                GeometryReader { geo in
                    let norm = CGFloat((store.stereoCorrelation + 1.0) * 0.5)
                    ZStack(alignment: .leading) {
                        Capsule().fill(StudioTheme.bgVoid)
                        Capsule()
                            .fill(store.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed)
                            .frame(width: 8)
                            .offset(x: max(0, min(geo.size.width - 8, geo.size.width * norm - 4)))
                    }
                }
                .frame(width: 174, height: 6)
            }

            // 3. Large Precision Master dBFS Meter
            VStack(alignment: .leading, spacing: 5) {
                Text("OUTPUT dBFS")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(StudioTheme.textMuted)
                StudioLevelMeter(
                    peakL: store.meters.master.peakL,
                    peakR: store.meters.master.peakR,
                    holdL: store.masterPeakHoldL,
                    holdR: store.masterPeakHoldR,
                    vertical: true,
                    showScale: true
                )
                .frame(width: 56)
                .padding(7)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))
            }
        }
        .padding(12)
    }
}
