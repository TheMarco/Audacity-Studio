import SwiftUI
import CAudacityEngine

extension StudioStore {
    func toggleFreeze(_ track: TrackModel) {
        guard !telemetry.hasRecordingTake else { return }
        selectOnlyWaveTrack(track.id)
        if track.frozenUntil == nil {
            activeSheet = .freezeTrack
        } else {
            let ok = au_track_freeze(track.id,-1)
            reportLastErrorIf(ok,successMsg:"Unfroze \(track.name)")
            if ok { refreshSnapshot() }
        }
    }
}

struct FreezeTrackView: View {
    let store: StudioStore
    @State private var tail = "6"
    @State private var fraction = 0.0
    @State private var operation: Task<Void,Never>?
    @State private var error = ""

    private var seconds: Double? {
        guard let n = Double(tail.replacingOccurrences(of:",",with:".")), (0...120).contains(n) else { return nil }
        return n
    }
    private func freeze(_ track: TrackModel, tail: Double) async {
        defer { operation = nil }
        guard let job = au_freeze_begin(track.id,tail) else {
            error = String(cString:au_engine_last_error())
            return
        }
        defer { au_freeze_dispose(job) }
        while !Task.isCancelled {
            let next = au_freeze_step(job)
            if next<0 {
                error = String(cString:au_engine_last_error())
                return
            }
            fraction = next
            if next>=1 {
                store.refreshSnapshot()
                store.statusMessage = "Froze \(track.name) · Volume and pan stay live"
                store.activeSheet = nil
                return
            }
            // Keep processor calls on the host thread but yield between
            // blocks for progress, cancellation and window events.
            await Task.yield()
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Label("Freeze Track",systemImage:"snowflake").font(.title2.bold())
            if let t = store.selectedTrack {
                Text(t.name).font(.headline).lineLimit(1)
                Text("Cache this track with its clip and track effects. Volume, pan and master effects stay live. Editing the source or changing its effects unfreezes it.")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                HStack {
                    Text("Extra tail")
                    TextField("Seconds",text:$tail).monospacedDigit().frame(width:80).disabled(operation != nil)
                    Text("seconds")
                    Spacer()
                    if let n = seconds, let clips = t.clips {
                        let duration = (clips.map(\.end).max() ?? 0) - (clips.map(\.start).min() ?? 0)
                        let size = (duration+n) * Double(t.channels ?? 2) * store.snapshot.sampleRate * 4
                        Text(String(format:"About %.1f MB",size/1048576)).foregroundStyle(.secondary)
                    }
                }
                Text("Keep a reverb or delay tail in full exports and playback. Audible tails stay after unfreezing. Use 0 to stop at the last clip.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if !error.isEmpty { Text(error).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
                if operation != nil { ProgressView(value:fraction) }
            }
            HStack {
                Button("Set Tail Only") {
                    guard let t = store.selectedTrack, let n = seconds else { return }
                    if au_track_set_tail(t.id,n) {
                        store.refreshSnapshot()
                        store.statusMessage = n == 0 ? "Cleared effect tail" : "Updated playback and export tail"
                        store.activeSheet = nil
                    } else { error = String(cString: au_engine_last_error()) }
                }.disabled(seconds == nil || store.selectedTrack == nil || operation != nil)
                Spacer()
                Button("Cancel") { operation?.cancel(); store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Freeze") {
                    guard let t = store.selectedTrack, let n = seconds else { return }
                    error = ""
                    fraction = 0
                    operation = Task { await freeze(t,tail:n) }
                }.disabled(seconds == nil || store.selectedTrack == nil || operation != nil).keyboardShortcut(.defaultAction)
            }
        }.frame(width:416).padding(22)
        .onAppear {
            if let seconds = store.selectedTrack?.extraTail { tail = String(seconds) }
        }
        .onDisappear { operation?.cancel() }
    }
}
