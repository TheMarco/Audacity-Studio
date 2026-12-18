import SwiftUI

/// Lightroom & Final Cut Pro style dark obsidian Inspector, Media Pool, Effects Rack, Markers & History
struct SidebarPanelsView: View {
    @Bindable var store: StudioStore
    @State private var fxSearch: String = ""
    @State private var fxFamilyFilter: String = "All"

    var body: some View {
        VStack(spacing: 0) {
            // Sleek Pro Inspector Tab Strip
            HStack(spacing: 2) {
                ForEach(SidebarTab.allCases) { tab in
                    let active = store.activeSidebarTab == tab
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                            store.activeSidebarTab = tab
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            Text(tab.rawValue)
                                .font(.system(size: 9.5, weight: active ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(active ? .white : StudioTheme.textMuted)
                        .background(
                            active ? Color.white.opacity(0.07) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(alignment: .bottom) {
                            if active {
                                Capsule()
                                    .fill(StudioTheme.auditionBlue)
                                    .frame(width: 22, height: 2)
                                    .offset(y: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(StudioTheme.bgHeader)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            Group {
                switch store.activeSidebarTab {
                case .files:      filesPanel
                case .effects:    effectsRackPanel
                case .markers:    markersPanel
                case .history:    historyPanel
                case .properties: propertiesPanel
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(StudioTheme.bgPanel)
        .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.border).frame(width: 1) }
    }

    // ========================================================================
    // 1. MEDIA POOL (Final Cut Pro Browser style)
    // ========================================================================

    private var filesPanel: some View {
        VStack(spacing: 0) {
            sectionBar(title: "MEDIA POOL") {
                Button { store.importAudioPanel() } label: {
                    Label("Import", systemImage: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                VStack(spacing: 5) {
                    if store.mediaPool.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text("Drop WAV, FLAC, MP3, AIFF, M4A, OGG or Opus files onto the timeline")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                        .background(StudioTheme.bgVoid.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                    } else {
                        ForEach(store.mediaPool) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .font(.system(size: 11))
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(item.url.deletingLastPathComponent().lastPathComponent)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                ProIconButton(systemName: "plus", size: 22, iconSize: 10, helpText: "Insert at Playhead") {
                                    store.importAudioURL(item.url, targetTrackId: store.selectedTrackId ?? -1, insertTime: store.transport.playhead)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                        }
                    }

                    Rectangle().fill(StudioTheme.borderSubtle).frame(height: 0.75).padding(.vertical, 6)

                    HStack {
                        Text("SESSION TRACKS")
                            .font(.system(size: 9.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(StudioTheme.textMuted)
                        Spacer()
                    }
                    .padding(.horizontal, 4)

                    ForEach(store.snapshot.tracks.filter(\.isWave)) { tr in
                        let selected = store.selectedTrackId == tr.id
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(StudioTheme.trackColor(tr.colorIndex))
                                .frame(width: 3, height: 14)
                            Text(tr.name)
                                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : StudioTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(tr.clips?.count ?? 0)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.3), in: Capsule())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            selected ? StudioTheme.auditionBlue.opacity(0.22) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { store.selectOnlyWaveTrack(tr.id) }
                    }
                }
                .padding(10)
            }
        }
    }

    // ========================================================================
    // 2. LOGIC PRO / AUDITION EFFECTS RACK (Machined Slots + 93+ Plugin Browser)
    // ========================================================================

    private var effectsRackPanel: some View {
        let targetTrackId: Int64 = store.rackTargetMaster ? -1 : (store.selectedTrack?.id ?? -1)
        let rack: RealtimeRackModel = store.rackTargetMaster
            ? store.snapshot.masterRack
            : (store.selectedTrack?.rack ?? store.snapshot.masterRack)
        let targetTitle = store.rackTargetMaster ? "Master Bus" : (store.selectedTrack?.name ?? "Master Bus")

        return VStack(spacing: 0) {
            // Segmented Track / Master Switch + Master Power
            HStack(spacing: 6) {
                Picker("", selection: $store.rackTargetMaster) {
                    Text("Track FX").tag(false)
                    Text("Master Bus").tag(true)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                ProIconButton(
                    systemName: "power",
                    isActive: rack.active,
                    activeColor: StudioTheme.auditionBlue,
                    size: 24,
                    iconSize: 11,
                    helpText: "Bypass / Enable Entire Rack"
                ) {
                    store.toggleRealtimeRackActive(trackId: targetTrackId, active: !rack.active)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(StudioTheme.bgHeader.opacity(0.65))
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 0.75) }

            HStack {
                Text(targetTitle.uppercased())
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(1)
                Spacer()
                Text("\(rack.slots.count) / 16")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ScrollView {
                VStack(spacing: 5) {
                    if rack.slots.isEmpty {
                        Text("No realtime inserts on \(targetTitle). Click '+ Rack' below to chain plugins.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(StudioTheme.bgVoid.opacity(0.4), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        ForEach(rack.slots) { slot in
                            HStack(spacing: 7) {
                                // Illuminated LED Power Dot
                                Button {
                                    store.toggleRealtimeSlotActive(trackId: targetTrackId, slotIndex: slot.index, active: !slot.active)
                                } label: {
                                    Circle()
                                        .fill(slot.active ? StudioTheme.auditionBlue : Color.white.opacity(0.18))
                                        .frame(width: 8, height: 8)
                                        .shadow(color: slot.active ? StudioTheme.auditionBlue.opacity(0.75) : .clear, radius: 4)
                                }
                                .buttonStyle(.plain)

                                Text("\(slot.index + 1)")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(StudioTheme.textMuted)
                                    .frame(width: 14)

                                Button {
                                    store.openEffectEditor(slot.pluginId, trackId: targetTrackId, slotIndex: slot.index)
                                } label: {
                                    HStack {
                                        Text(slot.name)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(slot.active ? StudioTheme.textPrimary : StudioTheme.textMuted)
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "slider.horizontal.3")
                                            .font(.system(size: 10))
                                            .foregroundStyle(StudioTheme.textSecondary)
                                    }
                                }
                                .buttonStyle(.plain)

                                if slot.index > 0 {
                                    Button {
                                        store.moveRealtimeEffect(trackId: targetTrackId, from: slot.index, to: slot.index - 1)
                                    } label: {
                                        Image(systemName: "chevron.up").font(.system(size: 9))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(StudioTheme.textMuted)
                                }

                                Button {
                                    store.removeRealtimeEffect(trackId: targetTrackId, slotIndex: slot.index)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(
                                LinearGradient(
                                    colors: [StudioTheme.bgElevated, Color(white: 0.125)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(slot.active ? StudioTheme.auditionBlue.opacity(0.4) : StudioTheme.borderSubtle, lineWidth: 0.65)
                            )
                        }
                    }

                    Rectangle().fill(StudioTheme.borderSubtle).frame(height: 0.75).padding(.vertical, 6)

                    // Plugin Browser
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("PLUGIN LIBRARY")
                                .font(.system(size: 9.5, weight: .semibold))
                                .tracking(0.8)
                                .foregroundStyle(StudioTheme.textMuted)
                            Spacer()
                            Text("\(store.effects.count) available")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                        }

                        // Clean macOS search pill
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10.5))
                                .foregroundStyle(StudioTheme.textMuted)
                            TextField("Search effects, AU, VST3, Nyquist…", text: $fxSearch)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11))
                            if !fxSearch.isEmpty {
                                Button { fxSearch = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(StudioTheme.bgVoid.opacity(0.7), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(["All", "Audacity", "AudioUnit", "VST3", "Nyquist"], id: \.self) { fam in
                                    let active = fxFamilyFilter == fam
                                    Button(fam) { fxFamilyFilter = fam }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 9.5, weight: active ? .semibold : .medium))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                                        .background(active ? StudioTheme.auditionBlue : Color.white.opacity(0.05), in: Capsule())
                                }
                            }
                        }

                        ForEach(filteredEffects) { fx in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(fx.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                        .lineLimit(1)
                                    Text("\(fx.family) · \(fx.category)")
                                        .font(.system(size: 9))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if fx.realtime {
                                    Button("+ Rack") {
                                        store.addRealtimeEffect(trackId: targetTrackId, pluginId: fx.id)
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .foregroundStyle(.white)
                                    .background(StudioTheme.auditionBlue.opacity(0.85), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                }
                                Button("Open") {
                                    store.openEffectEditor(fx.id)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 9.5, weight: .medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .foregroundStyle(StudioTheme.textPrimary)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(StudioTheme.bgVoid.opacity(0.4), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                .padding(10)
            }
        }
    }

    private var filteredEffects: [EffectDescriptor] {
        store.effects.filter { fx in
            let famOk = (fxFamilyFilter == "All") || (fx.family == fxFamilyFilter)
            let qOk = fxSearch.isEmpty || fx.name.localizedCaseInsensitiveContains(fxSearch)
                || fx.category.localizedCaseInsensitiveContains(fxSearch)
                || fx.vendor.localizedCaseInsensitiveContains(fxSearch)
            return famOk && qOk
        }
    }

    // ========================================================================
    // 3. MARKERS PANEL
    // ========================================================================

    private var markersPanel: some View {
        let allLabels: [(Int64, LabelModel)] = store.snapshot.tracks
            .filter(\.isLabel)
            .flatMap { tr in (tr.labels ?? []).map { (tr.id, $0) } }

        return VStack(spacing: 0) {
            sectionBar(title: "MARKERS (\(allLabels.count))") {
                HStack(spacing: 4) {
                    ProIconButton(systemName: "plus", size: 22, iconSize: 10, helpText: "Add Marker (M)") {
                        store.addMarker(title: "Marker \(allLabels.count + 1)")
                    }
                    ProIconButton(systemName: "square.and.arrow.up", size: 22, iconSize: 10, helpText: "Export Labels") {
                        store.exportLabelsPanel()
                    }
                }
            }

            ScrollView {
                VStack(spacing: 5) {
                    if allLabels.isEmpty {
                        Text("No markers yet. Press M or '+' to add a marker.")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(16)
                    } else {
                        ForEach(allLabels, id: \.1.id) { (trackId, lbl) in
                            HStack(spacing: 8) {
                                Image(systemName: lbl.t1 > lbl.t0 ? "bracket.square" : "bookmark.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(StudioTheme.soloYellow)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(lbl.title)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                    Text("\(formatTimecode(lbl.t0)) – \(formatTimecode(lbl.t1))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                Spacer()
                                ProIconButton(systemName: "trash", size: 22, iconSize: 10, helpText: "Delete Marker") {
                                    store.deleteMarker(trackId: trackId, labelId: lbl.id)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                store.seek(to: lbl.t0)
                                if lbl.t1 > lbl.t0 { store.setSelection(t0: lbl.t0, t1: lbl.t1) }
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
    }

    // ========================================================================
    // 4. HISTORY PANEL (Lightroom / Audition Time-Travel Undo Stack)
    // ========================================================================

    private var historyPanel: some View {
        VStack(spacing: 0) {
            sectionBar(title: "HISTORY") {
                HStack(spacing: 4) {
                    ProIconButton(systemName: "arrow.uturn.backward", size: 22, iconSize: 10, helpText: "Undo") { store.undo() }
                        .disabled(!store.snapshot.canUndo)
                        .opacity(store.snapshot.canUndo ? 1 : 0.35)
                    ProIconButton(systemName: "arrow.uturn.forward", size: 22, iconSize: 10, helpText: "Redo") { store.redo() }
                        .disabled(!store.snapshot.canRedo)
                        .opacity(store.snapshot.canRedo ? 1 : 0.35)
                }
            }

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.snapshot.history) { item in
                        let isCurrent = item.index == store.snapshot.historyIndex
                        let isFuture = item.index > store.snapshot.historyIndex
                        HStack(spacing: 8) {
                            Text("\(item.index)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(isCurrent ? .white.opacity(0.8) : StudioTheme.textMuted)
                                .frame(width: 22, alignment: .trailing)
                            Text(item.label.isEmpty ? "Initial State" : item.label)
                                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .white : (isFuture ? StudioTheme.textMuted : StudioTheme.textPrimary))
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            isCurrent ? StudioTheme.auditionBlue.opacity(0.85) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { store.jumpToHistory(item.index) }
                    }
                }
                .padding(10)
            }
        }
    }

    // ========================================================================
    // 5. LIGHTROOM-STYLE CLIP & SESSION INSPECTOR
    // ========================================================================

    private var propertiesPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let track = store.selectedTrack, let clip = store.selectedClip {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("AUDIO CLIP")
                                .font(.system(size: 9.5, weight: .semibold))
                                .tracking(0.9)
                                .foregroundStyle(StudioTheme.textMuted)
                            Spacer()
                            Text(clip.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .lineLimit(1)
                        }

                        VStack(spacing: 6) {
                            inspectorRow("Start", formatTimecode(clip.start))
                            inspectorRow("Duration", formatTimecode(clip.duration))
                        }

                        Rectangle().fill(StudioTheme.borderSubtle).frame(height: 0.75)

                        LightroomSlider(
                            title: "Time Stretch",
                            value: Binding(
                                get: { clip.stretchRatio },
                                set: { store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: $0) }
                            ),
                            range: 0.25...4.0,
                            defaultValue: 1.0,
                            accent: StudioTheme.auditionBlue,
                            valueFormatter: { String(format: "%.0f%%", $0 * 100) }
                        )

                        LightroomSlider(
                            title: "Pitch Shift",
                            value: Binding(
                                get: { Double(clip.centShift) },
                                set: { store.setClipPitch(trackId: track.id, clipId: clip.id, cents: Int($0.rounded())) }
                            ),
                            range: -1200...1200,
                            defaultValue: 0.0,
                            accent: StudioTheme.auditionCyan,
                            valueFormatter: { String(format: "%+.2f st", $0 / 100.0) }
                        )

                        HStack(spacing: 6) {
                            Button("Fade In 0.5s") {
                                store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

                            Button("Fade Out 0.5s") {
                                store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                        }
                    }
                    .padding(12)
                    .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                } else {
                    Text("Select a clip in the timeline to adjust Time-Stretch, Pitch Shift, and Fades.")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textMuted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.bgVoid.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("SESSION FORMAT")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.9)
                        .foregroundStyle(StudioTheme.textMuted)
                    inspectorRow("Sample Rate", "\(Int(store.snapshot.sampleRate)) Hz")
                    inspectorRow("Tempo", "\(Int(store.snapshot.tempo)) BPM (\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower))")
                    inspectorRow("Noise Print", store.snapshot.hasNoiseProfile ? "Captured" : "None",
                                 valueColor: store.snapshot.hasNoiseProfile ? StudioTheme.meterGreen : StudioTheme.textMuted)
                }
                .padding(12)
                .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
            }
            .padding(10)
        }
    }

    private func sectionBar<Trailing: View>(title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.9)
                .foregroundStyle(StudioTheme.textMuted)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(StudioTheme.bgHeader.opacity(0.65))
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 0.75) }
    }

    private func inspectorRow(_ key: String, _ val: String, valueColor: Color = StudioTheme.textPrimary) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.textSecondary)
            Spacer()
            Text(val)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
    }
}
