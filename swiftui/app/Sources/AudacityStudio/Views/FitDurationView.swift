import SwiftUI
import CAudacityEngine
import StemKit

struct BedTiming: Equatable {
    var target = "", tempo = "", intro = "", outro = ""

    func read(source: Double) -> (Double, Double, Double, Double, ClosedRange<Double>)? {
        func number(_ value: String) -> Double? {
            Double(value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        guard let length = number(target), length > 0, length <= 86400, abs(length-source) > 0.00001,
              let bpm = number(tempo), (20...400).contains(bpm),
              let head = number(intro), head >= 0, let tail = number(outro), tail >= 0 else { return nil }
        let a = head + max(0, length-source) + 0.011
        let b = min(length, source) - tail - 0.011
        guard a < b else { return nil }
        return (length, bpm, head, tail, a...b)
    }

    @MainActor
    func suggestions(region: AudioRegion) async throws -> RepairJob.Response {
        let duration = region.source.clip.duration
        guard let (target, bpm, head, tail, _) = read(source: duration) else {
            throw StemFailure("Check the tempo and protected durations.")
        }
        let step = (1...max(1,region.rate / 11000)).last { region.rate % $0 == 0 } ?? 1
        let frames = region.frames / step
        guard frames > 0, frames <= 64_000_000 else { throw StemFailure("Choose a shorter clip or set a join by hand.") }
        var left = [Float](repeating: 0, count: frames)
        var right = region.channels == 2 ? left : []
        var power = 0.0
        try await region.readBlocks(frames: frames * step, includingEnvelope: true) { first, l, r in
            for i in l.indices {
                let k = (first+i) / step
                left[k] += l[i] / Float(step)
                if !right.isEmpty {
                    right[k] += r[i] / Float(step)
                    power += Double(l[i] * l[i]) - Double(r[i] * r[i])
                }
            }
        }
        let job = RepairJob(action: "fit", frames: frames, rate: region.rate / step, channels: 1,
                            bpm: bpm, target: target, duration: duration, intro: head, outro: tail)
        return try await Task.detached(priority: .userInitiated) { [samples = power < 0 ? right : left] in
            var pcm = samples
            return try job.run(&pcm)
        }.value
    }
}

struct FitDurationView: View {
    let store: StudioStore
    @State private var settings = BedTiming()
    @State private var seam = ""
    @State private var message = ""
    @State private var included = Set<Int64>()
    @State private var suggestions = [RepairJob.Join]()
    @State private var analysis: Task<Void, Never>?
    @State private var preview = false

    private var aligned: [TimelinePart] {
        guard let source = store.selectedClip else { return [] }
        let tolerance = 0.5 / max(8000, store.snapshot.sampleRate)
        return store.timelineParts.filter {
            abs($0.clip.start-source.start) <= tolerance && abs($0.clip.end-source.end) <= tolerance
        }
    }
    private var join: Double { Double(seam.replacingOccurrences(of: ",", with: ".")) ?? -1 }
    private func seconds(_ value: Double) -> String { String(format: "%.7f", value) }
    private func stop() {
        if preview { _ = au_transport_stop(); preview = false }
    }
    private func reset(_ duration: Double) {
        stop()
        analysis?.cancel()
        analysis = nil
        suggestions = []
        message = ""
        guard let (_,_,_,_,bounds) = settings.read(source: duration) else { seam = ""; return }
        seam = seconds((bounds.lowerBound+bounds.upperBound)/2)
    }
    private func analyze(_ t: TrackModel, _ c: ClipModel) {
        stop()
        guard let region = AudioRegion(track: t,clip: c,projectRate: store.snapshot.sampleRate,from: c.start,to: c.end) else {
            message = "Couldn’t read this clip. Choose your join by ear."
            return
        }
        message = ""
        analysis = Task {
            defer { if !Task.isCancelled { analysis = nil } }
            do {
                let result = try await settings.suggestions(region: region)
                try Task.checkCancellation()
                suggestions = result.joins ?? []
                if let first = suggestions.first, result.inTime == true, first.score >= 0.72 {
                    seam = seconds(first.seam)
                } else {
                    message = "No strong on-beat match. Choose a join by ear."
                }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
    private func apply(_ duration: Double, listen: Bool) {
        stop()
        let refs = aligned.filter { included.contains($0.track.id) }.map { AUClipRef(track_id: $0.track.id, clip_id: $0.clip.id) }
        let ok = au_fit_bed(refs, Int32(refs.count), duration, join, listen)
        if !ok {
            store.reportLastErrorIf(false, successMsg: "")
            message = store.errorMessage ?? "Couldn’t join the chosen clips. Check alignment and locks."
        } else if listen {
            preview = true
        } else {
            store.additionalClips.removeAll()
            store.refreshSnapshot(invalidateWaveforms: true)
            store.statusMessage = "Fit to duration · Seam marked · Undo restores all stems"
            store.activeSheet = nil
        }
    }
    private func field(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: text).monospacedDigit().labelsHidden()
        }.frame(maxWidth: .infinity)
    }
    @ViewBuilder private func controls(_ t: TrackModel, _ c: ClipModel) -> some View {
        if let (target, bpm, _, _, bounds) = settings.read(source: c.duration) {
            let skip = c.duration-target
            let valid = bounds.contains(join)
            HStack {
                Button("Suggest Joins") { analyze(t,c) }.disabled(analysis != nil)
                if analysis != nil { ProgressView().controlSize(.small) }
                Spacer()
                Text((skip > 0 ? "Skip " : "Repeat ") + store.formatTime(abs(skip),duration: true)).monospacedDigit()
            }
            if abs(skip-(skip*bpm/60).rounded()*60/bpm) >= 0.004 {
                Text("The edit spans a fractional beat. Listen before applying.").foregroundStyle(.orange)
            }
            ForEach(suggestions, id: \.seam) { item in
                HStack {
                    Button { seam = seconds(item.seam) } label: {
                        Label(store.formatTime(item.seam,duration: true) + " · \(Int((item.score*100).rounded()))% match",
                              systemImage: abs(item.seam-join)<1e-6 ? "checkmark.circle.fill" : "circle")
                    }.buttonStyle(.plain)
                    Spacer()
                    Button("Reject") {
                        if abs(item.seam-join)<1e-6 { seam = "" }
                        suggestions.removeAll { $0.seam == item.seam }
                    }.controlSize(.small)
                }
            }
            HStack {
                Text("Join at")
                Slider(value: Binding(get: { valid ? join : bounds.lowerBound },
                                      set: { seam = seconds($0) }), in: bounds)
                TextField("Seconds", text: $seam).monospacedDigit().frame(width: 108)
            }
            if valid {
                Text("Join \(store.formatTime(join,duration: true)) to \(store.formatTime(join+skip,duration: true)) · 20 ms crossfade").foregroundStyle(.secondary)
            } else { Text("Set the join inside the unprotected section.").foregroundStyle(.orange) }
            if !message.isEmpty { Text(message).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
            HStack {
                Button("Preview Join") { apply(target, listen: true) }.disabled(!valid || analysis != nil)
                Button("Stop") { stop() }.disabled(!preview)
                Spacer()
                Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Fit to Duration") { apply(target, listen:false) }.keyboardShortcut(.defaultAction).disabled(!valid || analysis != nil)
            }
        } else {
            Text("Set a different duration, a tempo of 20 to 400 BPM and leave room to join the clips between the protected sections.").foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Fit to Duration",systemImage: "music.note.list").font(.title2.bold())
            if let t = store.selectedTrack, let c = store.selectedClip {
                Text(t.name + " · " + store.formatTime(c.duration,duration:true)).foregroundStyle(.secondary).lineLimit(1)
                HStack {
                    field("Length (s)", $settings.target)
                    field("Tempo (BPM)", $settings.tempo)
                    field("Keep intro (s)", $settings.intro)
                    field("Keep end (s)", $settings.outro)
                }
                if aligned.count > 1 {
                    Text("Edit aligned stems together").font(.headline)
                    ScrollView {
                        VStack(alignment:.leading) {
                            ForEach(aligned) { item in
                                let id = item.track.id
                                Toggle("\(item.track.index+1) · \(item.track.name)", isOn: Binding(get: { included.contains(id) },set:{ enabled in
                                    stop()
                                    if enabled { included.insert(id) } else { included.remove(id) }
                                })).disabled(id == t.id).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                            }
                        }
                    }.frame(height: min(100,CGFloat(aligned.count)*23))
                }
                Divider()
                controls(t,c)
                    .onChange(of: settings) { _,_ in reset(c.duration) }
                    .onChange(of: seam) { _,_ in stop() }
                    .onAppear {
                        let protect = c.duration > 4 ? "0.5" : "0.05"
                        let selected = store.linkedClipIDs
                        included = Set(aligned.filter { $0.track.id == t.id || selected.contains(ClipAddress($0.track, $0.clip)) }.map(\.track.id))
                        settings = BedTiming(target: String(format:"%.3f",c.duration*0.75),tempo: String(store.snapshot.tempo),intro:protect,outro:protect)
                    }
            } else {
                Button("Close") { store.activeSheet = nil }
            }
        }.padding(22).frame(width: 520)
        .onDisappear { analysis?.cancel(); stop() }
    }
}
