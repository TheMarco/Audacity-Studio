import SwiftUI

/// The same controls can live in a single-sidebar layout or stay alongside
/// Media, Effects and History in a separate right-hand inspector.
struct StudioInspector: View {
    @Bindable var store: StudioStore
    var docked = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openSections: Set<Section> = [.track, .clip, .selection]
    @State private var soloSection: Section? = .clip
    @State private var hovering: Section?
    @State private var name = ""
    @State private var editingName = false
    @FocusState private var naming: Bool

    private enum Section: String, CaseIterable {
        case track = "Track"
        case clip = "Clip"
        case selection = "Selection"
        case session = "Session"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if docked {
                    Image(systemName: "slider.horizontal.3")
                    Text("Inspector").font(StudioTheme.titleFont)
                } else {
                    Button("Dock on Right") { store.openInspector() }
                        .buttonStyle(.plain)
                        .font(StudioTheme.captionFont)
                }
                Spacer()
                Menu {
                    Toggle("Solo Sections", isOn: $store.soloInspector)
                    Button("Expand All") {
                        store.soloInspector = false
                        openSections = Set(Section.allCases)
                    }
                    Button("Collapse All") {
                        store.soloInspector = false
                        openSections = []
                    }
                    Divider()
                    if docked {
                        Button("Move to Sidebar") { store.revealSidebar(.properties) }
                    } else {
                        Button("Dock on Right") { store.openInspector() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 23, height: 23)
                }
                .buttonStyle(.plain)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Inspector options")
                .help("Inspector options")
                if docked {
                    ProIconButton(systemName: "xmark", size: 22, iconSize: 10,
                                  helpText: "Hide Inspector (⌥⌘I)") { store.toggleInspector() }
                }
            }
            .padding(.leading, 13)
            .padding(.trailing, 8)
            .frame(height: docked ? 36 : 30)
            .background(StudioTheme.bgHeader)
            .overlay(alignment: .bottom) { Divider() }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let track = store.selectedTrack {
                        identity(track)
                        section(.track, summary: track.channels == 1 ? "Mono" : "Stereo") {
                            trackControls(track)
                                .id(track.id)
                        }
                        if let clip = store.selectedClip {
                            let clips = store.orderedClips
                            let index = clips.firstIndex { $0.id == clip.id } ?? 0
                            section(.clip, summary: "\(index + 1) of \(clips.count)") {
                                ClipInspector(store: store, track: track, clip: clip, clips: clips)
                                    .id(clip.id)
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No audio track").font(StudioTheme.titleFont)
                            Text("Import audio or record a track to inspect it here.")
                                .foregroundStyle(StudioTheme.textSecondary)
                            Button("Import Audio…") { store.importAudioPanel() }
                        }
                        .padding(12)
                    }
                    let selection = store.snapshot.selection
                    if selection.hasTimeRange {
                        section(.selection, summary: store.formatTime(selection.duration, duration: true)) {
                            selectionControls(selection)
                        }
                    }
                    section(.session, summary: "\(Int(store.snapshot.sampleRate).formatted()) Hz") {
                        VStack(spacing: 7) {
                            LabeledContent("Tempo", value: "\(Int(store.snapshot.tempo)) BPM")
                            LabeledContent("Time signature", value: "\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower)")
                            LabeledContent("Noise print", value: store.snapshot.hasNoiseProfile ? "Captured" : "None")
                        }
                        .monospacedDigit()
                        .foregroundStyle(StudioTheme.textSecondary)
                        .padding(12)
                    }
                    Divider()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(StudioTheme.controlFont)
        .foregroundStyle(StudioTheme.textPrimary)
        .onChange(of: store.selectedClip?.id, initial: true) { _, _ in
            if store.soloInspector || soloSection == .clip { soloSection = primarySection }
        }
        .onChange(of: store.selectedTrackId) { _, _ in
            if store.soloInspector { soloSection = primarySection }
        }
        .onChange(of: store.snapshot.selection.hasTimeRange) { _, selected in
            if selected && store.soloInspector { soloSection = .selection }
            if !selected && soloSection == .selection { soloSection = primarySection }
        }
    }

    private var primarySection: Section {
        guard store.selectedTrack != nil else { return .session }
        return store.selectedClip == nil ? .track : .clip
    }

    private func section<Content: View>(_ section: Section, summary: String, @ViewBuilder content: () -> Content) -> some View {
        let expanded = store.soloInspector ? soloSection == section : openSections.contains(section)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                let option = NSEvent.modifierFlags.contains(.option)
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    if option { store.soloInspector.toggle() }
                    if store.soloInspector {
                        soloSection = expanded && !option ? nil : section
                    } else if expanded && !option {
                        openSections.remove(section)
                    } else {
                        openSections.insert(section)
                        soloSection = section
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(StudioTheme.badgeFont)
                        .foregroundStyle(StudioTheme.textSecondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(section.rawValue).font(StudioTheme.titleFont)
                    Spacer(minLength: 5)
                    Text(summary)
                        .font(section == .selection ? StudioTheme.valueFont : StudioTheme.captionFont)
                        .foregroundStyle(section == .selection ? StudioTheme.timecodeGreen : StudioTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 13)
                .frame(height: 31)
                .background(hovering == section ? StudioTheme.bgControl : StudioTheme.bgElevated)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .help("Show or hide \(section.rawValue.lowercased()) controls · Option-click to toggle solo sections")
            .onHover { inside in
                if inside { hovering = section }
                else if hovering == section { hovering = nil }
            }
            if expanded {
                content().transition(.opacity)
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func identity(_ track: TrackModel) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(StudioTheme.trackColors.indices, id: \.self) { index in
                    Button(StudioTheme.trackColorNames[index]) { store.setTrackColor(track.id, colorIndex: index) }
                }
            } label: {
                RoundedRectangle(cornerRadius: 2)
                    .fill(StudioTheme.trackColor(track.colorIndex))
                    .frame(width: 5, height: 28)
                    .frame(width: 14, height: 32)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Track color")
            .help("Change track color")

            VStack(alignment: .leading, spacing: 2) {
                if editingName {
                    TextField("Track name", text: $name)
                        .focused($naming)
                        .onAppear { naming = true }
                        .onChange(of: naming) { _, active in if !active { editingName = false } }
                        .onSubmit {
                            if name != track.name { store.renameTrack(track.id, name: name) }
                            naming = false
                        }
                        .onExitCommand { naming = false }
                } else {
                    Menu {
                        ForEach(store.snapshot.tracks.filter(\.isWave)) { item in
                            Button(item.name) {
                                store.selectOnlyWaveTrack(item.id)
                                store.revealTrackToken &+= 1
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(track.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            Image(systemName: "chevron.down").font(StudioTheme.badgeFont)
                        }
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .help("Switch track · \(track.name)")
                }
                let count = track.clips?.count ?? 0
                Text("\(Int(track.sampleRate ?? store.snapshot.sampleRate)) Hz  ·  \(count) \(count == 1 ? "clip" : "clips")")
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(StudioTheme.textMuted)
            }
            Spacer(minLength: 2)
            ProIconButton(systemName: "pencil", size: 24, iconSize: 12, helpText: "Rename track") {
                name = track.name
                editingName = true
            }
        }
        .onChange(of: track.id) { _, _ in editingName = false }
        .padding(.horizontal, 10)
        .frame(height: 55)
    }

    private func trackControls(_ track: TrackModel) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                InspectorNumber(title: "Gain", unit: "dB", value: Double(track.gainDb ?? 0),
                                range: -48...12, digits: 1) { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                InspectorNumber(title: "Pan", unit: "%", value: Double(track.pan ?? 0) * 100,
                                range: -100...100, digits: 0) { store.setTrackPan(track.id, pan: Float($0 / 100)) }
                    .help("Negative values pan left. Positive values pan right.")
            }
            HStack(spacing: 6) {
                stateButton("Mute", active: track.mute == true, color: StudioTheme.muteOrange) { store.toggleMute(track.id) }
                stateButton("Solo", active: track.solo == true, color: StudioTheme.soloYellow) { store.toggleSolo(track.id) }
                Spacer(minLength: 2)
                Button {
                    store.rackTargetMaster = false
                    store.revealSidebar(.effects)
                } label: {
                    Label("FX Rack · \(track.rack?.slots.count ?? 0)", systemImage: "slider.horizontal.3")
                        .font(StudioTheme.captionFont)
                        .foregroundStyle(StudioTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Show effects for \(track.name)")
            }
        }
        .padding(12)
    }

    private func stateButton(_ title: String, active: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(StudioTheme.labelFont)
                .frame(width: 46, height: 21)
                .foregroundStyle(active ? Color.black : StudioTheme.textSecondary)
                .background(active ? color : StudioTheme.bgControl, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func selectionControls(_ range: SelectionModel) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                InspectorNumber(title: "In", unit: "s", value: range.t0, range: 0...range.t1, digits: 3) {
                    store.setSelection(t0: $0, t1: range.t1, f0: range.f0, f1: range.f1)
                }
                InspectorNumber(title: "Out", unit: "s", value: range.t1,
                                range: range.t0...max(range.t1, store.snapshot.duration), digits: 3) {
                    store.setSelection(t0: range.t0, t1: $0, f0: range.f0, f1: range.f1)
                }
            }
            if range.hasSpectralRange {
                let ceiling = max(range.f1, (store.selectedTrack?.sampleRate ?? store.snapshot.sampleRate) / 2)
                HStack(spacing: 10) {
                    InspectorNumber(title: "Low", unit: "Hz", value: range.f0, range: 0...range.f1.nextDown, digits: 1) {
                        guard $0 < range.f1 else { return }
                        store.setSelection(t0: range.t0, t1: range.t1, f0: $0, f1: range.f1)
                    }
                    InspectorNumber(title: "High", unit: "Hz", value: range.f1, range: range.f0.nextUp...ceiling, digits: 1) {
                        guard $0 > range.f0 else { return }
                        store.setSelection(t0: range.t0, t1: range.t1, f0: range.f0, f1: $0)
                    }
                }
            }
            HStack(spacing: 6) {
                Button("Zoom") { store.zoomToSelection() }
                    .help("Zoom to Selection (⌘E)")
                Button("Zero Crossings") { store.findZeroCrossings() }
                    .help("Adjust selection edges to zero crossings (Z)")
                Spacer()
                ProIconButton(systemName: "xmark", size: 21, iconSize: 10, helpText: "Clear Selection (Esc)") {
                    store.deselectAll()
                }
            }
            .controlSize(.small)
        }
        .padding(12)
    }
}

private struct InspectorNumber: View {
    let title: String
    let unit: String
    let value: Double
    let range: ClosedRange<Double>
    let digits: Int
    let commit: (Double) -> Void
    @State private var draft = ""
    @FocusState private var editing: Bool

    private var formatted: String {
        value.formatted(.number.precision(.fractionLength(digits)))
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(StudioTheme.captionFont)
            HStack(spacing: 2) {
                TextField(title, text: $draft)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("\(title), \(unit)")
                    .help("Press Return to apply or Escape to cancel")
                    .multilineTextAlignment(.trailing)
                    .font(StudioTheme.valueFont)
                    .monospacedDigit()
                    .focused($editing)
                    .onChange(of: value, initial: true) { _, _ in
                        if !editing { draft = formatted }
                    }
                    .onSubmit {
                        if draft == formatted {
                            editing = false
                            return
                        }
                        if let number = try? Double(draft, format: .number, lenient: false), number.isFinite {
                            commit(min(range.upperBound, max(range.lowerBound, number)))
                        } else {
                            NSSound.beep()
                        }
                        editing = false
                    }
                    .onExitCommand { editing = false }
                    .onChange(of: editing) { _, _ in draft = formatted }
                Text(unit).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.horizontal, 5)
            .frame(height: 23)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(editing ? StudioTheme.auditionBlue : StudioTheme.borderLight))
        }
    }
}

private struct ClipInspector: View {
    let store: StudioStore
    let track: TrackModel
    let clip: ClipModel
    let clips: [ClipModel]

    @State private var stretch = 1.0
    @State private var pitch = 0.0
    @State private var fadeTime = 0.5

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "waveform")
                    .foregroundStyle(StudioTheme.trackColor(track.colorIndex))
                Menu {
                    if clips.count > 1 {
                        Button("Previous Clip") { store.navigateClip(by: -1) }
                            .disabled(clips.first?.id == clip.id)
                        Button("Next Clip") { store.navigateClip(by: 1) }
                            .disabled(clips.last?.id == clip.id)
                        Divider()
                    }
                    ForEach(clips) { item in
                        Button("\(item.name) · \(store.formatTime(item.start))") { store.revealClip(item) }
                    }
                } label: {
                    Text(clip.name.isEmpty ? track.name : clip.name)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .disabled(store.telemetry.hasRecordingTake)
                .help("Select a clip on \(track.name) · ⌥⌘← / ⌥⌘→")
                Button("Select") { store.setSelection(t0: clip.start, t1: clip.end) }
                    .controlSize(.small)
                    .fixedSize()
            }
            Button(clip.loopCell == true ? "Edit Loop…" : "Loop Clip…") { store.activeSheet = .clipLoop }
                .disabled(store.telemetry.hasRecordingTake)
            if let source = clip.sourceName {
                Label(source, systemImage: "doc").font(StudioTheme.captionFont).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(source)
            }
            HStack {
                Button { store.arranging = .position(track, clip) } label: {
                    timeValue("Start", store.formatTime(clip.start))
                }
                .buttonStyle(.plain).help("Enter an exact clip start")
                .disabled(store.telemetry.hasRecordingTake)
                Divider().frame(height: 23)
                timeValue("Duration", store.formatTime(clip.duration, duration: true))
                Menu { ClipArrangementMenu(store: store, track: track, clip: clip) } label: {
                    Image(systemName: "ellipsis.circle")
                }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Clip settings")
            }

            // Keep drags local so the engine receives a single undoable edit.
            LightroomSlider(
                title: "Time stretch", value: $stretch, range: 0.25...4, defaultValue: 1,
                valueFormatter: { String(format: "%.0f%%", $0 * 100) }, step: 0.01
            ) {
                guard store.selectedTrackId == track.id, store.selectedClipId == clip.id else { return }
                if abs(stretch - clip.stretchRatio) > 0.005 {
                    store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: stretch)
                }
                stretch = store.selectedClip?.stretchRatio ?? clip.stretchRatio
            }
            LightroomSlider(
                title: "Pitch shift", value: $pitch, range: -1200...1200, defaultValue: 0,
                accent: StudioTheme.auditionCyan,
                valueFormatter: { String(format: "%+.2f st", $0 / 100) }, step: 1
            ) {
                guard store.selectedTrackId == track.id, store.selectedClipId == clip.id else { return }
                let target = Int(pitch.rounded())
                if target != clip.centShift {
                    store.setClipPitch(trackId: track.id, clipId: clip.id, cents: target)
                }
                pitch = Double(store.selectedClip?.centShift ?? clip.centShift)
            }
            HStack(spacing: 6) {
                let length = min(fadeTime, clip.duration)
                Button("Fade In") {
                    store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: length, curve: 1)
                }
                Button("Fade Out") {
                    store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: length, curve: 1)
                }
                Spacer(minLength: 0)
                Picker("Fade duration", selection: $fadeTime) {
                    ForEach([0.05, 0.1, 0.25, 0.5, 1, 2], id: \.self) { time in
                        Text("\(time.formatted()) s").tag(time)
                    }
                }
                .labelsHidden()
                .frame(width: 70)
                .help("Fade duration · Limited to the length of the clip")
            }
            .controlSize(.small)
            .frame(maxWidth: .infinity)
        }
        .padding(12)
        .onChange(of: clip.stretchRatio, initial: true) { _, value in stretch = value }
        .onChange(of: clip.centShift, initial: true) { _, value in pitch = Double(value) }
    }

    private func timeValue(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(StudioTheme.textMuted).font(StudioTheme.captionFont)
            Text(text).font(StudioTheme.valueFont).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
