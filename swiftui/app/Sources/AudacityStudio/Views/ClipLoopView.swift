import SwiftUI
import CAudacityEngine

extension TrackModel {
    func loopCells(containing clip: ClipModel) -> [ClipModel] {
        guard clip.loopCell == true else { return [clip] }
        return (clips ?? []).filter { $0.groupId == clip.groupId && $0.loopCell == true }
            .sorted { $0.start < $1.start }
    }
}

extension StudioStore {
    @discardableResult
    func setClipLoop(_ track: TrackModel, _ clip: ClipModel, duration: Double, convert: Bool = false) -> Bool {
        guard !telemetry.hasRecordingTake else { return false }
        let first = track.loopCells(containing: clip).first ?? clip
        let ok = au_clip_loop(track.id, clip.id, duration, convert)
        reportLastErrorIf(ok, successMsg: convert ? "Converted loop to clips" : "Drag the last edge to resize the loop")
        if ok {
            additionalClips.removeAll()
            selectedClipId = first.id
            refreshSnapshot(invalidateWaveforms: true)
        }
        return ok
    }
}

struct ClipLoopView: View {
    let store: StudioStore
    @State private var cycles = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Loop Clip", systemImage: "repeat").font(.headline)
            if let t = store.selectedTrack, let c = store.selectedClip {
                let cells = t.loopCells(containing: c)
                let source = cells.first ?? c
                let n = Double(cycles.replacingOccurrences(of: ",", with: ".")) ?? 0
                let valid = n.isFinite && (1...4096).contains(n)
                Text(c.name.isEmpty ? t.name : c.name).lineLimit(1).foregroundStyle(.secondary)
                HStack {
                    Text("Total repetitions")
                    TextField("3.75", text: $cycles).frame(width: 85)
                    if valid { Text(store.formatTime(n * source.duration, duration: true)).monospacedDigit() }
                }
                Text("Includes the first pass. Use a fraction for a partial ending or drag the last edge on the timeline. Speed and pitch stay the same.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                HStack {
                    if c.loopCell == true {
                        Button("Convert to Clips") {
                            if store.setClipLoop(t,c,duration: 0,convert: true) { store.activeSheet = nil }
                            else { error = store.errorMessage ?? "Could not convert loop." }
                        }
                    }
                    Spacer()
                    Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                    Button(c.loopCell == true ? "Resize Loop" : "Loop Clip") {
                        if store.setClipLoop(t,c,duration: n * source.duration) { store.activeSheet = nil }
                        else { error = store.errorMessage ?? "Could not set loop." }
                    }.keyboardShortcut(.defaultAction).disabled(!valid)
                }
                .onAppear {
                    cycles = c.loopCell == true ? String(((cells.last ?? c).end - source.start) / max(1e-12,source.duration)) : "2"
                }
            } else {
                Button("Close") { store.activeSheet = nil }
            }
        }.padding(22).frame(width: 432)
    }
}
