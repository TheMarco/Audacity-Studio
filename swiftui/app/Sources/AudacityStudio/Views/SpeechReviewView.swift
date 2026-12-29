import SwiftUI
import CAudacityEngine
import UniformTypeIdentifiers

struct SpeechReviewView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var transcript = false
    @State private var mics = Set<Int64>()
    @State private var lanes = Set<Int64>()
    @State private var reading: SpeechReading?
    @State private var threshold = -44.0
    @State private var minimum = 0.65
    @State private var retain = 0.24
    @State private var context = 0.9
    @State private var query = ""
    @State private var cues = [TimelineCue]()
    @State private var selected = [Range<Double>:TimelineCue]()
    @State private var reviewing = false
    @State private var speech = [TimelineCue]()
    @State private var searchTask: Task<Void,Never>?
    @State private var task: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var note = ""
    @State private var split = false
    @State private var initialHistory = -1
    @State private var auditioning = false
    private var tracks: [TrackModel] { store.snapshot.tracks.filter(\.isWave) }
    private var ranges: [AUTimeRange] {
        RangeSelection.merge(Array(selected.keys)).map { AUTimeRange(start: $0.lowerBound, end: $0.upperBound) }
    }
    private var seconds: Double { ranges.reduce(0) { $0 + $1.end - $1.start } }

    private func reloadTranscript() {
        var items = [TimelineCue]()
        for track in store.snapshot.tracks {
            for label in track.labels ?? [] where label.cueKind == 3 && label.t1 > label.t0 {
                items.append(TimelineCue(title: label.title, start: label.t0, end: label.t1, kind: 3))
            }
        }
        speech = items.sorted { $0.start < $1.start }
    }
    private func update() {
        searchTask?.cancel()
        searchTask = nil
        if reviewing {
            cues = selected.values.sorted { $0.start < $1.start }
        } else if transcript {
            if speech.count < 500 || query.isEmpty {
                cues = SpeechTranscript.matches(speech,query:query)
                return
            }
            let words = speech, term = query
            cues = []
            searchTask = Task { @MainActor in
                let lookup = Task.detached(priority:.userInitiated) {
                    SpeechTranscript.matches(words,query:term)
                }
                let matches = await withTaskCancellationHandler {
                    await lookup.value
                } onCancel: { lookup.cancel() }
                guard !Task.isCancelled else { return }
                cues = matches
                searchTask = nil
            }
        } else {
            cues = reading?.pauses(threshold: threshold, minimum: minimum, retain: retain) ?? []
            selected = [:]
        }
    }
    private func scan() {
        guard !mics.isEmpty else { return }
        stop()
        note = ""
        reading = nil
        selected = [:]
        cues = []
        progress = 0
        let sources = tracks.filter { mics.contains($0.id) }
        task = Task { @MainActor in
            defer { task = nil }
            do {
                reading = try await SpeechReading.analyze(sources, rate: store.snapshot.sampleRate) { progress = $0 }
                update()
                if cues.isEmpty { note = "No interior pauses found at these settings." }
            } catch is CancellationError { note = "Scan cancelled" }
            catch { note = error.localizedDescription }
        }
    }
    private func loadTranscript() {
        stop()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt","vtt","json"].compactMap { UTType(filenameExtension: $0) }
        panel.title = "Import Timed Words or Captions"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let document = store.currentDocument
        note = "Reading transcript…"
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let imported = try await Task.detached(priority:.userInitiated) {
                    try SpeechTranscript.parse(Data(contentsOf: url, options: .mappedIfSafe))
                }.value
                try Task.checkCancellation()
                guard store.currentDocument == document, initialHistory == store.snapshot.historyIndex else {
                    note = "The session changed. Open Speech Edits again to import."
                    return
                }
                guard store.addCues(imported, name: url.deletingPathExtension().lastPathComponent) else {
                    note = store.errorMessage ?? "Couldn’t add this transcript."
                    return
                }
                initialHistory = store.snapshot.historyIndex
                query = ""
                selected = [:]
                reviewing = false
                note = "Imported \(imported.count) timed cues · Undo removes this import."
                reloadTranscript()
                update()
            } catch is CancellationError { note = "Import cancelled." }
            catch { note = error.localizedDescription }
        }
    }
    private func stop() {
        if auditioning { _ = au_transport_stop(); auditioning = false }
    }
    private func listen(_ item: TimelineCue, after: Bool) {
        stop()
        let start = max(0,item.start-context)
        let ids = Array(lanes)
        let ok: Bool
        if after && !split {
            var cut = AUTimeRange(start: item.start,end: item.end)
            ok = au_preview_edit(ids, Int32(ids.count), &cut, 1, start, item.start+context)
        } else {
            ok = au_transport_play(start, item.end+context, false)
        }
        auditioning = ok
        note = ok ? (after ? "Previewing the join" : "Playing the original") : String(cString: au_engine_last_error())
    }
    private func apply() {
        stop()
        guard store.refreshSnapshot(), initialHistory == store.snapshot.historyIndex else {
            note = "The session changed. Reopen Speech Edits to review the new timing."
            return
        }
        guard store.applyRanges(ranges, lanes: Array(lanes), mode: split ? 1 : 0, moveMarkers: true) else {
            note = store.errorMessage ?? "Nothing was changed."
            return
        }
        dismiss()
    }

    private func check(_ set: Binding<Set<Int64>>, _ id: Int64) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(id) }, set: { on in
            if on { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        })
    }
    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Track").frame(maxWidth: .infinity,alignment: .leading)
                if !transcript { Text("Listen").frame(width: 46) }
                Text("Edit").frame(width: 32)
            }.font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(tracks) { t in
                        HStack {
                            Text(t.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            if !transcript {
                                Toggle("Listen to \(t.name)", isOn: check($mics,t.id)).labelsHidden().frame(width: 46)
                            }
                            Toggle("Edit \(t.name)", isOn: check($lanes,t.id)).labelsHidden().frame(width: 32)
                        }
                    }
                }
            }.frame(maxHeight: 168)
            if !transcript {
                control("Threshold", $threshold, -75 ... -18, 1, "%.0f dB")
                control("Minimum pause", $minimum, 0.2 ... 4, 0.05, "%.2f s")
                control("Keep room", $retain, 0.06 ... max(0.06,minimum-0.04), 0.02, "%.2f s")
                if task == nil {
                    Button("Scan for Pauses", action: scan).disabled(mics.isEmpty)
                } else {
                    HStack { ProgressView(value: progress); Button("Cancel") { task?.cancel() } }
                }
                Text("A pause must be quiet on every listening track. Clear Listen for background music. Edit controls which tracks are cut.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Import Timed Text…", action: loadTranscript).disabled(task != nil)
                Text("SRT, WebVTT or JSON. Search words or speakers. Each edit uses the times in the file.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            control("Preview context", $context, 0.2 ... 3, 0.1, "%.1f s")
        }.frame(width: 223)
    }
    private func control(_ title: String, _ binding: Binding<Double>, _ bounds: ClosedRange<Double>, _ step: Double, _ format: String) -> some View {
        VStack(spacing: 1) {
            HStack { Text(title); Spacer(); Text(String(format: format, binding.wrappedValue)).monospacedDigit() }
            Slider(value: binding, in: bounds, step: step).accessibilityLabel(title)
        }.font(.caption)
    }
    private func row(_ cue: TimelineCue) -> some View {
        let span = cue.start..<cue.end
        return HStack(spacing: 9) {
            Toggle("Include \(cue.title)", isOn: Binding(get: { selected[span] != nil }, set: { on in
                selected[span] = on ? cue : nil
                if reviewing {
                    if selected.isEmpty { reviewing = false }
                    update()
                }
            })).labelsHidden()
            Button {
                stop()
                store.setSelection(t0: cue.start, t1: cue.end)
                store.seek(to: cue.start)
                store.requestScroll(toX: max(0, CGFloat(cue.start) * store.pixelsPerSecond - store.lastViewportWidth * 0.3))
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(cue.title).lineLimit(3).multilineTextAlignment(.leading)
                    Text(store.formatTime(cue.start) + " to " + store.formatTime(cue.end))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).help("Select this time range in the timeline")
            Button("Before") { listen(cue,after:false) }
            Button("After") { listen(cue,after:true) }.disabled(lanes.isEmpty || split)
        }.padding(9).background(selected[span] != nil ? Color.accentColor.opacity(0.16) : .white.opacity(0.04),
                                  in: RoundedRectangle(cornerRadius: 7))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Speech Edits").font(.title2.bold())
                Spacer()
                Picker("Mode",selection:$transcript) {
                    Text("Pauses").tag(false)
                    Text("Transcript").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 230).disabled(task != nil)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            HStack(alignment: .top, spacing: 16) {
                sources
                Divider()
                VStack(spacing: 10) {
                    if transcript && !reviewing { TextField("Search words, phrases and speakers",text:$query) }
                    HStack {
                        Text(cues.count == 1 ? "1 interval" : "\(cues.count) intervals").foregroundStyle(.secondary)
                        Spacer()
                        if transcript {
                            Button(reviewing ? "Back to Results" : "Review Checked (\(selected.count))") {
                                stop()
                                reviewing.toggle()
                                update()
                            }.disabled(selected.isEmpty || task != nil)
                        }
                        if !reviewing {
                            Button(cues.isEmpty ? "Include All" : "Include All \(cues.count)") {
                                var combined = selected
                                for cue in cues { combined[cue.start..<cue.end] = cue }
                                selected = combined
                            }.disabled(cues.isEmpty || task != nil)
                        }
                        Button("Clear") { selected.removeAll(); reviewing = false; update() }.disabled(selected.isEmpty)
                        Button("Stop",action: stop).disabled(!auditioning)
                    }
                    ScrollView {
                        if searchTask != nil {
                            ProgressView("Searching…").padding(.vertical,70)
                        } else if cues.isEmpty {
                            Text(transcript ? "Import timed text or adjust the search." : "Choose microphones and scan to review pauses.")
                                .foregroundStyle(.secondary).padding(.vertical,80)
                        }
                        LazyVStack(spacing: 4) {
                            ForEach(cues.indices, id: \.self) { i in row(cues[i]) }
                        }
                    }
                }
            }.frame(height: 428)
            Text(note).foregroundStyle(.secondary).lineLimit(2)
            Divider()
            HStack {
                let edits = ranges.count == 1 ? "1 edit" : "\(ranges.count) edits"
                let targets = lanes.count == 1 ? "1 track" : "\(lanes.count) tracks"
                Text("\(edits) · \(targets) · \(String(format:"%.2f",split ? 0 : seconds)) s saved").monospacedDigit()
                Spacer()
                Toggle("Split in place", isOn: $split)
                Button(split ? "Split Selected" : "Remove & Close Gaps",action: apply)
                    .buttonStyle(.borderedProminent).disabled(lanes.isEmpty || selected.isEmpty || task != nil)
            }
            Text("Closing gaps shifts later audio on the checked tracks and retimes captions. Pinned markers stay fixed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(width: 838)
        .onAppear {
            if store.telemetry.playing { store.stopTransport() }
            mics = Set(tracks.map(\.id))
            lanes = mics
            initialHistory = store.snapshot.historyIndex
        }
        .onDisappear { searchTask?.cancel(); task?.cancel(); stop() }
        .onChange(of:store.telemetry.playing) { _,active in if !active { auditioning = false } }
        .onChange(of: transcript) { _,enabled in
            stop()
            selected.removeAll()
            reviewing = false
            note = ""
            if enabled { reloadTranscript() }
            update()
        }
        .onChange(of: query) { _,_ in update() }
        .onChange(of: mics) { _,_ in task?.cancel(); reading = nil; if !transcript { update() } }
        .onChange(of: [threshold,minimum,retain]) { _,_ in
            retain = min(retain,minimum-0.04)
            if !transcript { update() }
        }
    }
}
