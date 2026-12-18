import SwiftUI
import UniformTypeIdentifiers

struct MultitrackEditorView: View {
    @Bindable var store: StudioStore
    @State private var hoverTimeSec: Double? = nil
    @State private var isDropTargeted: Bool = false
    @State private var hScrollOffset: CGFloat = 0

    private let headerWidth: CGFloat = 242
    private let rulerHeight: CGFloat = 30

    private var timelineWidth: CGFloat {
        max(1150, CGFloat(store.totalTimelineDuration) * store.pixelsPerSecond)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Row: Track Header Index Corner + Pixel-Locked Time Ruler
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("TRACKS")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(StudioTheme.textMuted)
                        .tracking(1.0)
                    Spacer()

                    ProIconButton(systemName: "line.diagonal.arrow", size: 22, iconSize: 10, helpText: "Equal-Power Crossfade") {
                        store.crossfadeSelection(equalPower: true)
                    }
                    ProIconButton(systemName: "minus", size: 20, iconSize: 9.5, helpText: "Decrease Track Height") {
                        withAnimation(.spring(response: 0.2, dampingFraction: 0.85)) {
                            store.trackHeight = max(78, store.trackHeight - 16)
                        }
                    }
                    ProIconButton(systemName: "plus", size: 20, iconSize: 9.5, helpText: "Increase Track Height") {
                        withAnimation(.spring(response: 0.2, dampingFraction: 0.85)) {
                            store.trackHeight = min(200, store.trackHeight + 16)
                        }
                    }

                    Rectangle().fill(StudioTheme.borderSubtle).frame(width: 0.75, height: 14)

                    ProIconButton(systemName: "plus.circle.fill", isActive: false, size: 22, iconSize: 12, helpText: "Add Stereo Audio Track") {
                        store.addWaveTrack(channels: 2)
                    }
                    ProIconButton(systemName: "bookmark", size: 22, iconSize: 10.5, helpText: "Add Marker Track") {
                        store.addLabelTrack()
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: headerWidth, height: rulerHeight)
                .background(StudioTheme.bgPanel)
                .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.border).frame(width: 1) }

                // Pixel-locked Time Ruler synchronized with Horizontal Timeline Scroll
                GeometryReader { _ in
                    TimeRulerCanvas(store: store, width: timelineWidth, height: rulerHeight)
                        .offset(x: -hScrollOffset)
                }
                .frame(height: rulerHeight)
                .clipped()
                .background(StudioTheme.bgVoid)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(StudioTheme.border).frame(height: 1)
            }

            // Main Vertically Scrollable Multitrack Lanes (or Clean Apple Pro Empty Session Canvas)
            if store.snapshot.tracks.isEmpty {
                VStack(spacing: 18) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.035))
                            .frame(width: 68, height: 68)
                            .overlay(Circle().strokeBorder(StudioTheme.borderLight, lineWidth: 0.75))
                        Image(systemName: "waveform")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(StudioTheme.textSecondary)
                    }

                    VStack(spacing: 5) {
                        Text("New Multitrack Session")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Drop audio files anywhere here, add a track, or press Record to begin.")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.textMuted)
                    }

                    HStack(spacing: 10) {
                        Button { store.importAudioPanel() } label: {
                            Label("Import Audio…", systemImage: "square.and.arrow.down")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)

                        Button { store.addWaveTrack(channels: 2) } label: {
                            Label("New Stereo Track", systemImage: "plus")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)

                        Button { store.openProjectPanel() } label: {
                            Label("Open Project…", systemImage: "folder")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(StudioTheme.bgCanvas)
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleFileDrop(providers)
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(StudioTheme.auditionBlue, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                            .background(StudioTheme.auditionBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
            } else {
            ScrollView(.vertical, showsIndicators: true) {
                HStack(alignment: .top, spacing: 0) {
                    // Left Track Headers Column
                    VStack(spacing: 0) {
                        ForEach(store.snapshot.tracks) { track in
                            TrackHeaderView(store: store, track: track, height: laneHeight(for: track))
                            Rectangle().fill(StudioTheme.border).frame(height: 1)
                        }

                        // Subtle empty drop zone
                        Button { store.addWaveTrack(channels: 2) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 12))
                                Text("Add Audio Track")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(StudioTheme.textMuted)
                            .frame(width: headerWidth, height: 68)
                        }
                        .buttonStyle(.plain)
                        .background(StudioTheme.bgPanel.opacity(0.45))
                    }
                    .frame(width: headerWidth)
                    .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.border).frame(width: 1) }

                    // Right Multitrack Timeline Lanes (Horizontal Scroll, synced to Time Ruler)
                    ScrollView(.horizontal, showsIndicators: true) {
                        ZStack(alignment: .topLeading) {
                            GeometryReader { g in
                                let offset = max(0, -g.frame(in: .named("mtHScroll")).minX)
                                Color.clear
                                    .onChange(of: offset, initial: true) { _, next in
                                        if abs(next - hScrollOffset) > 0.25 {
                                            hScrollOffset = next
                                        }
                                    }
                            }
                            .frame(width: 1, height: 1)

                            // Subtle Studio Vertical Gridlines
                            TimelineGridBackground(
                                duration: store.totalTimelineDuration,
                                pps: store.pixelsPerSecond,
                                tempo: store.snapshot.tempo,
                                totalHeight: totalLanesHeight
                            )
                            .frame(width: timelineWidth, height: totalLanesHeight)

                            // Track Lanes Stack
                            VStack(spacing: 0) {
                                ForEach(Array(store.snapshot.tracks.enumerated()), id: \.element.id) { idx, track in
                                    if track.isWave {
                                        WaveTrackLaneView(
                                            store: store,
                                            track: track,
                                            isAlternate: idx % 2 == 1,
                                            timelineWidth: timelineWidth,
                                            height: laneHeight(for: track),
                                            hoverTimeSec: $hoverTimeSec
                                        )
                                    } else if track.isLabel {
                                        LabelTrackLaneView(
                                            store: store,
                                            track: track,
                                            timelineWidth: timelineWidth,
                                            height: laneHeight(for: track)
                                        )
                                    }
                                    Rectangle().fill(StudioTheme.border).frame(height: 1)
                                }
                                Color.clear.frame(width: timelineWidth, height: 68)
                            }

                            // Translucent Time Selection Range Overlay
                            if store.snapshot.selection.hasTimeRange {
                                let x0 = CGFloat(store.snapshot.selection.t0) * store.pixelsPerSecond
                                let w = max(2, CGFloat(store.snapshot.selection.duration) * store.pixelsPerSecond)
                                Rectangle()
                                    .fill(StudioTheme.auditionBlue.opacity(0.14))
                                    .overlay(alignment: .leading) {
                                        Rectangle().fill(StudioTheme.auditionBlue.opacity(0.8)).frame(width: 1)
                                    }
                                    .overlay(alignment: .trailing) {
                                        Rectangle().fill(StudioTheme.auditionBlue.opacity(0.8)).frame(width: 1)
                                    }
                                    .frame(width: w, height: totalLanesHeight)
                                    .offset(x: x0)
                                    .allowsHitTesting(false)
                            }

                            // Razor Precision Skimmer Guide
                            if (store.activeTool == .razor || store.activeTool == .razorAll),
                               let ht = hoverTimeSec {
                                let rx = CGFloat(ht) * store.pixelsPerSecond
                                Rectangle()
                                    .fill(StudioTheme.recordRed.opacity(0.88))
                                    .frame(width: 1, height: totalLanesHeight)
                                    .offset(x: rx)
                                    .allowsHitTesting(false)
                            }

                            // Final Cut Pro–Style Crisp White/Red Playhead Line
                            let px = CGFloat(store.transport.playhead) * store.pixelsPerSecond
                            Rectangle()
                                .fill(StudioTheme.recordRed)
                                .frame(width: 1.25, height: totalLanesHeight)
                                .shadow(color: StudioTheme.recordRed.opacity(0.5), radius: 2)
                                .offset(x: px)
                                .allowsHitTesting(false)
                        }
                        .frame(width: timelineWidth, height: totalLanesHeight, alignment: .topLeading)
                    }
                    .coordinateSpace(name: "mtHScroll")
                    .background(StudioTheme.bgCanvas)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleFileDrop(providers)
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(StudioTheme.auditionBlue, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                        .background(StudioTheme.auditionBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            }
        }
        .background(StudioTheme.bgCanvas)
    }

    private func laneHeight(for track: TrackModel) -> CGFloat {
        if track.isLabel { return 34 }
        var h = store.trackHeight
        if store.showSpectralDisplay || store.expandedSpectralTracks.contains(track.id) {
            h += 76
        }
        if store.expandedAutomationTracks.contains(track.id) {
            h += 24
        }
        return h
    }

    private var totalLanesHeight: CGFloat {
        let sum = store.snapshot.tracks.reduce(CGFloat(0)) { $0 + laneHeight(for: $1) + 1 }
        return max(340, sum + 68)
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        for p in providers {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    Task { @MainActor in
                        store.importAudioURL(url, targetTrackId: -1, insertTime: store.transport.playhead)
                    }
                }
            }
        }
        return true
    }
}

// ============================================================================
// Final Cut Pro / Logic Pro Time Ruler
// ============================================================================

private struct TimeRulerCanvas: View {
    @Bindable var store: StudioStore
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                let pps = store.pixelsPerSecond
                let majorSec: Double = pps > 160 ? 0.5 : (pps > 70 ? 1.0 : (pps > 30 ? 2.0 : 5.0))
                let minorDivs = 4
                let totalSec = Double(size.width / pps)

                // Loop cycle strip (Logic Pro gold/blue cycle bar)
                if store.loopEnabled && store.snapshot.selection.hasTimeRange {
                    let lx0 = CGFloat(store.snapshot.selection.t0) * pps
                    let lw = CGFloat(store.snapshot.selection.duration) * pps
                    let rect = CGRect(x: lx0, y: 0, width: lw, height: 6)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(StudioTheme.soloYellow.opacity(0.9)))
                }

                var t = 0.0
                while t <= totalSec {
                    let x = CGFloat(t) * pps
                    var majorPath = Path()
                    majorPath.move(to: CGPoint(x: x, y: size.height - 10))
                    majorPath.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(majorPath, with: .color(Color.white.opacity(0.24)), lineWidth: 0.75)

                    let label = formatTimecode(t, format: store.timeFormat, tempo: store.snapshot.tempo, sampleRate: store.snapshot.sampleRate)
                    ctx.draw(
                        Text(label)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(StudioTheme.textSecondary),
                        at: CGPoint(x: x + 4, y: 7),
                        anchor: .topLeading
                    )

                    for m in 1..<minorDivs {
                        let mx = CGFloat(t + majorSec * Double(m) / Double(minorDivs)) * pps
                        var mp = Path()
                        mp.move(to: CGPoint(x: mx, y: size.height - 4.5))
                        mp.addLine(to: CGPoint(x: mx, y: size.height))
                        ctx.stroke(mp, with: .color(Color.white.opacity(0.11)), lineWidth: 0.6)
                    }
                    t += majorSec
                }
            }

            // Sleek Final Cut Pro Playhead Scrub Cap
            let px = CGFloat(store.transport.playhead) * store.pixelsPerSecond
            Path { p in
                p.move(to: CGPoint(x: px - 5.5, y: 1))
                p.addLine(to: CGPoint(x: px + 5.5, y: 1))
                p.addLine(to: CGPoint(x: px + 5.5, y: 9))
                p.addLine(to: CGPoint(x: px, y: 15))
                p.addLine(to: CGPoint(x: px - 5.5, y: 9))
                p.closeSubpath()
            }
            .fill(StudioTheme.recordRed)
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let sec = max(0, Double(val.location.x / store.pixelsPerSecond))
                    store.seek(to: store.snapEnabled ? store.snappedTime(sec) : sec)
                }
        )
    }
}

private struct TimelineGridBackground: View {
    let duration: Double
    let pps: CGFloat
    let tempo: Double
    let totalHeight: CGFloat

    var body: some View {
        Canvas { ctx, size in
            let majorSec: Double = pps > 160 ? 0.5 : (pps > 70 ? 1.0 : (pps > 30 ? 2.0 : 5.0))
            var t = 0.0
            while t <= duration {
                let x = CGFloat(t) * pps
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(path, with: .color(Color.white.opacity(0.038)), lineWidth: 0.75)
                t += majorSec
            }
        }
        .allowsHitTesting(false)
    }
}

// ============================================================================
// Logic Pro / Final Cut Pro Track Header (Role Pill, M/S/R/I, Lightroom Gain, Pan, Meter)
// ============================================================================

private struct TrackHeaderView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let height: CGFloat

    @State private var isEditingName = false
    @State private var draftName = ""

    private var accent: Color { StudioTheme.trackColor(track.colorIndex) }
    private var isSelected: Bool { store.selectedTrackId == track.id }
    private var trackMeter: ChannelMeterReading {
        store.meters.tracks[String(track.id)] ?? ChannelMeterReading()
    }

    var body: some View {
        HStack(spacing: 0) {
            // Inset jewel color role bar (Logic Pro signature)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(accent)
                .frame(width: 3.5)
                .padding(.vertical, 6)
                .padding(.leading, 5)

            if track.isWave {
                VStack(alignment: .leading, spacing: 6) {
                    // Row 1: Track Name + Channel + FX Pill
                    HStack(spacing: 5) {
                        if isEditingName {
                            TextField("Track Name", text: $draftName, onCommit: {
                                store.renameTrack(track.id, name: draftName)
                                isEditingName = false
                            })
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
                        } else {
                            Text(track.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isSelected ? .white : StudioTheme.textPrimary)
                                .lineLimit(1)
                                .onTapGesture(count: 2) {
                                    draftName = track.name
                                    isEditingName = true
                                }
                        }

                        Spacer(minLength: 2)

                        Text((track.channels ?? 2) == 1 ? "M" : "ST")
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 3))

                        let fxCount = track.rack?.slots.count ?? 0
                        Button {
                            store.selectedTrackId = track.id
                            store.rackTargetMaster = false
                            store.activeSidebarTab = .effects
                            store.showSidebar = true
                        } label: {
                            Text(fxCount > 0 ? "FX \(fxCount)" : "FX")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(fxCount > 0 ? .white : StudioTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    fxCount > 0 ? StudioTheme.auditionBlue.opacity(0.85) : Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(Color.white.opacity(fxCount > 0 ? 0.2 : 0.08), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Open Track Effects Rack")
                    }

                    // Row 2: Machined M / S / R / I Micro-Buttons + Automation & Spectral toggles
                    HStack(spacing: 4) {
                        studioToggleBtn("M", active: track.mute ?? false, activeColor: StudioTheme.muteOrange) {
                            store.toggleMute(track.id)
                        }
                        studioToggleBtn("S", active: track.solo ?? false, activeColor: StudioTheme.soloYellow, darkTextOnActive: true) {
                            store.toggleSolo(track.id)
                        }
                        studioToggleBtn("R", active: store.armedTrackIds.contains(track.id), activeColor: StudioTheme.recordRed) {
                            if store.armedTrackIds.contains(track.id) { store.armedTrackIds.remove(track.id) }
                            else { store.armedTrackIds.insert(track.id) }
                        }
                        studioToggleBtn("I", active: store.transport.monitoring && isSelected, activeColor: StudioTheme.auditionBlue) {
                            store.toggleMonitoring()
                        }

                        Spacer(minLength: 2)

                        let autoOpen = store.expandedAutomationTracks.contains(track.id)
                        ProIconButton(
                            systemName: "point.topleft.down.to.point.bottomright.curvepath",
                            isActive: autoOpen,
                            activeColor: StudioTheme.soloYellow.opacity(0.85),
                            size: 20,
                            iconSize: 9.5,
                            helpText: "Volume Automation"
                        ) {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                                if autoOpen { store.expandedAutomationTracks.remove(track.id) }
                                else { store.expandedAutomationTracks.insert(track.id) }
                            }
                        }

                        let specOpen = store.expandedSpectralTracks.contains(track.id)
                        ProIconButton(
                            systemName: "waveform.path.ecg",
                            isActive: specOpen,
                            activeColor: StudioTheme.muteOrange,
                            size: 20,
                            iconSize: 9.5,
                            helpText: "Track Spectral Display"
                        ) {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                                if specOpen { store.expandedSpectralTracks.remove(track.id) }
                                else { store.expandedSpectralTracks.insert(track.id) }
                            }
                        }
                    }

                    // Row 3: Lightroom-Style Precision Volume Slider + Machined Pan Knob + Stereo Mini Meter
                    HStack(spacing: 8) {
                        LightroomSlider(
                            title: "VOL",
                            value: Binding(
                                get: { Double(track.gainDb ?? 0) },
                                set: { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                            ),
                            range: -48...12,
                            defaultValue: 0,
                            accent: accent,
                            valueFormatter: { String(format: "%+.1f dB", $0) },
                            compact: true
                        )

                        StudioRotaryKnob(
                            value: Binding(
                                get: { Double(track.pan ?? 0) },
                                set: { store.setTrackPan(track.id, pan: Float($0)) }
                            ),
                            range: -1.0...1.0,
                            defaultValue: 0.0,
                            accent: accent,
                            size: 25,
                            label: panLabel(track.pan ?? 0)
                        )

                        StudioLevelMeter(
                            peakL: trackMeter.peakL,
                            peakR: trackMeter.peakR,
                            vertical: true
                        )
                        .frame(width: 9, height: 32)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
            } else {
                // Marker Track Header
                HStack(spacing: 6) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(track.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer()
                    ProIconButton(systemName: "plus", size: 20, iconSize: 10, helpText: "Add Marker at Playhead (M)") {
                        store.addMarker(title: "Marker \((track.labels?.count ?? 0) + 1)")
                    }
                }
                .padding(.horizontal, 9)
            }
        }
        .frame(height: height)
        .background {
            if isSelected {
                LinearGradient(
                    colors: [Color(white: 0.165), Color(white: 0.145)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                StudioTheme.bgPanel
            }
        }
        .overlay(alignment: .top) {
            if isSelected {
                Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectOnlyWaveTrack(track.id)
        }
        .contextMenu {
            Button("Open in Waveform & Spectral Editor") {
                store.selectOnlyWaveTrack(track.id)
                store.editorMode = .waveform
                store.showSpectralDisplay = true
            }
            Divider()
            Button("Duplicate Track") { store.duplicateTrack(track.id) }
            if (track.channels ?? 2) == 2 {
                Button("Mix Stereo Down to Mono") { store.mixToMono(track.id) }
                Button("Split Stereo Track to 2 Mono Tracks") { store.splitStereo(track.id) }
                Button("Swap Stereo Channels") { store.swapChannels(track.id) }
            }
            Button("Join All Clips on Track") { store.joinClips(trackId: track.id) }
            Menu("Track Color") {
                ForEach(0..<StudioTheme.trackColors.count, id: \.self) { ci in
                    Button("Color \(ci + 1)") { store.setTrackColor(track.id, colorIndex: ci) }
                }
            }
            Divider()
            Button("Delete Track", role: .destructive) { store.deleteTrack(track.id) }
        }
    }

    private func studioToggleBtn(_ title: String, active: Bool, activeColor: Color, darkTextOnActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .frame(width: 20, height: 18)
                .foregroundStyle(active ? (darkTextOnActive ? Color.black.opacity(0.88) : .white) : StudioTheme.textSecondary)
                .background(
                    active ? activeColor : Color.black.opacity(0.38),
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(active ? Color.white.opacity(0.25) : Color.white.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: active ? activeColor.opacity(0.35) : .clear, radius: 3)
        }
        .buttonStyle(.plain)
    }

    private func panLabel(_ p: Float) -> String {
        if abs(p) < 0.03 { return "C" }
        let pct = Int((abs(p) * 100).rounded())
        return p < 0 ? "L\(pct)" : "R\(pct)"
    }
}

// ============================================================================
// Wave Track Timeline Lane
// ============================================================================

private struct WaveTrackLaneView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let isAlternate: Bool
    let timelineWidth: CGFloat
    let height: CGFloat
    @Binding var hoverTimeSec: Double?

    @State private var selectionDragOrigin: Double? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(
                    store.selectedTrackId == track.id
                        ? Color.white.opacity(0.025)
                        : (isAlternate ? Color.white.opacity(0.01) : Color.clear)
                )
                .frame(width: timelineWidth, height: height)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        hoverTimeSec = max(0, Double(loc.x / store.pixelsPerSecond))
                    case .ended:
                        hoverTimeSec = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let t = max(0, Double(val.location.x / store.pixelsPerSecond))
                            store.selectOnlyWaveTrack(track.id)
                            if store.activeTool == .timeSelect || store.activeTool == .move {
                                if selectionDragOrigin == nil {
                                    selectionDragOrigin = t
                                    store.seek(to: store.snapEnabled ? store.snappedTime(t) : t)
                                } else if let origin = selectionDragOrigin, abs(t - origin) > 0.02 {
                                    store.setSelection(t0: origin, t1: t)
                                }
                            }
                        }
                        .onEnded { val in
                            let t = max(0, Double(val.location.x / store.pixelsPerSecond))
                            if store.activeTool == .razor {
                                store.razorSplit(trackId: track.id, at: store.snappedTime(t))
                            } else if store.activeTool == .razorAll {
                                store.razorSplitAll(at: store.snappedTime(t))
                            } else if let origin = selectionDragOrigin, abs(t - origin) <= 0.02 {
                                store.setSelection(t0: 0, t1: 0)
                                store.seek(to: store.snappedTime(t))
                            }
                            selectionDragOrigin = nil
                        }
                )

            ForEach(track.clips ?? []) { clip in
                MultitrackClipView(
                    store: store,
                    track: track,
                    clip: clip,
                    laneHeight: height
                )
            }
        }
        .frame(width: timelineWidth, height: height, alignment: .topLeading)
    }
}

// ============================================================================
// Final Cut Pro / Logic Pro Jewel-Glass Audio Clip Block
// ============================================================================

private struct MultitrackClipView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let clip: ClipModel
    let laneHeight: CGFloat

    @State private var dragOffsetPx: CGFloat = 0
    @State private var trimLeftDeltaPx: CGFloat = 0
    @State private var trimRightDeltaPx: CGFloat = 0
    @State private var fadeInPreviewSec: Double = 0
    @State private var fadeOutPreviewSec: Double = 0

    private var accent: Color { StudioTheme.trackColor(clip.colorIndex) }
    private var isSelected: Bool { store.selectedClipId == clip.id && store.selectedTrackId == track.id }
    private var showSpectral: Bool { store.showSpectralDisplay || store.expandedSpectralTracks.contains(track.id) }
    private var showAutomation: Bool { store.activeTool == .envelope || store.expandedAutomationTracks.contains(track.id) }

    private var clipWidth: CGFloat {
        max(18, CGFloat(clip.duration) * store.pixelsPerSecond - trimLeftDeltaPx + trimRightDeltaPx)
    }

    private var clipX: CGFloat {
        max(0, CGFloat(clip.start) * store.pixelsPerSecond + dragOffsetPx + trimLeftDeltaPx)
    }

    var body: some View {
        let headerH: CGFloat = 20
        let bodyH = max(24, laneHeight - headerH - 6)
        let cols = max(32, min(1024, Int(clipWidth * 1.25)))
        let peaks = store.fetchWaveformPeaks(trackId: track.id, clip: clip, channel: 0, columns: cols)

        VStack(spacing: 0) {
            // Logic Pro / FCP Tinted-Glass Clip Header Strip (refined, never harsh neon)
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 5.5, height: 5.5)

                Text(clip.name.isEmpty ? track.name : clip.name)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)

                Spacer(minLength: 2)

                if abs(clip.stretchRatio - 1.0) > 0.01 {
                    Text(String(format: "%.0f%%", clip.stretchRatio * 100))
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 3))
                }
                if clip.centShift != 0 {
                    Text(String(format: "%+.1fst", Double(clip.centShift) / 100.0))
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 7)
            .frame(height: headerH)
            .background {
                ZStack {
                    Color(white: 0.11)
                    LinearGradient(
                        colors: [accent.opacity(isSelected ? 0.52 : 0.34), accent.opacity(isSelected ? 0.32 : 0.18)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.black.opacity(0.35)).frame(height: 0.75)
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { val in
                        store.selectedTrackId = track.id
                        store.selectedClipId = clip.id
                        if store.activeTool == .slip {
                            dragOffsetPx = 0
                        } else {
                            dragOffsetPx = val.translation.width
                        }
                    }
                    .onEnded { val in
                        let dt = Double(val.translation.width / store.pixelsPerSecond)
                        dragOffsetPx = 0
                        if store.activeTool == .slip {
                            store.slipClip(trackId: track.id, clipId: clip.id, deltaSeconds: dt)
                        } else {
                            let nextStart = store.snappedTime(clip.start + dt)
                            store.moveClip(trackId: track.id, clipId: clip.id, newStart: nextStart)
                        }
                    }
            )

            // Clip Audio Body: Metal GPU Jewel-Glass Waveform (+ Optional Spectrogram) + Envelope + Handles
            ZStack(alignment: .topLeading) {
                VStack(spacing: 1) {
                    MetalWaveformView(
                        peaks: peaks,
                        accentColor: accent,
                        backgroundColor: Color(white: 0.068),
                        fadeInFraction: Float(fadeInPreviewSec / max(0.01, clip.duration)),
                        fadeOutFraction: Float(fadeOutPreviewSec / max(0.01, clip.duration))
                    )
                    .frame(height: showSpectral ? bodyH * 0.52 : bodyH)

                    if showSpectral {
                        let sw = max(48, min(384, Int(clipWidth * 0.75)))
                        let sh = 64
                        let spec = store.fetchSpectrogramMatrix(
                            trackId: track.id, clip: clip, t0: clip.start, t1: clip.end, width: sw, height: sh
                        )
                        MetalSpectrogramView(
                            pixels: spec,
                            texWidth: sw,
                            texHeight: sh,
                            colormap: store.spectrogramColormap
                        )
                        .frame(height: bodyH * 0.48 - 1)
                    }
                }
                .allowsHitTesting(false)

                if showAutomation || !clip.envelope.isEmpty {
                    EnvelopeOverlayView(
                        store: store,
                        trackId: track.id,
                        clip: clip,
                        width: clipWidth,
                        height: bodyH,
                        interactive: showAutomation
                    )
                }

                // Fade-In & Fade-Out Diamonds
                HStack {
                    fadeHandle(isFadeIn: true)
                    Spacer()
                    fadeHandle(isFadeIn: false)
                }
                .padding(.top, 4)
                .padding(.horizontal, 5)

                // Left & Right Trim / Time-Stretch Edge Handles
                HStack {
                    Rectangle()
                        .fill(Color.white.opacity(0.001))
                        .frame(width: 7, height: bodyH)
                        .onHover { inside in
                            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { val in trimLeftDeltaPx = val.translation.width }
                                .onEnded { val in
                                    let dt = Double(val.translation.width / store.pixelsPerSecond)
                                    trimLeftDeltaPx = 0
                                    store.trimClipLeft(trackId: track.id, clipId: clip.id, newStart: clip.start + dt)
                                }
                        )
                    Spacer()
                    Rectangle()
                        .fill(Color.white.opacity(0.001))
                        .frame(width: 7, height: bodyH)
                        .onHover { inside in
                            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { val in trimRightDeltaPx = val.translation.width }
                                .onEnded { val in
                                    let dt = Double(val.translation.width / store.pixelsPerSecond)
                                    trimRightDeltaPx = 0
                                    if store.activeTool == .stretch {
                                        let newDur = max(0.1, clip.duration + dt)
                                        let ratio = clip.stretchRatio * (newDur / max(0.05, clip.duration))
                                        store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: ratio)
                                    } else {
                                        store.trimClipRight(trackId: track.id, clipId: clip.id, newEnd: clip.end + dt)
                                    }
                                }
                        )
                }
            }
            .frame(height: bodyH)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                store.editorMode = .waveform
                store.showSpectralDisplay = true
            }
            .onTapGesture(count: 1) { loc in
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                let clickTime = clip.start + Double(loc.x / store.pixelsPerSecond)
                if store.activeTool == .razor {
                    store.razorSplit(trackId: track.id, at: store.snappedTime(clickTime))
                } else if store.activeTool == .razorAll {
                    store.razorSplitAll(at: store.snappedTime(clickTime))
                } else if store.activeTool == .envelope {
                    let normY = 1.0 - max(0, min(1, Double(loc.y / max(1, bodyH))))
                    store.setEnvelopePoint(trackId: track.id, clipId: clip.id, time: clickTime, gain: normY * 1.5)
                }
            }
        }
        .frame(width: clipWidth, height: laneHeight - 6)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.white.opacity(0.85) : accent.opacity(0.42),
                    lineWidth: isSelected ? 1.4 : 0.75
                )
        )
        .shadow(color: isSelected ? accent.opacity(0.28) : .black.opacity(0.45), radius: isSelected ? 6 : 3, y: 1)
        .offset(x: clipX, y: 3)
        .contextMenu {
            Button("Edit in Waveform & Spectral View") {
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                store.editorMode = .waveform
                store.showSpectralDisplay = true
            }
            Divider()
            Button("Split Clip at Playhead (Razor)") { store.razorSplit(trackId: track.id, at: store.transport.playhead) }
            Button("Duplicate Clip") { store.duplicateClip(trackId: track.id, clipId: clip.id) }
            Menu("Fade In") {
                Button("0.25s Cosine S-Curve") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.25, curve: 1) }
                Button("0.50s Cosine S-Curve") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.50, curve: 1) }
                Button("1.00s Logarithmic") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 1.00, curve: 2) }
            }
            Menu("Fade Out") {
                Button("0.25s Cosine S-Curve") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.25, curve: 1) }
                Button("0.50s Cosine S-Curve") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.50, curve: 1) }
                Button("1.00s Logarithmic") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 1.00, curve: 2) }
            }
            Button("Reset Volume Envelope") { store.clearEnvelope(trackId: track.id, clipId: clip.id) }
            Divider()
            Button("Delete Clip", role: .destructive) { store.deleteClip(trackId: track.id, clipId: clip.id, ripple: false) }
            Button("Ripple Delete Clip", role: .destructive) { store.deleteClip(trackId: track.id, clipId: clip.id, ripple: true) }
        }
    }

    private func fadeHandle(isFadeIn: Bool) -> some View {
        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
            .fill(Color.white.opacity(0.75))
            .frame(width: 7, height: 7)
            .rotationEffect(.degrees(45))
            .shadow(color: .black.opacity(0.65), radius: 2)
            .help(isFadeIn ? "Drag right to create Fade-In" : "Drag left to create Fade-Out")
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { val in
                        let dx = isFadeIn ? max(0, val.translation.width) : max(0, -val.translation.width)
                        let sec = min(clip.duration * 0.85, Double(dx / store.pixelsPerSecond))
                        if isFadeIn { fadeInPreviewSec = sec } else { fadeOutPreviewSec = sec }
                    }
                    .onEnded { _ in
                        if isFadeIn {
                            if fadeInPreviewSec > 0.02 {
                                store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: fadeInPreviewSec, curve: 1)
                            }
                            fadeInPreviewSec = 0
                        } else {
                            if fadeOutPreviewSec > 0.02 {
                                store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: fadeOutPreviewSec, curve: 1)
                            }
                            fadeOutPreviewSec = 0
                        }
                    }
            )
    }
}

// ============================================================================
// Interactive Automation Envelope Curve Overlay
// ============================================================================

private struct EnvelopeOverlayView: View {
    @Bindable var store: StudioStore
    let trackId: Int64
    let clip: ClipModel
    let width: CGFloat
    let height: CGFloat
    let interactive: Bool

    private let maxGain: Double = 1.5

    private func pointPos(_ pt: EnvelopePointModel) -> CGPoint {
        let u = (pt.t - clip.start) / max(0.001, clip.duration)
        let x = CGFloat(max(0, min(1, u))) * width
        let y = CGFloat(1.0 - max(0, min(1, pt.val / maxGain))) * height
        return CGPoint(x: x, y: y)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                let defaultY = CGFloat(1.0 - (1.0 / maxGain)) * height
                if clip.envelope.isEmpty {
                    path.move(to: CGPoint(x: 0, y: defaultY))
                    path.addLine(to: CGPoint(x: width, y: defaultY))
                } else {
                    let pts = clip.envelope.sorted(by: { $0.t < $1.t }).map(pointPos)
                    path.move(to: CGPoint(x: 0, y: pts.first?.y ?? defaultY))
                    for p in pts { path.addLine(to: p) }
                    path.addLine(to: CGPoint(x: width, y: pts.last?.y ?? defaultY))
                }
            }
            .stroke(StudioTheme.soloYellow.opacity(interactive ? 0.92 : 0.60), lineWidth: interactive ? 1.5 : 1.0)
            .allowsHitTesting(false)

            if interactive {
                ForEach(clip.envelope) { pt in
                    let pos = pointPos(pt)
                    Circle()
                        .fill(StudioTheme.soloYellow)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color.black.opacity(0.8), lineWidth: 1))
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .position(pos)
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onEnded { val in
                                    let newT = clip.start + Double(val.location.x / max(1, width)) * clip.duration
                                    let newGain = (1.0 - Double(val.location.y / max(1, height))) * maxGain
                                    store.setEnvelopePoint(trackId: trackId, clipId: clip.id, time: newT, gain: newGain)
                                }
                        )
                        .onTapGesture(count: 2) {
                            store.removeEnvelopePoint(trackId: trackId, clipId: clip.id, index: pt.index)
                        }
                }
            }
        }
        .frame(width: width, height: height)
    }
}

// ============================================================================
// Marker / Label Track Lane
// ============================================================================

private struct LabelTrackLaneView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let timelineWidth: CGFloat
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(StudioTheme.bgVoid.opacity(0.5))
                .frame(width: timelineWidth, height: height)

            ForEach(track.labels ?? []) { lbl in
                let x = CGFloat(lbl.t0) * store.pixelsPerSecond
                let w = max(72, CGFloat(max(0, lbl.t1 - lbl.t0)) * store.pixelsPerSecond)
                HStack(spacing: 4) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(lbl.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 7)
                .frame(minWidth: w, maxHeight: 20, alignment: .leading)
                .background(StudioTheme.soloYellow.opacity(0.22), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(StudioTheme.soloYellow.opacity(0.65), lineWidth: 0.75))
                .offset(x: x, y: (height - 20) / 2)
                .onTapGesture {
                    store.seek(to: lbl.t0)
                    if lbl.t1 > lbl.t0 {
                        store.setSelection(t0: lbl.t0, t1: lbl.t1)
                    }
                }
                .contextMenu {
                    Button("Jump to Marker") { store.seek(to: lbl.t0) }
                    Button("Delete Marker", role: .destructive) {
                        store.deleteMarker(trackId: track.id, labelId: lbl.id)
                    }
                }
            }
        }
        .frame(width: timelineWidth, height: height, alignment: .topLeading)
    }
}
