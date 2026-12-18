import SwiftUI

struct SidebarPanelsView: View {
    @Bindable var store: StudioStore
    @State private var fxSearch: String = ""
    @State private var fxFamilyFilter: String = "All"

    var body: some View {
        VStack(spacing: 0) {
            // Audition Panel Tabs
            HStack(spacing: 2) {
                ForEach(SidebarTab.allCases) { tab in
                    let active = store.activeSidebarTab == tab
                    Button {
                        store.activeSidebarTab = tab
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .foregroundStyle(active ? StudioTheme.auditionCyan : StudioTheme.textSecondary)
                        .background(active ? StudioTheme.bgPanel : Color.clear)
                        .overlay(alignment: .top) {
                            if active {
                                Rectangle().fill(StudioTheme.auditionCyan).frame(height: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(StudioTheme.bgVoid)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            // Active Tab Body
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
    // 1. FILES / MEDIA POOL PANEL
    // ========================================================================

    private var filesPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("MEDIA POOL")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(StudioTheme.textMuted)
                    .tracking(0.8)
                Spacer()
                Button { store.importAudioPanel() } label: {
                    Label("Import", systemImage: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(8)
            .background(StudioTheme.bgElevated)

            ScrollView {
                VStack(spacing: 4) {
                    if store.mediaPool.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 24))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text("Drop WAV, FLAC, MP3, AIFF, M4A, OGG or Opus files anywhere on the timeline")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(20)
                    } else {
                        ForEach(store.mediaPool) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                VStack(alignment: .leading, spacing: 2) {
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
                                Button {
                                    store.importAudioURL(item.url, targetTrackId: store.selectedTrackId ?? -1, insertTime: store.transport.playhead)
                                } label: {
                                    Image(systemName: "plus.square")
                                        .font(.system(size: 12))
                                        .foregroundStyle(StudioTheme.auditionCyan)
                                }
                                .buttonStyle(.plain)
                                .help("Insert onto Timeline at Playhead")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }

                    // Active Session Tracks Quick List
                    Divider().padding(.vertical, 6)
                    HStack {
                        Text("SESSION TRACKS")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(StudioTheme.textMuted)
                        Spacer()
                    }
                    .padding(.horizontal, 4)

                    ForEach(store.snapshot.tracks.filter(\.isWave)) { tr in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(StudioTheme.trackColor(tr.colorIndex))
                                .frame(width: 7, height: 7)
                            Text(tr.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(tr.clips?.count ?? 0) clips")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(store.selectedTrackId == tr.id ? StudioTheme.auditionBlue.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                        .onTapGesture {
                            store.selectOnlyWaveTrack(tr.id)
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // ========================================================================
    // 2. ADOBE AUDITION EFFECTS RACK (Track / Master Bus Non-Destructive Chain + Browser)
    // ========================================================================

    private var effectsRackPanel: some View {
        let targetTrackId: Int64 = store.rackTargetMaster ? -1 : (store.selectedTrack?.id ?? -1)
        let rack: RealtimeRackModel = store.rackTargetMaster
            ? store.snapshot.masterRack
            : (store.selectedTrack?.rack ?? store.snapshot.masterRack)
        let targetTitle = store.rackTargetMaster ? "Master Bus" : (store.selectedTrack?.name ?? "Master Bus")

        return VStack(spacing: 0) {
            // Track vs Master Bus Switcher + Master Power
            HStack(spacing: 6) {
                Picker("", selection: $store.rackTargetMaster) {
                    Text("Track FX").tag(false)
                    Text("Master Bus").tag(true)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                Button {
                    store.toggleRealtimeRackActive(trackId: targetTrackId, active: !rack.active)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 22)
                        .foregroundStyle(rack.active ? StudioTheme.bgVoid : StudioTheme.textMuted)
                        .background(rack.active ? StudioTheme.auditionCyan : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Toggle Entire Effects Rack Power")
            }
            .padding(8)
            .background(StudioTheme.bgElevated)

            HStack {
                Text("TARGET: \(targetTitle.uppercased())")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(StudioTheme.auditionCyan)
                    .lineLimit(1)
                Spacer()
                Text("\(rack.slots.count) / 16 slots")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(StudioTheme.bgVoid.opacity(0.6))

            // Active Realtime Rack Slots
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(rack.slots) { slot in
                        HStack(spacing: 6) {
                            // Slot Power LED
                            Button {
                                store.toggleRealtimeSlotActive(trackId: targetTrackId, slotIndex: slot.index, active: !slot.active)
                            } label: {
                                Circle()
                                    .fill(slot.active ? StudioTheme.auditionCyan : StudioTheme.textMuted.opacity(0.35))
                                    .frame(width: 9, height: 9)
                                    .shadow(color: slot.active ? StudioTheme.auditionCyan.opacity(0.7) : .clear, radius: 3)
                            }
                            .buttonStyle(.plain)

                            Text("\(slot.index + 1)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(width: 14)

                            Button {
                                store.openEffectEditor(slot.pluginId, trackId: targetTrackId, slotIndex: slot.index)
                            } label: {
                                HStack {
                                    Text(slot.name)
                                        .font(.system(size: 11, weight: .semibold))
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
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(slot.active ? StudioTheme.auditionCyan.opacity(0.35) : StudioTheme.borderSubtle, lineWidth: 1))
                    }

                    // Searchable Browser for ALL 93+ Audacity Built-in, AudioUnit, VST3 & Nyquist Plugins!
                    Divider().padding(.vertical, 6)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("ADD REALTIME / OFFLINE EFFECT (\(store.effects.count))")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(StudioTheme.textMuted)

                        TextField("Search effects, AU, VST3, Nyquist…", text: $fxSearch)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(["All", "Audacity", "AudioUnit", "VST3", "Nyquist"], id: \.self) { fam in
                                    Button(fam) { fxFamilyFilter = fam }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .foregroundStyle(fxFamilyFilter == fam ? StudioTheme.bgVoid : StudioTheme.textSecondary)
                                        .background(fxFamilyFilter == fam ? StudioTheme.auditionCyan : StudioTheme.bgVoid, in: Capsule())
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
                                    Text("\(fx.family) • \(fx.category)")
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
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .foregroundStyle(StudioTheme.bgVoid)
                                    .background(StudioTheme.auditionCyan, in: RoundedRectangle(cornerRadius: 4))
                                    .help("Insert into Real-Time Effects Rack")
                                }
                                Button("Open") {
                                    store.openEffectEditor(fx.id)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 9.5, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .foregroundStyle(StudioTheme.textPrimary)
                                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(StudioTheme.border, lineWidth: 0.75))
                                .help("Open Offline / Destructive Effect Editor")
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(StudioTheme.bgVoid.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
                .padding(8)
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
    // 3. MARKERS PANEL (Adobe Audition Markers <-> AU3 LabelTrack)
    // ========================================================================

    private var markersPanel: some View {
        let allLabels: [(Int64, LabelModel)] = store.snapshot.tracks
            .filter(\.isLabel)
            .flatMap { tr in (tr.labels ?? []).map { (tr.id, $0) } }

        return VStack(spacing: 0) {
            HStack {
                Text("MARKERS (\(allLabels.count))")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(StudioTheme.textMuted)
                Spacer()
                Button { store.addMarker(title: "Marker \(allLabels.count + 1)") } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Add Marker at Playhead / Selection (M)")

                Button { store.exportLabelsPanel() } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Export Labels")
            }
            .padding(8)
            .background(StudioTheme.bgElevated)

            ScrollView {
                VStack(spacing: 4) {
                    if allLabels.isEmpty {
                        Text("No markers yet. Press '+' to add a point or region marker.")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(16)
                    } else {
                        ForEach(allLabels, id: \.1.id) { (trackId, lbl) in
                            HStack(spacing: 6) {
                                Image(systemName: lbl.t1 > lbl.t0 ? "bracket.square" : "bookmark.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(StudioTheme.soloYellow)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(lbl.title)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                    Text("\(formatTimecode(lbl.t0)) – \(formatTimecode(lbl.t1))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                Spacer()
                                Button {
                                    store.deleteMarker(trackId: trackId, labelId: lbl.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                            .onTapGesture {
                                store.seek(to: lbl.t0)
                                if lbl.t1 > lbl.t0 {
                                    store.setSelection(t0: lbl.t0, t1: lbl.t1)
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // ========================================================================
    // 4. HISTORY PANEL (Audition Time-Travel Undo Stack <-> AU3 UndoManager)
    // ========================================================================

    private var historyPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("UNDO HISTORY")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(StudioTheme.textMuted)
                Spacer()
                Button("Undo") { store.undo() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!store.snapshot.canUndo)
                Button("Redo") { store.redo() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!store.snapshot.canRedo)
            }
            .padding(8)
            .background(StudioTheme.bgElevated)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.snapshot.history) { item in
                        let isCurrent = item.index == store.snapshot.historyIndex
                        let isFuture = item.index > store.snapshot.historyIndex
                        HStack(spacing: 8) {
                            Text("\(item.index)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(isCurrent ? StudioTheme.bgVoid : StudioTheme.textMuted)
                                .frame(width: 22, alignment: .trailing)
                            Text(item.label.isEmpty ? "Initial State" : item.label)
                                .font(.system(size: 11, weight: isCurrent ? .bold : .regular))
                                .foregroundStyle(isCurrent ? StudioTheme.bgVoid : (isFuture ? StudioTheme.textMuted : StudioTheme.textPrimary))
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(isCurrent ? StudioTheme.auditionCyan : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.jumpToHistory(item.index)
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // ========================================================================
    // 5. PROPERTIES INSPECTOR (Selected Clip Time-Stretch / Pitch / Gain / Fades)
    // ========================================================================

    private var propertiesPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let track = store.selectedTrack, let clip = store.selectedClip {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("CLIP PROPERTIES")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                Spacer()
                                Text(clip.name)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .lineLimit(1)
                            }

                            LabeledContent("Start") {
                                Text(formatTimecode(clip.start)).font(.system(size: 11, design: .monospaced))
                            }
                            LabeledContent("Duration") {
                                Text(formatTimecode(clip.duration)).font(.system(size: 11, design: .monospaced))
                            }

                            Divider()

                            // Real-Time Non-Destructive Time-Stretch (StaffPad / AU3)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Time Stretch")
                                        .font(.system(size: 10.5, weight: .medium))
                                    Spacer()
                                    Text(String(format: "%.0f%%", clip.stretchRatio * 100))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(StudioTheme.timecodeGreen)
                                }
                                Slider(
                                    value: Binding(
                                        get: { clip.stretchRatio },
                                        set: { store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: $0) }
                                    ),
                                    in: 0.25...4.0
                                )
                                .controlSize(.small)
                            }

                            // Real-Time Pitch Shift (Cents / Semitones)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Pitch Shift")
                                        .font(.system(size: 10.5, weight: .medium))
                                    Spacer()
                                    Text(String(format: "%+.2f st", Double(clip.centShift) / 100.0))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(StudioTheme.timecodeGreen)
                                }
                                Slider(
                                    value: Binding(
                                        get: { Double(clip.centShift) },
                                        set: { store.setClipPitch(trackId: track.id, clipId: clip.id, cents: Int($0.rounded())) }
                                    ),
                                    in: -1200...1200,
                                    step: 50
                                )
                                .controlSize(.small)
                            }

                            HStack(spacing: 6) {
                                Button("Fade In 0.5s") {
                                    store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                                Button("Fade Out 0.5s") {
                                    store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(4)
                    }
                } else {
                    Text("Select a clip in the Multitrack timeline to inspect Time-Stretch, Pitch Shift, Fades, and Envelope settings.")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textMuted)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SESSION FORMAT")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(StudioTheme.auditionCyan)
                        LabeledContent("Sample Rate") {
                            Text("\(Int(store.snapshot.sampleRate)) Hz").font(.system(size: 11, design: .monospaced))
                        }
                        LabeledContent("Tempo") {
                            Text("\(Int(store.snapshot.tempo)) BPM (\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower))")
                                .font(.system(size: 11, design: .monospaced))
                        }
                        LabeledContent("Noise Print") {
                            Text(store.snapshot.hasNoiseProfile ? "Captured" : "None")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(store.snapshot.hasNoiseProfile ? StudioTheme.meterGreen : StudioTheme.textMuted)
                        }
                    }
                    .padding(4)
                }
            }
            .padding(10)
        }
    }
}
