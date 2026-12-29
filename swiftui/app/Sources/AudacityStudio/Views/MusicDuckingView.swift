import SwiftUI
import CAudacityEngine

struct DuckSettings: Codable {
    struct Dip: Codable {
        var start, end: Double
        var enabled = true
        var shift = 0.0
        var adjustment = 0.0
    }
    var voices = [String]()
    var voiceKeys: [String]?
    // A scan is bound to this session. The engine replaces these IDs with
    // persistent keys only when the user commits the generated curve.
    var sourceIds: [Int64]?

    func includes(key: String?, name: String) -> Bool {
        if let voiceKeys { return key.map(voiceKeys.contains) ?? false }
        return voices.contains(name)
    }
    var threshold = -42.0
    var reduction = 12.0
    var attack = 0.15
    var hold = 0.18
    var release = 0.4
    var dips = [Dip]()

    mutating func detect(_ reading: SpeechReading) {
        dips = reading.activity(threshold: threshold, bridge: 0.15).map { Dip(start: $0.lowerBound, end: $0.upperBound) }
    }

    // Overlapping release and attack ramps form one continuous dip. Return
    // directly to the manual envelope between separate speech passages.
    var points: [AUGainPoint] {
        var values = [AUGainPoint]()
        func add(_ x: Double, _ y: Double) {
            let t = min(86400,max(0,x))
            if let last = values.last, last.time >= t {
                values[values.count-1].value = y
            } else { values.append(AUGainPoint(time:t,value:y)) }
        }
        var until = -1.0
        for d in dips.filter(\.enabled).sorted(by: { $0.start+$0.shift < $1.start+$1.shift }) {
            let start = max(0,d.start+d.shift)
            let end = max(start+0.01,d.end+d.shift+hold)
            let gain = pow(10,-max(0,min(48,reduction+d.adjustment))/20)
            if until < 0 || start-attack > until+release {
                if until >= 0 { add(until+release,1) }
                add(start-attack,1)
            }
            add(start,gain)
            until = max(until,end)
            add(until,gain)
        }
        if until >= 0 { add(until+release,1) }
        return values
    }
}

struct MusicDuckingView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var bed: Int64 = -1
    @State private var sources = Set<Int64>()
    @State private var plan = DuckSettings()
    @State private var task: Task<Void,Never>?
    @State private var message = ""
    @State private var stale = false
    @State private var playing = false
    @State private var progress = 0.0
    private var tracks: [TrackModel] { store.snapshot.tracks.filter(\.isWave) }
    private var music: TrackModel? { tracks.first { $0.id == bed } }
    private var voices: [TrackModel] { tracks.filter { $0.id != bed && sources.contains($0.id) } }

    private func stop() {
        if playing { _ = au_transport_stop(); playing = false }
    }
    private func restore() {
        stop()
        let data = music?.duckSettings?.data(using:.utf8)
        let saved = data.flatMap { try? JSONDecoder().decode(DuckSettings.self, from:$0) }
        plan = saved ?? DuckSettings()
        sources = Set(tracks.filter { $0.id != bed && (saved == nil || plan.includes(key:$0.voiceKey,name:$0.name)) }.map(\.id))
        stale = false
        message = saved == nil ? "Choose the speech tracks, then find dips." :
            "Refresh after timing edits. This replaces generated dips only."
        if let keys = plan.voiceKeys, sources.count != keys.count {
            message = "A saved speech track is missing. Pick its replacement before refreshing."
        }
    }
    private func scan() {
        stop()
        let list = voices
        progress = 0
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let audio = try await SpeechReading.analyze(list, rate:store.snapshot.sampleRate) { progress = $0 }
                try Task.checkCancellation()
                plan.voices = list.map(\.name)
                plan.voiceKeys = nil
                plan.sourceIds = list.map(\.id)
                plan.detect(audio)
                stale = false
                message = plan.dips.isEmpty ? "No speech above threshold." : "Fine-tune or skip any dip before applying."
            } catch is CancellationError { message = "Scan cancelled." }
            catch { message = error.localizedDescription }
        }
    }

    private func perform(_ event: DuckSettings.Dip? = nil, remove: Bool = false) {
        stop()
        let start = event.map { max(0,$0.start+$0.shift-plan.attack-0.7) } ?? 0
        let end = event.map { min(start+15,$0.end+$0.shift+plan.hold+plan.release+1) } ?? 0
        let points = remove ? [] : plan.points
        guard remove || (!points.isEmpty && points.count <= 100000),
              let json = try? JSONEncoder().encode(plan) else {
            message = "Include at least one dip or remove ducking."
            return
        }
        let ok = au_track_duck(bed, points, Int32(points.count), String(decoding: json, as: UTF8.self),start,end)
        if !ok { message = String(cString: au_engine_last_error()); return }
        if event != nil { playing = true; message = "Previewing the mix" }
        else { store.refreshSnapshot(invalidateWaveforms:true); dismiss() }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ span: ClosedRange<Double>,
                        _ step: Double, _ suffix: String) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(String(format:"%.0f ",value.wrappedValue * (suffix == "ms" ? 1000 : 1)) + suffix)
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value:value,in:span,step:step).accessibilityLabel(name)
        }.font(.caption)
    }

    private func dip(_ item: Binding<DuckSettings.Dip>) -> some View {
        let value = item.wrappedValue
        return HStack(spacing:12) {
            Toggle("Include",isOn:item.enabled).labelsHidden()
            VStack(alignment:.leading) {
                Text(store.formatTime(max(0,value.start+value.shift))).monospacedDigit()
                Text(String(format:"%.2f s",value.end-value.start)).foregroundStyle(.secondary)
            }.font(.caption)
            slider("Timing",item.shift,-0.5...0.5,0.01,"ms").frame(width:125)
            slider("Extra dip",item.adjustment,-12...12,0.5,"dB").frame(width:110)
            Button("Listen") { perform(value) }.disabled(stale)
        }.padding(8).background(Color.white.opacity(0.05),in:RoundedRectangle(cornerRadius:6))
    }

    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Text("Duck Music Under Speech").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Music dips are separate from the clip’s volume and fades. Edit them here or refresh them after moving speech.")
                .foregroundStyle(.secondary)
            Divider()
            HStack(alignment:.top, spacing:14) {
                VStack(alignment:.leading,spacing:9) {
                    Picker("Music",selection:$bed) {
                        ForEach(tracks) { Text("\($0.index+1) · \($0.name)").lineLimit(1).tag($0.id) }
                    }.onChange(of:bed) { _,_ in restore() }
                    Text("Speech tracks").font(.headline)
                    ScrollView {
                        VStack(alignment:.leading, spacing:6) {
                            ForEach(tracks.filter { $0.id != bed }) { t in
                                Toggle("\(t.index+1) · \(t.name)",isOn:Binding(get:{ sources.contains(t.id) },set:{ on in
                                    if on { sources.insert(t.id) } else { sources.remove(t.id) }
                                    stale = true
                                })).lineLimit(1)
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(height:92)
                    slider("Threshold",Binding(get:{ plan.threshold },set:{ plan.threshold = $0; stale = true }),-75 ... -18,1,"dB")
                    slider("Reduction",$plan.reduction,1...36,0.5,"dB")
                    slider("Attack",$plan.attack,0.01...1,0.01,"ms")
                    slider("Hold",$plan.hold,0...1,0.01,"ms")
                    slider("Release",$plan.release,0.02...2,0.01,"ms")
                }.frame(width:224).disabled(task != nil)
                Divider()
                VStack(alignment:.leading) {
                    HStack {
                        Button(plan.dips.isEmpty ? "Find Dips" : "Refresh Dips",action:scan).disabled(voices.isEmpty || task != nil)
                        Text(plan.dips.count == 1 ? "1 dip" : "\(plan.dips.count) dips").foregroundStyle(.secondary)
                        Spacer()
                        if task != nil {
                            ProgressView(value:progress).frame(width:85)
                            Button("Cancel") { task?.cancel() }
                        }
                        Button("Stop",action:stop)
                    }
                    ScrollView {
                        if plan.dips.isEmpty && task == nil {
                            ContentUnavailableView("No dips yet", systemImage:"waveform",
                                description:Text("Choose the speech tracks on the left, then click Find Dips to review where the music will drop."))
                                .padding(.top, 50)
                        }
                        LazyVStack {
                            ForEach(plan.dips.indices, id:\.self) { i in dip($plan.dips[i]) }
                        }
                    }
                }
            }.frame(height:391)
            Divider()
            HStack {
                Text(stale ? "Refresh dips after changing speech settings." : message).foregroundStyle(.secondary)
                Spacer()
                Button("Remove Ducking") { perform(remove:true) }.disabled(music?.duckSettings == nil || task != nil)
                Button("Apply Ducking") { perform() }.buttonStyle(.borderedProminent)
                    .disabled(stale || !plan.dips.contains(where:\.enabled) || task != nil)
            }
        }.padding(20).frame(width:796)
        .onAppear {
            if store.telemetry.playing { store.stopTransport() }
            bed = tracks.first { $0.id == store.selectedTrackId }?.id ?? tracks.last?.id ?? -1
            restore()
        }
        .onDisappear { stop(); task?.cancel() }
    }
}
