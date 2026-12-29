import SwiftUI
import CAudacityEngine

struct LinkedClipMenu: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let clip: ClipModel
    var body: some View {
        let parts = store.selectedParts(track, clip)
        Menu("Linked Editing · \(parts.count) selected") {
            Button("Select Clips Across Tracks") { store.selectColumn(track, clip) }
            Button("Select Only This Clip") {
                store.selectPart(track, clip)
                if (clip.groupId ?? -1) >= 0 { store.suspendGroups = true }
            }
            Toggle("Temporarily Ignore Groups", isOn: $store.suspendGroups)
            Divider()
            Button("Group \(parts.count) Clips") {
                store.arrange(parts, "group")
                store.suspendGroups = false
            }.disabled(parts.count < 2)
            Button("Ungroup") { store.arrange(parts, "ungroup") }
                .disabled(!parts.contains { ($0.clip.groupId ?? -1) >= 0 })
            Button("Duplicate at Playhead") {
                store.arrange(parts, "duplicate", by: store.telemetry.playhead - (parts.map(\.clip.start).min() ?? 0))
            }
            Button("Split at Playhead") { store.arrange(parts, "split", by: store.telemetry.playhead) }
            Divider()
            ForEach(parts.prefix(12)) { part in
                Text("\(part.track.name) · \(part.clip.name)")
            }
            if parts.count > 12 { Text("and \(parts.count - 12) more") }
        }
        Button("Ripple Edit or Close Gap…") {
            store.selectOnlyWaveTrack(track.id)
            store.selectedClipId = clip.id
            store.showingRipple = true
        }
    }
}

struct RippleEditSheet: View {
    @Bindable var store: StudioStore
    @State private var scope: RippleScope = .track
    @State private var markers = true
    @State private var action: RippleAction = .remove
    private var gap: Bool { action == .gap }
    @State private var from = ""
    @State private var to = ""

    private var track: TrackModel? { store.selectedTrack }
    private var lanes: [TrackModel] { track.map { store.rippleTracks(scope: scope, anchor: $0) } ?? [] }
    private var bounds: (Double, Double) {
        let t = store.telemetry.playhead
        if gap, let clips = track?.clips {
            let start = clips.map(\.end).filter { $0 <= t }.max() ?? 0
            let end = clips.map(\.start).filter { $0 > t }.min() ?? start
            return (start,end)
        }
        return (Double(from.replacingOccurrences(of: ",", with: ".")) ?? -1, Double(to.replacingOccurrences(of: ",", with: ".")) ?? -1)
    }
    private var problem: String? {
        let (a,b) = bounds
        if a < 0 || !a.isFinite || !b.isFinite || b <= a || b > 86400 || lanes.isEmpty {
            return gap ? "Place the playhead in a gap before a clip." : "Enter a valid start and end in seconds."
        }
        var changes = false
        for lane in lanes {
            for clip in lane.clips ?? [] where clip.end > a && (action.closesGaps || clip.start < b) {
                if clip.timeLocked == true { return "“\(clip.name)” on \(lane.name) is locked in time. No tracks will move." }
                if gap && clip.start < b { return "The gap contains audio on \(lane.name). Choose another scope." }
                if action != .split || clip.start < a || clip.end > b { changes = true }
            }
        }
        return changes ? nil : "Choose a range that changes audio on the listed tracks."
    }

    var body: some View {
        let (a,b) = bounds
        let impact = TimelineCueImpact(store.snapshot.tracks.flatMap { $0.labels ?? [] }, start: a, end: b)
        VStack(alignment: .leading, spacing: 14) {
            Label("Ripple Edit", systemImage: "arrow.left.and.right").font(.title2.bold())
            Picker("Action", selection: $action) {
                ForEach([RippleAction.remove, .gap, .lift, .split], id: \.self) { Text($0.title).tag($0) }
            }
            if gap {
                Text("Gap · \(store.formatTime(a)) to \(store.formatTime(b))").monospacedDigit()
            } else {
                HStack {
                    Text("From (s)")
                    TextField("Start", text: $from).accessibilityLabel("Start in seconds")
                    Text("To (s)")
                    TextField("End", text: $to).accessibilityLabel("End in seconds")
                }.monospacedDigit()
            }
            Picker("Affect", selection: $scope) {
                ForEach(RippleScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Text("Linked Tracks includes selected tracks and tracks sharing a clip group.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(lanes) { t in
                        let clips = (t.clips ?? []).filter { $0.end > a }
                        let cut = clips.filter { $0.start < b }.count
                        HStack {
                            Text(t.name).lineLimit(1)
                            Spacer()
                            Text("\(cut) intersecting · \(action.closesGaps ? clips.count - cut : 0) shifted")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: min(148, CGFloat(lanes.count * 24 + 4)))
            if action.closesGaps && impact.shifted + impact.removed > 0 {
                Toggle("Retime timeline markers and captions", isOn: $markers)
                if markers {
                    Text("Markers to retime · \(impact.shifted)     Captions to remove · \(impact.removed)")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("Pinned markers stay fixed. Clip notes follow their audio.")
                .font(.callout).foregroundStyle(.secondary)
            if let problem { Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if problem == nil { Text(String(format: "Range %.4f s", b-a)).monospacedDigit() }
                Spacer()
                Button("Cancel") { store.showingRipple = false }.keyboardShortcut(.cancelAction)
                Button(action.button) {
                    if store.applyRanges([AUTimeRange(start: a, end: b)], lanes: lanes.map(\.id),
                                         mode: action.rawValue, moveMarkers: action.closesGaps && markers) { store.showingRipple = false }
                }
                .disabled(problem != nil || store.telemetry.hasRecordingTake).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 465)
        .onAppear {
            let sel = store.snapshot.selection
            from = String(sel.t0); to = String(sel.t1)
            action = sel.hasTimeRange ? .remove : .gap
        }
    }
}
