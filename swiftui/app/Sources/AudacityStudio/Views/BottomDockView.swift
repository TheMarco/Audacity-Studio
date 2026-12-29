import SwiftUI
import AppKit

/// Compact Status/Zoom Ribbon + Resizable Flat Hairline-Separated Logic Pro Console Mixer & Calibrated Analysis Dock
struct BottomDockView: View {
    @Bindable var store: StudioStore
    let dockHeight: CGFloat
    @State private var dragStartDockHeight: CGFloat? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Top Resizable Grip Handle when Dock is expanded
            if store.dockVisible {
                Rectangle()
                    .fill(StudioTheme.bgHeader)
                    .frame(height: 6)
                    .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
                    .overlay {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 36, height: 2)
                    }
                    .studioCursor(.resizeUpDown)
                    .onTapGesture(count: 2) { store.preferredDockHeight = nil }
                    .modifier(StudioAdjustment(
                        name: "Dock height", display: "\(Int(dockHeight)) points", value: dockHeight,
                        range: 210...380, step: 10, reset: 264, set: { store.preferredDockHeight = $0 }
                    ))
                    .help("Resize dock · Double-click for automatic height")
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { val in
                                if dragStartDockHeight == nil {
                                    dragStartDockHeight = dockHeight
                                }
                                let next = (dragStartDockHeight ?? dockHeight) - val.translation.height
                                store.preferredDockHeight = max(210, min(380, next))
                            }
                            .onEnded { _ in
                                dragStartDockHeight = nil
                            }
                    )
            }

            // Compact Studio Status, Selection Readout, Speed Shuttle & Logarithmic Zoom Ribbon
            StudioStatusRibbon(store: store, telemetry: store.telemetry)

            if store.dockVisible {
                Group {
                    switch store.activeBottomTab {
                    case .mixer:
                        MultitrackMixerView(store: store, dockHeight: dockHeight)
                    case .picture:
                        PictureDock(store: store)
                    case .analysis:
                        PrecisionAnalysisDockView(store: store, telemetry: store.telemetry)
                    }
                }
                .frame(height: dockHeight)
                .background(StudioTheme.bgPanel)
            }
        }
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .top) {
            if !store.dockVisible {
                Rectangle().fill(StudioTheme.border).frame(height: 1)
            }
        }
    }
}

// ============================================================================
// Compact Status, Shuttle & Full-Range Logarithmic Zoom Ribbon (0.05..24,000 px/s)
// ============================================================================

private struct StudioStatusRibbon: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore

    @State private var width: CGFloat = 1200

    // Logarithmic zoom range: 0.05 px/s (4h podcast) .. 24,000 px/s (sample-level editing)
    private let minLogZoom = log2(0.05)
    private let maxLogZoom = log2(24000.0)

    private var zoomLabel: String {
        let zoom = store.editorMode == .waveform ? store.waveformTimeZoom : store.timelineMagnification
        if zoom < 0.01 { return "<0.01×" }
        if zoom < 10 { return String(format: "%.2f×", zoom) }
        if zoom < 100 { return String(format: "%.1f×", zoom) }
        return String(format: "%.0f×", zoom)
    }

    var body: some View {
        HStack(spacing: width < 990 ? 8 : 12) {
            // Segmented Dock Mode Switcher (Mixer | Meters & Scope)
            HStack(spacing: 2) {
                ForEach(BottomDockTab.allCases) { tab in
                    let active = store.dockVisible && store.activeBottomTab == tab
                    Button {
                        store.toggleDock(tab)
                    } label: {
                        Text(width < 990 && tab == .analysis ? "Meters" : tab.rawValue)
                            .font(StudioTheme.labelFont.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(
                                active ? Color(white: 0.24) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .help(tab == .mixer ? "Toggle Mixer (⌘3)" : tab == .picture ? "Toggle reference picture" : "Toggle Meters & Scope (⌘4)")
                }
            }
            .padding(2)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

            .fixedSize()

            // Selection Range Readout
            let selection = store.snapshot.selection
            if selection.hasTimeRange {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        rangePill("IN", selection.t0)
                        rangePill("OUT", selection.t1)
                        rangePill("LEN", selection.duration, duration: true)
                    }.fixedSize()
                    rangePill("LEN", selection.duration, duration: true).fixedSize()
                }
                .layoutPriority(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                .help("In \(store.formatTime(selection.t0)) · Out \(store.formatTime(selection.t1))")
            }
            if telemetry.countInSeconds > 0 {
                Label("Count-in  \(telemetry.countInSeconds) s", systemImage: "metronome")
                    .font(StudioTheme.valueFont).monospacedDigit().foregroundStyle(StudioTheme.auditionCyan)
                    .fixedSize().layoutPriority(2)
            } else if !telemetry.punchStatus.isEmpty {
                Label(telemetry.punchStatus, systemImage: "record.circle.fill")
                    .font(StudioTheme.valueFont).foregroundStyle(StudioTheme.recordRed).fixedSize().layoutPriority(2)
            } else if !selection.hasTimeRange || width >= 1030 {
                Text(store.statusMessage)
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(1)
                    .help(store.statusMessage)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text(telemetry.shuttle == 0 ? "Speed" : "JKL")
                    .font(StudioTheme.badgeFont)
                    .foregroundStyle(StudioTheme.textSecondary)
                Text(telemetry.shuttle == 0 ? String(format: "%.2f×", telemetry.speed) : String(format: "%+.0f×", telemetry.shuttle))
                    .font(StudioTheme.valueFont)
                    .monospacedDigit()
                    .foregroundStyle(telemetry.speed == 1 ? StudioTheme.textSecondary : StudioTheme.auditionCyan)
                    .frame(width: 40, alignment: .trailing)
                LightroomSlider(
                    title: "",
                    value: Binding(
                        get: { telemetry.speed },
                        set: { store.setPlaybackSpeed($0) }
                    ),
                    range: 0.25...2.5,
                    defaultValue: 1.0,
                    accent: StudioTheme.auditionCyan,
                    valueFormatter: { String(format: "%.2f×", $0) },
                    compact: true, adjustmentName: "Playback speed", step: 0.05, jumpOnClick: true
                )
                .frame(width: 72).disabled(telemetry.shuttle != 0)
            }
            .fixedSize()
            .help("Playback speed · Press Space to listen. Double-click the slider for normal speed.")

            Rectangle().fill(StudioTheme.borderSubtle).frame(width: 1, height: 14)

            // Logarithmic Zoom (0.05..24,000 px/s in Multitrack OR span zoom in Waveform!) + One-Click Fit
            HStack(spacing: 5) {
                Menu {
                    Picker("Waveform height", selection: $store.waveformMagnification) {
                        ForEach(WaveformMagnification.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.and.down")
                        Text(store.waveformMagnification.rawValue)
                    }
                    .font(StudioTheme.badgeFont)
                    .foregroundStyle(store.waveformMagnification == .original ? StudioTheme.textSecondary : StudioTheme.auditionCyan)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Waveform height")
                .accessibilityValue(store.waveformMagnification.title)
                .help("Vertical waveform zoom · Changes the display only, never the sound")
                Button("Fit") {
                    store.fitSessionToViewport()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.badgeFont)
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .help("Fit Entire Session to Window (⌘0)")

                Text("Zoom")
                    .font(StudioTheme.badgeFont)
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.leading, 5)
                Text(zoomLabel)
                    .font(StudioTheme.valueFont.monospacedDigit())
                    .foregroundStyle(StudioTheme.textPrimary)
                    .frame(width: 56, alignment: .trailing)
                    .help("Time zoom relative to the entire recording")
                ProIconButton(systemName: "minus.magnifyingglass", size: 22, iconSize: 10.5, helpText: "Zoom Out (-)") {
                    store.zoom(by: 0.70)
                }
                if store.editorMode == .waveform {
                    LightroomSlider(
                        title: "",
                        value: Binding(
                            get: { log2(store.waveformTimeZoom) },
                            set: { logZoom in
                                let targetSpan = max(store.minimumWaveformSpan, min(1.0, 1.0 / pow(2.0, logZoom)))
                                store.setWaveformZoom(span: targetSpan)
                            }
                        ),
                        range: 0.0...log2(1 / store.minimumWaveformSpan),
                        defaultValue: 0.0,
                        accent: Color(white: 0.65),
                        valueFormatter: { String(format: "%.2f×", pow(2, $0)) },
                        compact: true, adjustmentName: "Waveform zoom", step: 0.25, jumpOnClick: true
                    )
                    .frame(width: 96)
                    .help("Click or drag to zoom around the playhead. Double-click to fit.")
                } else {
                    LightroomSlider(
                        title: "",
                        value: Binding(
                            get: { log2(max(0.05, Double(store.pixelsPerSecond))) },
                            set: { nextLog in
                                if nextLog == log2(store.fittedScale) {
                                    store.fitSessionToViewport()
                                } else {
                                    store.setZoom(pixelsPerSecond: CGFloat(pow(2.0, nextLog)))
                                }
                            }
                        ),
                        range: minLogZoom...maxLogZoom,
                        defaultValue: log2(store.fittedScale),
                        accent: Color(white: 0.65),
                        valueFormatter: { String(format: "%.2f pixels per second", pow(2, $0)) },
                        compact: true, adjustmentName: "Timeline zoom", step: 0.25, jumpOnClick: true
                    )
                    .frame(width: 96)
                    .help("Click or drag to zoom around the playhead. Double-click to fit.")
                }
                ProIconButton(systemName: "plus.magnifyingglass", size: 22, iconSize: 10.5, helpText: "Zoom In (+)") {
                    store.zoom(by: 1.42)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func rangePill(_ title: String, _ seconds: Double, duration: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(StudioTheme.badgeFont)
                .foregroundStyle(StudioTheme.textMuted)
            Text(store.formatTime(seconds, duration: duration))
                .font(StudioTheme.scaleFont)
                .monospacedDigit()
                .foregroundStyle(StudioTheme.textSecondary)
        }
    }
}

// ============================================================================
// Flat Hairline-Separated Logic Pro Console Mixer (NO miniature shadowed cards!)
// ============================================================================

private struct MultitrackMixerView: View {
    @Bindable var store: StudioStore
    let dockHeight: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 0) {
                    ForEach(store.snapshot.tracks.filter(\.isWave)) { track in
                        MixerChannelStripView(store: store, track: track, dockHeight: dockHeight)
                        Rectangle().fill(StudioTheme.border).frame(width: 1)
                    }

                    // Clean flat Add Track column
                    Button {
                        store.addWaveTrack(channels: 2)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 18, weight: .light))
                            Text("Add Track")
                                .font(StudioTheme.captionFont)
                        }
                        .foregroundStyle(StudioTheme.textMuted)
                        .frame(width: 84, height: dockHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Rectangle().fill(StudioTheme.border).frame(width: 1)

            // Pinned Master Bus Strip on right
            MasterChannelStripView(store: store, dockHeight: dockHeight)
        }
    }
}

private struct MixerChannelStripView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let dockHeight: CGFloat

    private var accent: Color { StudioTheme.trackColor(track.colorIndex) }
    private var isSelected: Bool { store.selectedTrackId == track.id }

    var body: some View {
        VStack(spacing: 6) {
            // Top Role Strip + Track Name
            VStack(spacing: 0) {
                Rectangle()
                    .fill(accent)
                    .frame(height: 2.5)
                Text(track.name)
                    .font(StudioTheme.titleFont)
                    .foregroundStyle(isSelected ? .white : StudioTheme.textPrimary)
                    .lineLimit(1)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .draggable(store.trackDragPrefix + String(track.id)) { Text(track.name).padding(8) }
                    .help("Drag the name to reorder tracks")
            }
            .frame(maxWidth: .infinity)
            .background(StudioTheme.bgHeader)

            // Scrollable Insert Slots (all 16 inserts accessible!)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2.5) {
                    let slots = track.rack?.slots ?? []
                    ForEach(slots) { slot in
                        Button {
                            store.selectOnlyWaveTrack(track.id)
                            store.openEffectEditor(slot.pluginId, trackId: track.id, slotIndex: slot.index)
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(slot.active ? StudioTheme.auditionBlue : StudioTheme.textMuted).frame(width: 5, height: 5)
                                Text(slot.name)
                                    .font(StudioTheme.detailFont)
                                    .foregroundStyle(.white.opacity(slot.active ? 0.92 : 0.45))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 5)
                            .frame(height: 17)
                            .background(StudioTheme.auditionBlue.opacity(slot.active ? 0.25 : 0.08), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    if slots.count < 16 {
                        Button {
                            store.selectOnlyWaveTrack(track.id)
                            store.rackTargetMaster = false
                            store.revealSidebar(.effects)
                        } label: {
                            Text(slots.isEmpty ? "Audio FX" : "+ FX")
                                .font(StudioTheme.captionFont)
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16)
                                .background(StudioTheme.bgVoid.opacity(0.6), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 37)
            .padding(.horizontal, 7)

            // Pan Knob + M / S / R
            HStack(spacing: 5) {
                StudioRotaryKnob(
                    value: Binding(
                        get: { Double(track.pan ?? 0) },
                        set: { store.setTrackPan(track.id, pan: Float($0)) }
                    ),
                    range: -1...1,
                    defaultValue: 0,
                    accent: accent,
                    size: 22,
                    adjustmentName: "\(track.name) pan"
                )
                HStack(spacing: 2.5) {
                    miniBtn("M", active: track.mute ?? false, color: StudioTheme.muteOrange) { store.toggleMute(track.id) }
                    SoloControl(store: store, track: track)
                    miniBtn("R", active: store.armedTrackIds.contains(track.id), color: StudioTheme.recordRed) {
                        store.toggleArm(track)
                    }
                }
            }
            .padding(.horizontal, 6)

            // Tall Calibrated Fader + Isolated 60Hz Calibrated Stereo Peak/RMS Meter (flexible height — zero clip!)
            HStack(spacing: 8) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(track.gainDb ?? 0) },
                        set: { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                    ),
                    accent: accent,
                    name: "\(track.name) gain"
                )
                .frame(width: 34)
                .frame(maxHeight: .infinity)

                TrackLiveConsoleMeter(telemetry: store.telemetry, trackId: track.id)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 8)
            .frame(maxHeight: .infinity)

            Text(String(format: "%+.1f dB", track.gainDb ?? 0))
                .font(StudioTheme.valueFont)
                .monospacedDigit()
                .foregroundStyle(StudioTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .background(StudioTheme.bgVoid.opacity(0.7))
        }
        .frame(width: 124, height: dockHeight)
        .modifier(TrackDropTarget(store: store, track: track))
        .contextMenu { TrackOrderControls(store: store, track: track) }
        .background(isSelected ? StudioTheme.bgElevated.opacity(0.65) : StudioTheme.bgPanel)
        .contentShape(Rectangle())
        .onTapGesture { store.selectOnlyWaveTrack(track.id) }
    }

    private func miniBtn(_ title: String, active: Bool, color: Color, darkText: Bool = false, action: @escaping () -> Void) -> some View {
        let name = title == "M" ? "Mute" : (title == "S" ? "Solo" : "Arm for recording")
        return Button(action: action) {
            Text(title)
                .font(StudioTheme.badgeFont.weight(.bold))
                .frame(width: 22, height: 20)
                .foregroundStyle(active ? (darkText ? Color.black.opacity(0.85) : .white) : StudioTheme.textSecondary)
                .background(active ? color : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name) · \(track.name)")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help("\(name) · \(track.name)")
    }
}

/// Isolated 60Hz leaf meter + clip indicator for a single mixer channel strip
private struct TrackLiveConsoleMeter: View {
    let telemetry: PlaybackTelemetryStore
    let trackId: Int64

    var body: some View {
        let m = telemetry.trackMeter(for: trackId)
        VStack(spacing: 2) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(m.clipped ? StudioTheme.recordRed : Color.white.opacity(0.1))
                .frame(width: 14, height: 3.5)
            StudioLevelMeter(
                peakL: m.peakL,
                peakR: m.peakR,
                rmsL: m.rmsL,
                rmsR: m.rmsR,
                vertical: true
            )
            .frame(width: 14)
            .frame(maxHeight: .infinity)
        }
    }
}

private struct MasterChannelStripView: View {
    @Bindable var store: StudioStore
    let dockHeight: CGFloat

    var body: some View {
        VStack(spacing: 5) {
            VStack(spacing: 0) {
                Rectangle().fill(StudioTheme.auditionBlue).frame(height: 2.5)
                HStack(spacing: 5) {
                    Text("MASTER")
                        .font(StudioTheme.badgeFont.weight(.bold))
                        .tracking(0.5)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer(minLength: 4)
                    MasterClipIndicatorButton(telemetry: store.telemetry)
                    Button {
                        store.rackTargetMaster = true
                        store.revealSidebar(.effects)
                    } label: {
                        Text("FX \(store.snapshot.masterRack.slots.count)")
                            .font(StudioTheme.scaleFont.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 3.5))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .background(StudioTheme.bgHeader)

            // Master FX Quick Slots Strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(store.snapshot.masterRack.slots) { slot in
                        Button {
                            store.rackTargetMaster = true
                            store.openEffectEditor(slot.pluginId, trackId: -1, slotIndex: slot.index)
                        } label: {
                            Text(slot.name)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.white.opacity(slot.active ? 0.9 : 0.45))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(StudioTheme.auditionBlue.opacity(slot.active ? 0.25 : 0.08), in: RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)
                    }
                    if store.snapshot.masterRack.slots.isEmpty {
                        Button {
                            store.rackTargetMaster = true
                            store.revealSidebar(.effects)
                        } label: {
                            Text("+ Master FX")
                                .font(.system(size: 9))
                                .foregroundStyle(StudioTheme.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(StudioTheme.bgVoid.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 20)

            HStack(spacing: 10) {
                VerticalStudioFader(
                    valueDb: Binding(
                        get: { Double(store.snapshot.masterGainDb) },
                        set: { store.setMasterGainDb(Float($0)) }
                    ),
                    accent: StudioTheme.auditionBlue,
                    name: "Master gain"
                )
                .frame(width: 36)
                .frame(maxHeight: .infinity)

                MasterLiveConsoleMeter(telemetry: store.telemetry)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)

            MonitorSwitches(store: store)
            Text(String(format: "%+.1f dB", store.snapshot.masterGainDb))
                .font(StudioTheme.valueFont.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(StudioTheme.timecodeGreen)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(StudioTheme.bgVoid)
        }
        .frame(width: 162, height: dockHeight)
        .background(StudioTheme.bgHeader.opacity(0.55))
    }
}

private struct MasterClipIndicatorButton: View {
    let telemetry: PlaybackTelemetryStore

    var body: some View {
        Button { telemetry.masterClipped = false } label: {
            Text("CLIP")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(telemetry.masterClipped ? .white : StudioTheme.textMuted)
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(telemetry.masterClipped ? StudioTheme.recordRed : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
        .help("Click to reset Master Clip LED")
    }
}

private struct MasterLiveConsoleMeter: View {
    let telemetry: PlaybackTelemetryStore

    var body: some View {
        StudioLevelMeter(
            peakL: telemetry.masterMeter.peakL,
            peakR: telemetry.masterMeter.peakR,
            rmsL: telemetry.masterMeter.rmsL,
            rmsR: telemetry.masterMeter.rmsR,
            holdL: telemetry.masterPeakHoldL,
            holdR: telemetry.masterPeakHoldR,
            vertical: true,
            showScale: true
        )
        .frame(width: 48)
        .frame(maxHeight: .infinity)
    }
}

private struct VerticalStudioFader: View {
    @Binding var valueDb: Double
    let accent: Color
    let name: String

    private let minDb: Double = -48.0
    private let maxDb: Double = 12.0

    private var norm: CGFloat {
        CGFloat(max(0, min(1, (valueDb - minDb) / (maxDb - minDb))))
    }

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let capH: CGFloat = 20
            let travel = max(1, h - capH)
            let yPos = travel * (1.0 - norm)

            ZStack(alignment: .top) {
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
                        ctx.stroke(p, with: .color(Color.white.opacity(isZero ? 0.52 : 0.16)), lineWidth: isZero ? 1 : 0.65)
                    }
                }
                .allowsHitTesting(false)

                Capsule()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: 4, height: h)
                    .overlay(alignment: .bottom) {
                        Capsule()
                            .fill(accent.opacity(0.75))
                            .frame(width: 2.5, height: max(0, h - (yPos + capH * 0.5)))
                    }

                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(white: 0.44), location: 0.0),
                                .init(color: Color(white: 0.26), location: 0.45),
                                .init(color: Color(white: 0.18), location: 0.50),
                                .init(color: Color(white: 0.28), location: 0.55),
                                .init(color: Color(white: 0.39), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 26, height: capH)
                    .overlay {
                        Rectangle().fill(Color.white.opacity(0.92)).frame(width: 18, height: 1.25)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.75), lineWidth: 0.75)
                    )
                    .offset(y: yPos)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                valueDb = 0.0
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { val in
                        let frac = 1.0 - max(0, min(1, Double((val.location.y - capH * 0.5) / travel)))
                        valueDb = minDb + frac * (maxDb - minDb)
                    }
            )
        }
        .modifier(StudioAdjustment(
            name: name, display: String(format: "%+.1f dB", valueDb), value: valueDb,
            range: minDb...maxDb, step: 0.5, reset: 0, set: { valueDb = $0 }
        ))
    }
}

// ============================================================================
// Calibrated Mastering Analysis Dock (2048-pt Stereo-Power RTA + Goniometer + Output dBFS)
// ============================================================================

private struct PrecisionAnalysisDockView: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore

    var body: some View {
        HStack(spacing: 12) {
            // 1. Live 2048-pt Calibrated Real-Time Spectrum Analyzer (RTA)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("SPECTRUM · 2048-POINT FFT")
                        .font(StudioTheme.badgeFont)
                        .tracking(0.5)
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Button("Plot Spectrum…") { store.showPlotSpectrumSheet = true }
                        .buttonStyle(.plain)
                        .font(StudioTheme.captionFont)
                        .foregroundStyle(StudioTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                Canvas { ctx, size in
                    let bars = telemetry.liveSpectrumDb
                    guard bars.count > 2 else { return }

                    // Horizontal calibrated dB gridlines (-12, -24, -48, -72 dB)
                    for db in [-12.0, -24.0, -48.0, -72.0] {
                        let y = size.height * CGFloat(1.0 - (db + 96.0) / 96.0)
                        var g = Path()
                        g.move(to: CGPoint(x: 0, y: y))
                        g.addLine(to: CGPoint(x: size.width, y: y))
                        ctx.stroke(g, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)
                        ctx.draw(
                            Text("\(Int(db))").font(.system(size: 10, design: .monospaced)).foregroundStyle(StudioTheme.textMuted),
                            at: CGPoint(x: 4, y: y - 1),
                            anchor: .bottomLeading
                        )
                    }

                    // Vertical log frequency markers (50Hz, 200Hz, 1kHz, 5kHz, 16kHz)
                    let fMin = 20.0
                    let fMax = min(20000.0, max(8000.0, telemetry.sampleRate) * 0.5)
                    for (hz, lbl) in [(50.0, "50"), (200.0, "200"), (1000.0, "1k"), (5000.0, "5k"), (16000.0, "16k")] {
                        guard hz < fMax else { continue }
                        let u = log(hz / fMin) / log(fMax / fMin)
                        let x = size.width * CGFloat(u)
                        var v = Path()
                        v.move(to: CGPoint(x: x, y: 0))
                        v.addLine(to: CGPoint(x: x, y: size.height))
                        ctx.stroke(v, with: .color(Color.white.opacity(0.05)), lineWidth: 0.75)
                        let isRightEdge = x > size.width - 24
                        ctx.draw(
                            Text(lbl).font(.system(size: 10, design: .monospaced)).foregroundStyle(StudioTheme.textMuted),
                            at: CGPoint(x: isRightEdge ? size.width - 3 : x + 2, y: size.height - 2),
                            anchor: isRightEdge ? .bottomTrailing : .bottomLeading
                        )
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
                        Gradient(colors: [StudioTheme.auditionCyan.opacity(0.32), StudioTheme.auditionCyan.opacity(0.03)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    ))
                    ctx.stroke(linePath, with: .color(StudioTheme.auditionCyan), lineWidth: 1.4)
                }
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
            }
            .frame(maxWidth: .infinity)

            // 2. Aligned Stereo Phase Scope / Goniometer
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("STEREO SCOPE")
                        .font(StudioTheme.badgeFont)
                        .tracking(0.5)
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Text(String(format: "φ %+.2f", telemetry.stereoCorrelation))
                        .font(StudioTheme.scaleFont.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(telemetry.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed)
                }

                Canvas { ctx, size in
                    let cx = size.width * 0.5
                    let cy = size.height * 0.5
                    let r = min(cx, cy) - 8

                    ctx.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                               with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)
                    var axes = Path()
                    axes.move(to: CGPoint(x: cx - r, y: cy))
                    axes.addLine(to: CGPoint(x: cx + r, y: cy))
                    axes.move(to: CGPoint(x: cx, y: cy - r))
                    axes.addLine(to: CGPoint(x: cx, y: cy + r))
                    ctx.stroke(axes, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)

                    let count = min(384, min(telemetry.scopeLeft.count, telemetry.scopeRight.count))
                    var p = Path()
                    for i in 0..<count {
                        let l = CGFloat(telemetry.scopeLeft[i])
                        let ri = CGFloat(telemetry.scopeRight[i])
                        // Standard audio Goniometer: Left = 45° Top-Left (x < cx), Right = 45° Top-Right (x > cx)!
                        let x = cx + (ri - l) * 0.65 * r
                        let y = cy - (l + ri) * 0.65 * r
                        if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                        else { p.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    ctx.stroke(p, with: .color(StudioTheme.timecodeGreen.opacity(0.85)), lineWidth: 1.2)
                }
                .clipped()
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))

                let isSignalLive = (telemetry.playing && !telemetry.paused) || telemetry.recording || telemetry.monitoring
                GeometryReader { geo in
                    let norm = CGFloat((telemetry.stereoCorrelation + 1.0) * 0.5)
                    ZStack(alignment: .leading) {
                        Capsule().fill(StudioTheme.bgVoid)
                        Capsule()
                            .fill(!isSignalLive ? StudioTheme.textMuted.opacity(0.45) : (telemetry.stereoCorrelation >= 0 ? StudioTheme.meterGreen : StudioTheme.recordRed))
                            .frame(width: 10)
                            .offset(x: max(0, min(geo.size.width - 10, geo.size.width * norm - 5)))
                    }
                }
                .frame(height: 6)
            }
            .frame(width: 225)

            // 3. Broadcast ITU-R BS.1770-4 Loudness (M / S / I / LRA) & 4x True Peak (dBTP)
            LiveLoudnessMeterCard(store: store, telemetry: telemetry)

            // 4. Large Precision Output dBFS Meter (Peak + RMS + Peak Hold)
            VStack(alignment: .leading, spacing: 5) {
                Text("OUTPUT")
                    .font(StudioTheme.badgeFont)
                    .tracking(0.5)
                    .foregroundStyle(StudioTheme.textMuted)
                StudioLevelMeter(
                    peakL: telemetry.masterMeter.peakL,
                    peakR: telemetry.masterMeter.peakR,
                    rmsL: telemetry.masterMeter.rmsL,
                    rmsR: telemetry.masterMeter.rmsR,
                    holdL: telemetry.masterPeakHoldL,
                    holdR: telemetry.masterPeakHoldR,
                    vertical: true,
                    showScale: true
                )
                .frame(width: 62)
                .padding(7)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
            }
        }
        .padding(12)
    }
}

private struct LiveLoudnessMeterCard: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore

    private var preset: LoudnessTargetPreset { store.loudnessTargetPreset }

    private func fmtLufs(_ val: Float) -> String {
        val <= -69.5 ? "-∞" : String(format: "%+.1f", val)
    }

    private func fmtTp(_ val: Float) -> String {
        val <= -119.0 ? "-∞" : String(format: "%+.1f", val)
    }

    var body: some View {
        let tpOver = Double(telemetry.truePeakMax) > preset.maxTruePeakDbtp
        let delta = Double(telemetry.lufsIntegrated) - preset.targetLufs

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text("LOUDNESS")
                    .font(StudioTheme.badgeFont)
                    .tracking(0.5)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(StudioTheme.textMuted)
                    .help("ITU-R BS.1770-4 / EBU R128 Broadcast Loudness & 4x True Peak")
                Spacer(minLength: 4)
                Menu {
                    ForEach(LoudnessTargetPreset.allCases) { p in
                        Button {
                            store.loudnessTargetPreset = p
                        } label: {
                            if p == preset {
                                Label(p.rawValue, systemImage: "checkmark")
                            } else {
                                Text(p.rawValue)
                            }
                        }
                    }
                } label: {
                    Text(preset.shortLabel)
                        .font(StudioTheme.scaleFont.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(StudioTheme.auditionCyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(StudioTheme.auditionCyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button {
                    store.resetLiveLoudness()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .frame(width: 22, height: 20)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Reset Live Integrated LUFS & True Peak Hold")

                Button("Analyze…") {
                    store.showLoudnessSheet = true
                }
                .buttonStyle(.plain)
                .font(StudioTheme.detailFont)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            VStack(spacing: 7) {
                // Big Integrated LUFS + True Peak readout
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(telemetry.lufsIncomplete ? "INTEGRATED · PARTIAL" : "INTEGRATED")
                            .font(StudioTheme.badgeFont)
                            .tracking(0.4)
                            .foregroundStyle(telemetry.lufsIncomplete ? StudioTheme.meterYellow : StudioTheme.textMuted)
                            .help(telemetry.lufsIncomplete
                                ? "The live meter missed playback samples. Use Analyze for the full mix or reset the meter and replay."
                                : "Integrated loudness since the last reset")
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(fmtLufs(telemetry.lufsIntegrated))
                                .font(.system(size: 18, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(telemetry.lufsIncomplete ? StudioTheme.meterYellow :
                                    (telemetry.lufsHasSignal ? StudioTheme.timecodeGreen : StudioTheme.textMuted))
                            Text("LUFS")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider().frame(height: 28).overlay(StudioTheme.borderSubtle)

                    VStack(alignment: .trailing, spacing: 1) {
                        Text("TRUE PEAK")
                            .font(StudioTheme.badgeFont)
                            .tracking(0.4)
                            .foregroundStyle(tpOver ? StudioTheme.recordRed : StudioTheme.textMuted)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(fmtTp(telemetry.truePeakMax))
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(tpOver ? StudioTheme.recordRed : StudioTheme.textPrimary)
                            Text("dBTP")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }
                }

                // Target Loudness Delta Bar (-12 LU .. +12 LU centered on preset target)
                GeometryReader { geo in
                    let w = geo.size.width
                    let clampedDelta = max(-12.0, min(12.0, telemetry.lufsHasSignal ? delta : -12.0))
                    let norm = CGFloat((clampedDelta + 12.0) / 24.0)
                    let inSpec = telemetry.lufsHasSignal && !telemetry.lufsIncomplete && abs(delta) <= 1.0 && !tpOver
                    let pillColor: Color = tpOver ? StudioTheme.recordRed : (inSpec ? StudioTheme.meterGreen : (delta > 1.0 ? StudioTheme.meterYellow : StudioTheme.auditionCyan))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.07))
                        Rectangle()
                            .fill(Color.white.opacity(0.35))
                            .frame(width: 1.5, height: 9)
                            .offset(x: w * 0.5 - 0.75)
                        if telemetry.lufsHasSignal {
                            Capsule()
                                .fill(pillColor)
                                .frame(width: 8, height: 6)
                                .offset(x: max(0, min(w - 8, w * norm - 4)))
                        }
                    }
                }
                .frame(height: 9)

                // Momentary, Short-Term, LRA secondary strip
                HStack(spacing: 6) {
                    lufsMiniCell(label: "M (400ms)", value: fmtLufs(telemetry.lufsMomentary))
                    lufsMiniCell(label: "S (3.0s)", value: fmtLufs(telemetry.lufsShortTerm))
                    lufsMiniCell(label: "LRA", value: String(format: "%.1f LU", telemetry.lufsRange))
                }
            }
            .padding(10)
            .frame(maxHeight: .infinity)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(tpOver ? StudioTheme.recordRed.opacity(0.65) : StudioTheme.borderLight, lineWidth: tpOver ? 1.0 : 0.5))
        }
        .frame(width: 288)
    }

    private func lufsMiniCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(StudioTheme.textMuted)
            Text(value)
                .font(StudioTheme.valueFont.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(StudioTheme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
