import SwiftUI
import CAudacityEngine
import StemKit

struct WaveMatch: Sendable {
    let offset, confidence: Double
    let inverted: Bool
    var anchor: Double = 0
    static func find(_ a: [Float], _ rateA: Int, _ b: [Float], _ rateB: Int) throws -> Self {
        var result = AUAlignment()
        guard au_match_audio(a,Int32(a.count),Int32(rateA),b,Int32(b.count),Int32(rateB),&result) else {
            throw StemFailure("Use two clips at least 0.2 seconds long.")
        }
        return Self(offset:result.offset, confidence:result.confidence, inverted:result.inverted, anchor:result.anchor)
    }
    static func matchChannels(_ a: [[Float]], _ rateA: Int, _ b: [[Float]], _ rateB: Int) throws -> Self {
        var matches = [Self]()
        for x in a {
            for y in b {
                try Task.checkCancellation()
                matches.append(try find(x,rateA,y,rateB))
            }
        }
        guard let best = matches.max(by:{ $0.confidence < $1.confidence }) else {
            throw StemFailure("Choose clips that contain audio.")
        }
        guard !matches.contains(where:{
            $0.confidence >= max(0.5,best.confidence - 0.08) && abs(best.offset - $0.offset) > 0.002
        }) else {
            throw StemFailure("The channels suggest different offsets. Choose recordings with one shared event.")
        }
        return best
    }
    static func windows(_ length: Double) -> [(Double,Double)] {
        guard length >= 5 else { return [(0,length)] }
        let span = min(18, length / 2), middle = min(18,length)
        return [(0,span),(length-span,span),((length-middle)/2,middle)]
    }
    static func assess(_ readings: [Self]) -> (match: Self?, warning: String) {
        let valid = readings.filter { $0.confidence >= 0.32 }
        guard let best = valid.max(by:{ $0.confidence < $1.confidence }) else { return (nil,"No reliable match. Check that the clips share audio and have overlapping content.") }
        let offsets = valid.map(\.offset)
        if let lo = offsets.min(), let hi = offsets.max(), hi-lo > 0.002 {
            return (nil,String(format:"Possible clock drift · Passages differ by %.2f ms. No audio moved.",(hi-lo)*1000))
        }
        let note = valid.count < readings.count ? "Only one passage matched. Check the preview." : ""
        return (best,note)
    }
}

struct WaveSyncView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var reference: ClipAddress?
    @State private var moving: ClipAddress?
    @State private var result: WaveMatch?
    @State private var warning = ""
    @State private var task: Task<Void,Never>?
    @State private var playing = false

    private var fixed: TimelinePart? { store.timelineParts.first { $0.id == reference } }
    private var subject: TimelinePart? { store.timelineParts.first { $0.id == moving } }
    private var destination: Double? {
        guard let result,let fixed,let subject else { return nil }
        let rate = max(1,subject.track.sampleRate ?? store.snapshot.sampleRate)
        return ((fixed.clip.start+result.offset)*rate).rounded()/rate
    }
    private var problem: String? {
        guard let subject, let position = destination else { return nil }
        if store.selectedParts(subject.track,subject.clip).count>1 {
            return "Temporarily ignore groups or select one clip before syncing."
        }
        if position < 0 { return "This move would start before zero. Move both clips later or reverse the reference." }
        return store.positionProblem(subject.track,subject.clip,position)
    }
    private func samples(_ part: TimelinePart, _ from: Double, _ length: Double) async throws -> ([[Float]],Int) {
        let start = part.clip.start + from
        guard let region = AudioRegion(track:part.track,clip:part.clip,projectRate:store.snapshot.sampleRate,
                                       from:start,to:min(part.clip.end,start+length)) else {
            throw StemFailure("Couldn’t read both clips.")
        }
        var left = [Float](), right = [Float]()
        try await region.readBlocks(frames:region.frames, includingEnvelope:false) { _,l,r in
            left.append(contentsOf:l)
            if region.channels==2 { right.append(contentsOf:r) }
        }
        return (right.isEmpty ? [left] : [left,right],region.rate)
    }
    private func run() {
        guard let fixed, let subject else { return }
        reset()
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let duration = min(fixed.clip.duration,subject.clip.duration)
                var readings = [WaveMatch]()
                for (start,span) in WaveMatch.windows(duration) {
                    if readings.count == 2 && readings.contains(where:{ $0.confidence >= 0.32 }) { break }
                    let a = try await samples(fixed, start, span)
                    let b = try await samples(subject, start, span)
                    let search = Task.detached(priority:.userInitiated) {
                        try WaveMatch.matchChannels(a.0,a.1,b.0,b.1)
                    }
                    var match = try await withTaskCancellationHandler {
                        try await search.value
                    } onCancel: { search.cancel() }
                    try Task.checkCancellation()
                    match.anchor += start
                    readings.append(match)
                }
                (result,warning) = WaveMatch.assess(readings)
            } catch is CancellationError {} catch { warning = error.localizedDescription }
        }
    }
    private func reset() {
        if playing { _ = au_transport_stop(); playing = false }
        result = nil
        warning = ""
    }
    private func chooser(_ name: String,_ selection: Binding<ClipAddress?>) -> some View {
        Picker(name,selection:selection) {
            ForEach(store.timelineParts) { piece in
                Text(piece.track.name + " · " + piece.clip.name + " · " + store.formatTime(piece.clip.start))
                    .lineLimit(1).tag(Optional(piece.id))
            }
        }.disabled(task != nil).onChange(of:selection.wrappedValue) { _,_ in reset() }
    }
    private func preview() {
        guard let subject, let fixed, let destination else { return }
        if playing { _ = au_transport_stop(); playing = false; return }
        let from = max(fixed.clip.start,destination,fixed.clip.start + (result?.anchor ?? 0) - 2)
        let to = min(from+10,fixed.clip.end,destination+subject.clip.duration)
        playing = au_preview_clip_position(subject.track.id,subject.clip.id,destination,from,to,
                                           fixed.track.id,fixed.clip.id)
        if !playing { warning = String(cString:au_engine_last_error()) }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text("Sync by Waveform").font(.title2.bold())
            Text("Choose two recordings of the same event. Studio checks their timing and proposes one move. Pitch and speed stay unchanged.")
                .foregroundStyle(.secondary)
            chooser("Keep fixed",$reference)
            chooser("Move",$moving)
            HStack {
                Button("Find Offset",action:run).disabled(task != nil || fixed == nil || subject == nil || reference?.track == moving?.track)
                if task != nil { ProgressView().controlSize(.small); Text("Checking shared audio…") }
                if let result, let subject, let destination {
                    Text(String(format:"%+.3f ms · %.0f%% confidence",(destination-subject.clip.start)*1000,100*result.confidence))
                        .monospacedDigit()
                    if result.inverted { Text("Opposite polarity").foregroundStyle(.orange) }
                }
            }
            if reference?.track == moving?.track { Text("Choose clips on different tracks.").foregroundStyle(.orange) }
            if let problem { Text(problem).foregroundStyle(.orange) }
            if !warning.isEmpty { Text(warning).foregroundStyle(.secondary) }
            HStack {
                Button(playing ? "Stop" : "Preview Move",action:preview).disabled(result == nil || problem != nil)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Align Clip") {
                    if let subject, let destination {
                        if playing { _ = au_transport_stop(); playing = false }
                        store.placeClip(subject.track, subject.clip, at:destination)
                        dismiss()
                    }
                }.buttonStyle(.borderedProminent).disabled(result == nil || problem != nil)
            }
        }
        .padding(22).frame(width:580)
        .onAppear {
            if store.telemetry.playing { store.stopTransport() }
            moving = (store.timelineParts.first { $0.id.clip == store.selectedClipId && $0.track.id == store.selectedTrackId }
                      ?? store.timelineParts.first { $0.track.id == store.selectedTrackId } ?? store.timelineParts.last)?.id
            reference = store.timelineParts.first { $0.track.id != moving?.track }?.id
        }
        .onChange(of:store.telemetry.playing) { _,active in if !active { playing = false } }
        .onDisappear { task?.cancel(); reset() }
    }
}
