import SwiftUI

/// Apple Pro / Logic Pro Left Inspector:
/// Media Pool · Contextual Active FX Chain + Inline Selected Effect Params + `+ Add Effect` Popover · Markers · History · Clip Inspector
struct SidebarPanelsView: View {
    @Bindable var store: StudioStore
    @State private var showAddEffectPopover: Bool = false
    @State private var editingMarkerKey: String? = nil
    @State private var draftMarkerTitle: String = ""
    @FocusState private var focusedMarkerKey: String?
    @State private var draftClipStretch: Double = 1.0
    @State private var draftClipPitch: Double = 0.0
    @State private var syncedInspectorClipKey: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Crisp Flat Inspector Tab Bar
            HStack(spacing: 2) {
                ForEach(SidebarTab.allCases) { tab in
                    let active = store.activeSidebarTab == tab
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            store.activeSidebarTab = tab
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: active ? .semibold : .regular))
                            Text(tab.rawValue)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(active ? .white : StudioTheme.textMuted)
                        .background(
                            active ? Color.white.opacity(0.065) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .overlay(alignment: .bottom) {
                            if active {
                                Rectangle()
                                    .fill(StudioTheme.auditionBlue)
                                    .frame(height: 2)
                                    .padding(.horizontal, 10)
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
    // 1. MEDIA POOL
    // ========================================================================

    private var filesPanel: some View {
        VStack(spacing: 0) {
            sectionBar(title: "MEDIA POOL") {
                Button { store.importAudioPanel() } label: {
                    Label("Import", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                VStack(spacing: 6) {
                    if store.mediaPool.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text("Drop audio files onto the timeline, including WAV, FLAC, MP3, AIFF, OGG and Opus")
                                .font(.system(size: 11.5))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 22)
                        .frame(maxWidth: .infinity)
                        .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                    } else {
                        ForEach(store.mediaPool) { item in
                            HStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .font(.system(size: 11))
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(item.url.deletingLastPathComponent().lastPathComponent)
                                        .font(.system(size: 10))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                ProIconButton(systemName: "plus", size: 22, iconSize: 10.5, helpText: "Insert at Playhead") {
                                    store.importAudioURL(item.url, targetTrackId: store.selectedTrackId ?? -1, insertTime: store.telemetry.playhead)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }

                    Rectangle().fill(StudioTheme.borderSubtle).frame(height: 1).padding(.vertical, 6)

                    HStack {
                        Text("SESSION TRACKS")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(StudioTheme.textMuted)
                        Spacer()
                    }
                    .padding(.horizontal, 4)

                    ForEach(store.snapshot.tracks.filter(\.isWave)) { tr in
                        let selected = store.selectedTrackId == tr.id
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(StudioTheme.trackColor(tr.colorIndex))
                                .frame(width: 3, height: 15)
                            Text(tr.name)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : StudioTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(tr.clips?.count ?? 0)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            selected ? StudioTheme.auditionBlue.opacity(0.24) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { store.selectOnlyWaveTrack(tr.id) }
                    }
                }
                .padding(10)
            }
        }
        .onChange(of: store.rackTargetMaster) { _, _ in
            store.selectedRackSlotIndex = nil
        }
        .onChange(of: store.selectedTrackId) { _, _ in
            store.selectedRackSlotIndex = nil
        }
    }

    // ========================================================================
    // 2. CONTEXTUAL LOGIC PRO FX CHAIN + INLINE INSPECTOR + `+ ADD EFFECT` POPOVER
    // ========================================================================

    private var effectsRackPanel: some View {
        let hasWaveTrack = store.selectedTrack != nil
        let effectiveMaster = store.rackTargetMaster || !hasWaveTrack
        let targetTrackId: Int64 = effectiveMaster ? -1 : (store.selectedTrack?.id ?? -1)
        let rack: RealtimeRackModel = effectiveMaster
            ? store.snapshot.masterRack
            : (store.selectedTrack?.rack ?? store.snapshot.masterRack)
        let targetTitle = effectiveMaster ? "Master Bus" : (store.selectedTrack?.name ?? "Master Bus")

        return VStack(spacing: 0) {
            // Track / Master Segmented Switch + Rack Power
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    Button("Track FX") {
                        guard hasWaveTrack else { return }
                        store.rackTargetMaster = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: !effectiveMaster ? .semibold : .medium))
                    .foregroundStyle(!effectiveMaster ? .white : (hasWaveTrack ? StudioTheme.textSecondary : StudioTheme.textMuted.opacity(0.45)))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        !effectiveMaster ? Color.white.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    )
                    .disabled(!hasWaveTrack)
                    .help(hasWaveTrack ? "Edit Realtime Inserts on Selected Track" : "Add an audio track to edit Track FX")

                    Button("Master Bus") {
                        store.rackTargetMaster = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: effectiveMaster ? .semibold : .medium))
                    .foregroundStyle(effectiveMaster ? .white : StudioTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        effectiveMaster ? Color.white.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    )
                    .help("Edit Realtime Inserts on Master Output Bus")
                }
                .padding(2)
                .background(StudioTheme.bgVoid.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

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
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            // Chain Header + `+ Add Effect` Popover Trigger
            HStack(spacing: 6) {
                Text(targetTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                Text(rack.slots.count == 1 ? "1 insert" : "\(rack.slots.count) inserts")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
                Spacer()

                Button {
                    showAddEffectPopover.toggle()
                } label: {
                    Label("Add Effect", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showAddEffectPopover, arrowEdge: .trailing) {
                    EffectLibraryPopoverView(
                        store: store,
                        targetTrackId: targetTrackId,
                        isPresented: $showAddEffectPopover
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.borderSubtle).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    // Active FX Chain Slots
                    if rack.slots.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No realtime inserts on \(targetTitle)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Text("Click “+ Add Effect” above to chain realtime EQ, dynamics, Audio Units, or VST3 plugins — or apply offline effects & generators.")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                    } else {
                        VStack(spacing: 4) {
                            ForEach(rack.slots) { slot in
                                let isSelected = store.selectedRackSlotIndex == slot.index
                                HStack(spacing: 8) {
                                    Button {
                                        store.toggleRealtimeSlotActive(trackId: targetTrackId, slotIndex: slot.index, active: !slot.active)
                                    } label: {
                                        Circle()
                                            .fill(slot.active ? StudioTheme.auditionBlue : Color.white.opacity(0.2))
                                            .frame(width: 8, height: 8)
                                    }
                                    .buttonStyle(.plain)
                                    .help(slot.active ? "Bypass Effect" : "Enable Effect")

                                    Text("\(slot.index + 1)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .frame(width: 16, alignment: .leading)

                                    Text(slot.name)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(slot.active ? StudioTheme.textPrimary : StudioTheme.textMuted)
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    if slot.index > 0 {
                                        Button {
                                            store.moveRealtimeEffect(trackId: targetTrackId, from: slot.index, to: slot.index - 1)
                                        } label: {
                                            Image(systemName: "chevron.up").font(.system(size: 10))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .help("Move Up in Chain")
                                    }

                                    if slot.index + 1 < rack.slots.count {
                                        Button {
                                            store.moveRealtimeEffect(trackId: targetTrackId, from: slot.index, to: slot.index + 1)
                                        } label: {
                                            Image(systemName: "chevron.down").font(.system(size: 10))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .help("Move Down in Chain")
                                    }

                                    Button {
                                        store.openEffectEditor(slot.pluginId, trackId: targetTrackId, slotIndex: slot.index)
                                    } label: {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.system(size: 10))
                                            .foregroundStyle(StudioTheme.textSecondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Open Full / Native Plugin Window")

                                    Button {
                                        store.removeRealtimeEffect(trackId: targetTrackId, slotIndex: slot.index)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(StudioTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove Effect")
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    isSelected ? StudioTheme.bgElevated : StudioTheme.bgVoid.opacity(0.5),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? StudioTheme.auditionBlue.opacity(0.65) : StudioTheme.borderSubtle,
                                            lineWidth: isSelected ? 1 : 0.5
                                        )
                                )
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    store.selectedRackSlotIndex = slot.index
                                    store.openEffectEditor(slot.pluginId, trackId: targetTrackId, slotIndex: slot.index)
                                }
                                .onTapGesture {
                                    store.selectedRackSlotIndex = slot.index
                                }
                            }
                        }

                        // Inline Inspector for Selected Realtime Effect Slot!
                        if let selIdx = store.selectedRackSlotIndex,
                           let slot = rack.slots.first(where: { $0.index == selIdx }) {
                            InlineRackEffectInspector(
                                store: store,
                                trackId: targetTrackId,
                                slot: slot
                            )
                            .id("\(targetTrackId)_\(slot.index)_\(slot.pluginId)")
                        }
                    }

                    // Quick Offline Processing Shortcuts (always 1 click away without visual clutter!)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("QUICK PROCESS")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.top, 6)

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            quickActionBtn("Normalize", icon: "waveform.path.ecg") {
                                store.openEffectEditor("builtin:Normalize")
                            }
                            quickActionBtn("Loudness", icon: "gauge.medium") {
                                store.openEffectEditor("builtin:Loudness Normalization")
                            }
                            quickActionBtn("Noise Red.", icon: "sparkles") {
                                store.openEffectEditor("builtin:Noise Reduction")
                            }
                            quickActionBtn("Filter EQ", icon: "slider.horizontal.3") {
                                store.openEffectEditor("builtin:Filter Curve")
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .onChange(of: store.rackTargetMaster) { _, _ in
            store.selectedRackSlotIndex = nil
        }
        .onChange(of: store.selectedTrackId) { _, _ in
            store.selectedRackSlotIndex = nil
        }
    }

    private func quickActionBtn(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    // ========================================================================
    // 3. MARKERS PANEL
    // ========================================================================

    private struct MarkerRowItem: Identifiable {
        let trackId: Int64
        let label: LabelModel
        var id: String { "\(trackId)_\(label.id)" }
    }

    private var markersPanel: some View {
        let allLabels: [MarkerRowItem] = store.snapshot.tracks
            .filter(\.isLabel)
            .flatMap { tr in (tr.labels ?? []).map { MarkerRowItem(trackId: tr.id, label: $0) } }

        return VStack(spacing: 0) {
            sectionBar(title: "MARKERS (\(allLabels.count))") {
                HStack(spacing: 4) {
                    ProIconButton(systemName: "plus", size: 22, iconSize: 11, helpText: "Add Marker (M)") {
                        store.addMarker(title: "Marker \(allLabels.count + 1)")
                    }
                    ProIconButton(systemName: "square.and.arrow.up", size: 22, iconSize: 10.5, helpText: "Export Labels") {
                        store.exportLabelsPanel()
                    }
                }
            }

            ScrollView {
                VStack(spacing: 5) {
                    if allLabels.isEmpty {
                        Text("No markers yet. Press M or '+' to add a marker.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(16)
                    } else {
                        ForEach(allLabels) { entry in
                            let lbl = entry.label
                            let isEditing = editingMarkerKey == entry.id
                            HStack(spacing: 8) {
                                Image(systemName: lbl.t1 - lbl.t0 > 0.001 ? "flag.2.crossed.fill" : "flag.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(StudioTheme.soloYellow)

                                VStack(alignment: .leading, spacing: 2) {
                                    if isEditing {
                                        TextField("Marker name", text: $draftMarkerTitle)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(StudioTheme.textPrimary)
                                            .focused($focusedMarkerKey, equals: entry.id)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .strokeBorder(StudioTheme.auditionBlue, lineWidth: 1)
                                            )
                                            .onSubmit {
                                                let trimmed = draftMarkerTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                                if !trimmed.isEmpty {
                                                    store.updateMarker(
                                                        trackId: entry.trackId,
                                                        labelId: lbl.id,
                                                        t0: lbl.t0,
                                                        t1: lbl.t1,
                                                        title: trimmed
                                                    )
                                                }
                                                focusedMarkerKey = nil
                                                editingMarkerKey = nil
                                            }
                                            .onExitCommand {
                                                focusedMarkerKey = nil
                                                editingMarkerKey = nil
                                            }
                                    } else {
                                        Text(lbl.title.isEmpty ? "Marker" : lbl.title)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(StudioTheme.textPrimary)
                                            .lineLimit(1)
                                    }

                                    let timeStr = (lbl.t1 - lbl.t0 > 0.001)
                                        ? "\(store.formatTime(lbl.t0)) – \(store.formatTime(lbl.t1))"
                                        : store.formatTime(lbl.t0)
                                    Text(timeStr)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if isEditing {
                                    Button {
                                        let trimmed = draftMarkerTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !trimmed.isEmpty {
                                            store.updateMarker(
                                                trackId: entry.trackId,
                                                labelId: lbl.id,
                                                t0: lbl.t0,
                                                t1: lbl.t1,
                                                title: trimmed
                                            )
                                        }
                                        focusedMarkerKey = nil
                                        editingMarkerKey = nil
                                    } label: {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(StudioTheme.meterGreen)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Save Marker Name")
                                } else {
                                    Button {
                                        draftMarkerTitle = lbl.title
                                        editingMarkerKey = entry.id
                                        DispatchQueue.main.async {
                                            focusedMarkerKey = entry.id
                                        }
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(StudioTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Rename Marker")
                                }

                                Button {
                                    if editingMarkerKey == entry.id { editingMarkerKey = nil }
                                    store.deleteMarker(trackId: entry.trackId, labelId: lbl.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(StudioTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                                .help("Delete Marker")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard editingMarkerKey != entry.id else { return }
                                if lbl.t1 - lbl.t0 > 0.001 {
                                    store.setSelection(t0: lbl.t0, t1: lbl.t1)
                                } else {
                                    store.setSelection(t0: lbl.t0, t1: lbl.t0)
                                }
                                store.seek(to: lbl.t0)
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .onChange(of: store.rackTargetMaster) { _, _ in
            store.selectedRackSlotIndex = nil
        }
        .onChange(of: store.selectedTrackId) { _, _ in
            store.selectedRackSlotIndex = nil
        }
    }

    // ========================================================================
    // 4. HISTORY PANEL
    // ========================================================================

    private var historyPanel: some View {
        VStack(spacing: 0) {
            sectionBar(title: "HISTORY") {
                HStack(spacing: 4) {
                    ProIconButton(systemName: "arrow.uturn.backward", size: 22, iconSize: 10.5, helpText: "Undo") { store.undo() }
                        .disabled(!store.snapshot.canUndo)
                        .opacity(store.snapshot.canUndo ? 1 : 0.32)
                    ProIconButton(systemName: "arrow.uturn.forward", size: 22, iconSize: 10.5, helpText: "Redo") { store.redo() }
                        .disabled(!store.snapshot.canRedo)
                        .opacity(store.snapshot.canRedo ? 1 : 0.32)
                }
            }

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.snapshot.history) { item in
                        let isCurrent = item.index == store.snapshot.historyIndex
                        let isFuture = item.index > store.snapshot.historyIndex
                        HStack(spacing: 8) {
                            Text("\(item.index + 1)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(isCurrent ? .white.opacity(0.8) : StudioTheme.textMuted)
                                .frame(width: 24, alignment: .trailing)
                            Text(item.label.isEmpty ? "Initial State" : item.label)
                                .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .white : (isFuture ? StudioTheme.textMuted : StudioTheme.textPrimary))
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            isCurrent ? StudioTheme.auditionBlue.opacity(0.85) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { store.jumpToHistory(item.index) }
                    }
                }
                .padding(10)
            }
        }
        .onChange(of: store.rackTargetMaster) { _, _ in
            store.selectedRackSlotIndex = nil
        }
        .onChange(of: store.selectedTrackId) { _, _ in
            store.selectedRackSlotIndex = nil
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
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(StudioTheme.textMuted)
                            Spacer()
                            Text(clip.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .lineLimit(1)
                        }

                        let clipSyncKey = "\(track.id)_\(clip.id)_\(clip.version)_\(String(format: "%.4f", clip.stretchRatio))_\(clip.centShift)"
                        VStack(spacing: 6) {
                            inspectorRow("Start", store.formatTime(clip.start))
                            inspectorRow("Duration", store.formatTime(clip.duration))
                        }

                        Rectangle().fill(StudioTheme.borderSubtle).frame(height: 1)

                        // Staged in local @State and committed once on release -> ZERO undo-history spam!
                        LightroomSlider(
                            title: "Time Stretch",
                            value: $draftClipStretch,
                            range: 0.25...4.0,
                            defaultValue: 1.0,
                            accent: StudioTheme.auditionBlue,
                            valueFormatter: { String(format: "%.0f%%", $0 * 100) },
                            onEditingEnd: {
                                if abs(draftClipStretch - clip.stretchRatio) > 0.005 {
                                    store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: draftClipStretch)
                                    if let updated = store.selectedClip, updated.id == clip.id {
                                        draftClipStretch = updated.stretchRatio
                                    }
                                }
                            }
                        )

                        LightroomSlider(
                            title: "Pitch Shift",
                            value: $draftClipPitch,
                            range: -1200...1200,
                            defaultValue: 0.0,
                            accent: StudioTheme.auditionCyan,
                            valueFormatter: { String(format: "%+.2f st", $0 / 100.0) },
                            onEditingEnd: {
                                let target = Int(draftClipPitch.rounded())
                                if target != clip.centShift {
                                    store.setClipPitch(trackId: track.id, clipId: clip.id, cents: target)
                                    if let updated = store.selectedClip, updated.id == clip.id {
                                        draftClipPitch = Double(updated.centShift)
                                    }
                                }
                            }
                        )
                        .onChange(of: clipSyncKey, initial: true) { _, newKey in
                            if syncedInspectorClipKey != newKey {
                                syncedInspectorClipKey = newKey
                                draftClipStretch = clip.stretchRatio
                                draftClipPitch = Double(clip.centShift)
                            }
                        }

                        HStack(spacing: 6) {
                            Button("Fade In 0.5s") {
                                store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                            Button("Fade Out 0.5s") {
                                store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.5, curve: 1)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                    .padding(12)
                    .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                } else {
                    Text("Select a clip in the timeline to adjust Time-Stretch, Pitch Shift, and Fades.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(StudioTheme.textMuted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.bgVoid.opacity(0.5), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("SESSION FORMAT")
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(StudioTheme.textMuted)
                    inspectorRow("Sample Rate", "\(Int(store.snapshot.sampleRate)) Hz")
                    inspectorRow("Tempo", "\(Int(store.snapshot.tempo)) BPM (\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower))")
                    inspectorRow("Noise Print", store.snapshot.hasNoiseProfile ? "Captured" : "None",
                                 valueColor: store.snapshot.hasNoiseProfile ? StudioTheme.meterGreen : StudioTheme.textMuted)
                }
                .padding(12)
                .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
            }
            .padding(10)
        }
    }

    private func sectionBar<Trailing: View>(title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(StudioTheme.textMuted)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(StudioTheme.bgHeader.opacity(0.75))
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func inspectorRow(_ key: String, _ val: String, valueColor: Color = StudioTheme.textPrimary) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11.5))
                .foregroundStyle(StudioTheme.textSecondary)
            Spacer()
            Text(val)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
    }
}

// ============================================================================
// Inline Selected Realtime Effect Parameter Inspector (Logic Pro Style)
// ============================================================================

private struct InlineRackEffectInspector: View {
    @Bindable var store: StudioStore
    let trackId: Int64
    let slot: RealtimeSlotModel

    @State private var schema = EffectParamsResponse()
    @State private var doubleValues: [String: Double] = [:]
    @State private var intValues: [String: Int] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var stringValues: [String: String] = [:]

    private static let hiddenInternalKeys: Set<String> = ["showInput", "showOutput", "showActual", "showTarget"]

    private var visibleParams: [EffectParamDescriptor] {
        (schema.params ?? []).filter { !Self.hiddenInternalKeys.contains($0.key) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(slot.name.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(StudioTheme.auditionCyan)
                    .lineLimit(1)
                Spacer()
                Button("Full UI…") {
                    store.openEffectEditor(slot.pluginId, trackId: trackId, slotIndex: slot.index)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            let params = visibleParams
            if params.isEmpty {
                Text("Open Full UI to adjust native AudioUnit / VST3 controls.")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.textMuted)
            } else {
                ForEach(params.prefix(8)) { p in
                    switch p.type {
                    case "bool":
                        Toggle(p.displayName, isOn: Binding(
                            get: { boolValues[p.key] ?? p.value?.boolValue ?? false },
                            set: {
                                boolValues[p.key] = $0
                                pushParams(flush: true)
                            }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.system(size: 11))

                    case "enum":
                        HStack(spacing: 6) {
                            Text(p.displayName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            let opts = p.options ?? []
                            if opts.isEmpty {
                                Text("—")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(StudioTheme.textMuted)
                            } else {
                                Picker("", selection: Binding(
                                    get: { intValues[p.key] ?? p.value?.intValue ?? 0 },
                                    set: { intValues[p.key] = $0; pushParams(flush: true) }
                                )) {
                                    ForEach(opts.indices, id: \.self) { idx in
                                        Text(opts[idx]).tag(idx)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(maxWidth: 130)
                            }
                        }

                    case "string":
                        HStack(spacing: 6) {
                            Text(p.displayName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .lineLimit(1)
                            TextField("", text: Binding(
                                get: { stringValues[p.key] ?? p.value?.stringValue ?? "" },
                                set: { stringValues[p.key] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit { pushParams(flush: true) }
                        }

                    case "int":
                        let lo = p.min ?? 0
                        let hi = max(lo + 1, min(1_000_000, p.max ?? 100))
                        LightroomSlider(
                            title: p.displayName,
                            value: Binding(
                                get: { Double(intValues[p.key] ?? p.value?.intValue ?? Int(lo)) },
                                set: { intValues[p.key] = Int($0.rounded()); pushParams(flush: false) }
                            ),
                            range: lo...hi,
                            defaultValue: Double(p.default?.intValue ?? Int(lo)),
                            accent: StudioTheme.auditionBlue,
                            valueFormatter: { "\(Int($0.rounded())) \(p.unit ?? "")".trimmingCharacters(in: .whitespaces) },
                            compact: true,
                            onEditingEnd: { store.flushRealtimeParams(trackId: trackId, slotIndex: slot.index) }
                        )

                    default:
                        let lo = max(-1_000_000, p.min ?? -48)
                        let hi = max(lo + 0.01, min(1_000_000, p.max ?? 48))
                        LightroomSlider(
                            title: p.displayName,
                            value: Binding(
                                get: { doubleValues[p.key] ?? p.value?.doubleValue ?? 0 },
                                set: { doubleValues[p.key] = $0; pushParams(flush: false) }
                            ),
                            range: lo...hi,
                            defaultValue: p.default?.doubleValue ?? 0,
                            accent: StudioTheme.auditionBlue,
                            valueFormatter: { String(format: "%.1f %@", $0, p.unit ?? "").trimmingCharacters(in: .whitespaces) },
                            compact: true,
                            onEditingEnd: { store.flushRealtimeParams(trackId: trackId, slotIndex: slot.index) }
                        )
                    }
                }

                if params.count > 8 {
                    Button("+\(params.count - 8) more parameters in Full UI…") {
                        store.openEffectEditor(slot.pluginId, trackId: trackId, slotIndex: slot.index)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(StudioTheme.auditionCyan)
                    .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
        .onAppear { load() }
        .onChange(of: store.rackParamsGeneration) { _, _ in load() }
    }

    private func load() {
        let resp = store.getEffectParams(pluginId: slot.pluginId, trackId: trackId, slotIndex: slot.index)
        schema = resp
        doubleValues.removeAll()
        intValues.removeAll()
        boolValues.removeAll()
        stringValues.removeAll()
        for p in resp.params ?? [] {
            switch p.type {
            case "bool": boolValues[p.key] = p.value?.boolValue ?? false
            case "int", "enum": intValues[p.key] = p.value?.intValue ?? 0
            case "string": stringValues[p.key] = p.value?.stringValue ?? ""
            default: doubleValues[p.key] = p.value?.doubleValue ?? 0
            }
        }
    }

    private func pushParams(flush: Bool) {
        var dict: [String: Any] = [:]
        for (k, v) in doubleValues { dict[k] = v }
        for (k, v) in intValues { dict[k] = v }
        for (k, v) in boolValues { dict[k] = v }
        for (k, v) in stringValues { dict[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: data, encoding: .utf8) else { return }
        store.setEffectParams(pluginId: slot.pluginId, paramsJson: s, trackId: trackId, slotIndex: slot.index)
        if flush {
            store.flushRealtimeParams(trackId: trackId, slotIndex: slot.index)
        }
    }
}

// ============================================================================
// Task-Categorized Searchable `+ Add Effect` Popover (Replaces 93-Item Wall!)
// ============================================================================

private struct EffectLibraryPopoverView: View {
    @Bindable var store: StudioStore
    let targetTrackId: Int64
    @Binding var isPresented: Bool

    @State private var search: String = ""
    @State private var selectedGroup: String = "All"

    private let groups = ["All", "Realtime", "Audacity", "AudioUnit", "VST3", "Nyquist"]

    private var filtered: [EffectDescriptor] {
        store.effects.filter { fx in
            let groupOk: Bool
            switch selectedGroup {
            case "Realtime": groupOk = fx.realtime
            case "All":      groupOk = true
            default:         groupOk = (fx.family == selectedGroup)
            }
            let qOk = search.isEmpty
                || fx.name.localizedCaseInsensitiveContains(search)
                || fx.category.localizedCaseInsensitiveContains(search)
                || fx.vendor.localizedCaseInsensitiveContains(search)
            return groupOk && qOk
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(StudioTheme.textMuted)
                    TextField("Search \(store.effects.count) effects, AU, VST3, Nyquist…", text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(groups, id: \.self) { g in
                            let active = selectedGroup == g
                            Button(g) { selectedGroup = g }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                                .background(active ? StudioTheme.auditionBlue : Color.white.opacity(0.06), in: Capsule())
                        }
                    }
                }
            }
            .padding(10)
            .background(StudioTheme.bgHeader)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            let grouped = Dictionary(grouping: filtered, by: \.category)
            let cats = grouped.keys.sorted()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if cats.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text("No matching effects")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(StudioTheme.textSecondary)
                            if !search.isEmpty || selectedGroup != "All" {
                                Button("Clear Filter") {
                                    search = ""
                                    selectedGroup = "All"
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    }

                    ForEach(cats, id: \.self) { cat in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(cat.uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(StudioTheme.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.top, 4)

                            ForEach(grouped[cat] ?? []) { fx in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(fx.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(StudioTheme.textPrimary)
                                            .lineLimit(1)
                                        Text(fx.vendor)
                                            .font(.system(size: 10))
                                            .foregroundStyle(StudioTheme.textMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if fx.realtime {
                                        Button("Insert") {
                                            store.addRealtimeEffect(trackId: targetTrackId, pluginId: fx.id)
                                            isPresented = false
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                                    }
                                    if targetTrackId >= 0 || fx.effectType == 1 {
                                        Button("Apply…") {
                                            let pluginId = fx.id
                                            isPresented = false
                                            DispatchQueue.main.async {
                                                store.openEffectEditor(pluginId)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(StudioTheme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(StudioTheme.bgElevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .frame(width: 340, height: 460)
        .background(StudioTheme.bgPanel)
    }
}
