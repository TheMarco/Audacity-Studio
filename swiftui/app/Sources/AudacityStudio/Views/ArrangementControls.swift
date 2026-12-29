import SwiftUI

struct ArrangementDialog: View {
    @Bindable var store: StudioStore
    let action: ArrangementSheet
    @State private var entry = ""
    @State private var left: Int64 = -1
    @State private var right: Int64 = -1
    @State private var keep = true
    @FocusState private var focused: Bool

    private var mono: [TrackModel] { store.snapshot.tracks.filter { $0.isWave && $0.channels == 1 } }
    private var number: Double { Double(entry.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")) ?? .nan }
    private var problem: String? {
        switch action {
        case .stereo:
            if mono.count < 2 { return "This operation needs two mono tracks." }
            if left == right || !mono.contains(where: { $0.id == left }) || !mono.contains(where: { $0.id == right }) {
                return "Choose a different source for each channel."
            }
            return nil
        case .rename:
            return entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a clip name." : nil
        case .position(let track, let clip): return store.positionProblem(track, clip, number)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            switch action {
            case .rename(_, let clip):
                Label("Rename Clip", systemImage: "pencil").font(.title2.bold())
                TextField("Clip name", text: $entry).focused($focused)
                    .onAppear { entry = clip.name; focused = true }
                Text("The original filename will stay the same.").foregroundStyle(.secondary)
            case .position(_, let clip):
                Label("Move Clip", systemImage: "arrow.left.and.right").font(.title2.bold())
                TextField("Start in seconds", text: $entry).focused($focused)
                    .onAppear { entry = String(format: "%.9f", clip.start); focused = true }
                Text("Start time in seconds · rounded to the nearest sample").foregroundStyle(.secondary)
            case .stereo(let track):
                Label("Make Stereo Pair", systemImage: "waveform").font(.title2.bold())
                Text("Studio renders gain and effects into the new stereo track. Each channel keeps its timeline position.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    VStack(alignment: .leading) {
                        source("Left", $left)
                        source("Right", $right)
                    }
                    Button { (left, right) = (right, left) } label: { Image(systemName: "arrow.up.arrow.down") }
                        .help("Swap left and right channels")
                }
                .onAppear {
                    left = track.id
                    right = mono.first { $0.index > track.index }?.id ?? mono.first { $0.id != track.id }?.id ?? -1
                }
                Toggle("Keep original tracks muted", isOn: $keep)
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { store.arranging = nil }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    guard problem == nil, !store.telemetry.hasRecordingTake else { return }
                    switch action {
                    case .rename(let t, let c): store.renameClip(t, c, to: entry)
                    case .position(let t, let c): store.placeClip(t, c, at: number)
                    case .stereo: store.pairStereo(left: left, right: right, keep: keep)
                    }
                    store.arranging = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil || store.telemetry.hasRecordingTake)
            }
        }
        .padding(22).frame(width: 424)
    }

    private func source(_ label: String, _ id: Binding<Int64>) -> some View {
        Picker(label, selection: id) {
            if id.wrappedValue == -1 { Text("Choose a mono track").tag(Int64(-1)) }
            ForEach(mono) { t in Text("\(t.index + 1) · \(t.name)").tag(t.id) }
        }
    }
}

struct TrackOrderControls: View {
    let store: StudioStore
    let track: TrackModel

    var body: some View {
        let index = store.snapshot.tracks.firstIndex { $0.id == track.id } ?? -1
        Button("Move Track Up") { store.reorderTrack(track.id, to: index - 1) }
            .disabled(index < 1 || store.telemetry.hasRecordingTake)
        Button("Move Track Down") { store.reorderTrack(track.id, to: index + 1) }
            .disabled(index < 0 || index + 1 >= store.snapshot.tracks.count || store.telemetry.hasRecordingTake)
    }
}

struct TrackDropTarget: ViewModifier {
    let store: StudioStore
    let track: TrackModel
    @State private var targeted = false
    func body(content: Content) -> some View {
        content.overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.actionBlue, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            guard !store.telemetry.hasRecordingTake, let item = items.first,
                  item.hasPrefix(store.trackDragPrefix), let id = Int64(item.dropFirst(store.trackDragPrefix.count)),
                  let index = store.snapshot.tracks.firstIndex(where: { $0.id == track.id }), track.id != id else { return false }
            store.reorderTrack(id, to: index)
            return true
        } isTargeted: { targeted = $0 }
    }
}

struct ClipArrangementMenu: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let clip: ClipModel
    var body: some View {
        Group {
            LinkedClipMenu(store: store, track: track, clip: clip)
            Button("Rename Clip…") { store.arranging = .rename(track, clip) }
            Menu("Clip Color") {
                Button { store.setClipColor(track, clip, to: -1) } label: {
                    Label("Use Track Color", systemImage: clip.inheritsTrackColor == true ? "checkmark" : "arrow.uturn.backward")
                }
                Divider()
                ForEach(StudioTheme.trackColorNames.indices, id: \.self) { i in
                    Button { store.setClipColor(track, clip, to: i) } label: {
                        Label(StudioTheme.trackColorNames[i], systemImage: clip.colorIndex == i && clip.inheritsTrackColor == false ? "checkmark.circle.fill" : "circle.fill")
                            .foregroundStyle(StudioTheme.trackColor(i))
                    }
                }
            }
            Button(clip.muted == true ? "Unmute Clip" : "Mute Clip") {
                store.setClipFlags(track, clip, mute: clip.muted != true)
            }
            Button(clip.timeLocked == true ? "Unlock in Time" : "Lock in Time") {
                store.setClipFlags(track, clip, lock: clip.timeLocked != true)
            }
            Button("Move to Time…") { store.arranging = .position(track, clip) }
                .disabled(clip.timeLocked == true)
            Menu("Nudge Clip") {
                Button("Earlier") { store.nudge(track, clip, by: -1) }
                Button("Later") { store.nudge(track, clip, by: 1) }
                Divider()
                Picker("Step", selection: $store.nudgeUnit) {
                    ForEach(ClipStep.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            .disabled(clip.timeLocked == true)
        }
        .disabled(store.telemetry.hasRecordingTake)
    }
}

struct ClearSoloButton: View {
    let store: StudioStore
    var body: some View {
        if store.monitorMono || store.monitorDim {
            Button([store.monitorMono ? "MONO" : nil, store.monitorDim ? "DIM" : nil].compactMap { $0 }.joined(separator: " · ")) {
                store.monitorMono = false
                store.monitorDim = false
            }
            .font(StudioTheme.badgeFont).buttonStyle(.plain).foregroundStyle(StudioTheme.soloYellow)
            .help("Reset monitor output")
        }
        let count = store.soloedTracks.count
        if count > 0 {
            Button { store.setSoloTracks([]) } label: {
                HStack(spacing: 4) {
                    Text("S \(count)").font(StudioTheme.labelFont.bold())
                    Image(systemName: "xmark").font(.caption.bold())
                }
                .foregroundStyle(.black).padding(.horizontal, 7).frame(height: 22)
                .background(StudioTheme.soloYellow, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain).help("Clear all solos · Option-click Solo to isolate a track")
            .accessibilityLabel("Clear \(count) solo tracks").disabled(store.telemetry.hasRecordingTake)
        }
    }
}


struct SoloControl: View {
    let store: StudioStore
    let track: TrackModel
    @State private var hold: Task<Void, Never>?
    @State private var consumed = false

    private func release() {
        hold?.cancel()
        hold = nil
        if store.listenTrack == track.id { store.listenTrack = nil }
    }

    var body: some View {
        let active = store.listenTrack.map { $0 == track.id } ?? (track.solo == true)
        Text("S")
            .font(StudioTheme.badgeFont.bold()).frame(width: 23, height: 20)
            .foregroundStyle(active ? Color.black.opacity(0.88) : StudioTheme.textSecondary)
            .background(active ? StudioTheme.soloYellow : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                guard hold == nil else { return }
                consumed = false
                hold = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    consumed = true
                    store.listenTrack = track.id
                }
            }.onEnded { value in
                let tap = hold != nil && !consumed && CGRect(x: 0, y: 0, width: 23, height: 20).contains(value.location)
                release()
                if tap { store.toggleSolo(track.id) }
            })
            .onDisappear { release() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in release() }
            .help("Solo · Option-click for exclusive solo · Hold to listen temporarily")
            .accessibilityLabel("Solo · \(track.name)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityAction { store.toggleSolo(track.id) }
            .accessibilityAction(named: "Solo exclusively") { store.setSoloTracks([track.id]) }
    }
}

struct MonitorSwitches: View {
    @Bindable var store: StudioStore
    var body: some View {
        HStack(spacing: 4) {
            Toggle("Mono", isOn: $store.monitorMono)
            Toggle("Dim", isOn: $store.monitorDim)
            Button { store.monitorMono = false; store.monitorDim = false } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .accessibilityLabel("Reset monitoring")
            .disabled(!store.monitorDim && !store.monitorMono)
        }
        .toggleStyle(.button).controlSize(.small).font(StudioTheme.labelFont)
        .help("Monitor only · Fold to mono or lower playback by 20 dB. Recording, meters and export stay unchanged.")
    }
}
