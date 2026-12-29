import SwiftUI
import CAudacityEngine

struct RepairReviewView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var task: Task<Void,Never>?
    @State private var rows = [RepairRow]()
    @State private var picked = Set<UUID>()
    @State private var ignored = Set<UUID>()
    @State private var focus: UUID?
    @State private var filter: RepairKind?
    @State private var sensitivity = 0.5
    @State private var strength = 0.75
    @State private var message = "Scan a track or select a short noise in the waveform and find similar sounds."
    @State private var progress = 0.0
    @State private var history = -1
    @State private var sound = AudioComparison()

    private var visible: [RepairRow] { rows.filter { filter == nil || $0.event.kind == filter } }
    private var chosen: [RepairRow] { rows.filter { picked.contains($0.id) } }
    private var preserved: [RepairRow] { rows.filter { ignored.contains($0.id) } }
    private var current: RepairRow? { visible.first { $0.id == focus } }
    private var busy: Bool { task != nil }

    private func scan(_ example: Bool) {
        guard let t = store.selectedTrack, !busy, !store.telemetry.hasRecordingTake else { return }
        if store.telemetry.playing { store.stopTransport() }
        sound.pause()
        history = store.snapshot.historyIndex
        progress = 0
        picked = []
        ignored = []
        rows = []
        filter = nil
        focus = nil
        message = example ? "Looking for similar sounds…" : "Checking \(t.name)…"
        let selection = example ? store.snapshot.selection : nil
        task = Task {
            defer { task = nil }
            do {
                let (items,limited) = try await RepairReview.scan(t,rate:store.snapshot.sampleRate,
                    selection:selection,sensitivity:sensitivity) { progress = $0 }
                try Task.checkCancellation()
                rows = items
                focus = items.first?.id
                message = items.isEmpty ? "No candidates found. Try changing the sensitivity or selection." :
                    "\(items.count) candidates\(limited ? " · List limited" : "") · Check the sounds you want to mark or repair."
            } catch { message = error is CancellationError ? "Scan cancelled." : error.localizedDescription }
        }
    }

    private func step(_ amount: Int) {
        let list = visible
        guard !list.isEmpty else { return }
        sound.pause()
        let i = list.firstIndex { $0.id == focus } ?? 0
        focus = list[(i+amount+list.count) % list.count].id
    }
    private func listen(_ mode: RepairReview.Monitor) {
        guard let row = current else { return }
        do {
            try RepairReview.listen(row,monitor:mode,strength:strength,player:sound,ignoring:preserved)
            message = mode == .difference ? "Only the removed sound · Unchanged samples are silent." :
                mode == .original ? "Playing the original" : "Playing the proposed repair"
        } catch { message = error.localizedDescription }
    }
    private func commit(mark: Bool) {
        sound.pause()
        guard !busy, !chosen.isEmpty, store.refreshSnapshot(), store.snapshot.historyIndex == history else {
            rows = []; picked = []
            message = "The audio changed. Run another scan."
            return
        }
        let items = chosen
        if mark {
            if store.addCues(items.map(\.cue), name:"Review") {
                history = store.snapshot.historyIndex
                message = "Added \(items.count) markers. Audio is unchanged."
            } else { message = store.errorMessage ?? "Couldn’t add markers." }
            return
        }
        let keep = preserved
        message = "Preparing \(items.count) repairs…"
        task = Task {
            defer { task = nil }
            do {
                let patches = try await RepairReview.render(items,strength:strength,ignoring:keep)
                try ClipPatch.apply(patches,title:"Repair Selected Sounds")
                store.refreshSnapshot(invalidateWaveforms:true)
                store.statusMessage = "Applied repairs · Undo restores the original audio"
                dismiss()
            } catch { message = error is CancellationError ? "Repairs cancelled." : error.localizedDescription }
        }
    }

    private func row(_ r: RepairRow) -> some View {
        let skip = ignored.contains(r.id)
        return HStack(spacing:12) {
            Toggle("Repair \(r.event.kind.title)",isOn:Binding(get:{ picked.contains(r.id) },set:{ flag in
                if flag { picked.insert(r.id) } else { picked.remove(r.id) }
                focus = r.id
            })).labelsHidden().disabled(skip)
            Button {
                sound.pause()
                focus = r.id
            } label: {
                HStack {
                    Text(r.event.kind.title).frame(width:112,alignment:.leading)
                    Text(store.formatTime(r.start)).monospacedDigit().frame(width:117,alignment:.leading)
                    Text(r.channel).frame(width:48,alignment:.leading)
                    Text(String(format:"%.2f ms",(r.end-r.start)*1000)).monospacedDigit().frame(width:100,alignment:.trailing)
                    Text(r.event.confidence, format:.percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width:65,alignment:.trailing)
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).opacity(skip ? 0.45 : 1)
            Button(skip ? "Restore" : "Ignore") {
                if skip { ignored.remove(r.id) }
                else { ignored.insert(r.id); picked.remove(r.id) }
                focus = r.id
            }.frame(width:80)
        }.padding(8)
            .background(focus == r.id ? Color.accentColor.opacity(0.28) : Color.clear, in:RoundedRectangle(cornerRadius:6))
    }

    private var findings: some View {
        VStack(spacing:5) {
            HStack {
                Picker("Show", selection:$filter) {
                    Text("All sounds").tag(RepairKind?.none)
                    ForEach(RepairKind.allCases,id:\.self) { k in Text(k.title).tag(Optional(k)) }
                }.frame(width:190)
                Spacer()
                Text("\(visible.count) shown · \(picked.count) selected in all categories").foregroundStyle(.secondary)
                Button("Select Shown") { picked.formUnion(visible.map(\.id).filter { !ignored.contains($0) }) }
                Button("Clear") { picked.removeAll() }
            }
            HStack {
                Text("Sound").frame(width:112,alignment:.leading)
                Text("Time").frame(width:117,alignment:.leading)
                Text("Channel").frame(width:48,alignment:.leading)
                Text("Duration").frame(width:100,alignment:.trailing)
                Text("Confidence").frame(width:65,alignment:.trailing)
                Spacer()
            }.padding(.leading,38).font(.caption).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:1) {
                        ForEach(visible) { r in row(r).id(r.id) }
                        if visible.isEmpty { Text("No sounds in this view").foregroundStyle(.secondary).padding(40) }
                    }
                }.frame(height:241).background(StudioTheme.bgVoid,in:RoundedRectangle(cornerRadius:8))
                    .onChange(of:focus) { _,value in if let value { proxy.scrollTo(value) } }
            }
        }.onChange(of:filter) { _,_ in sound.pause();focus = visible.first?.id }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Label("Review Sounds",systemImage:"waveform.badge.magnifyingglass").font(.title2.bold())
                Text(store.selectedTrack?.name ?? "").lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Button("Scan Track") { scan(false) }
                Button("Find Similar to Selection") { scan(true) }
                    .disabled(!store.snapshot.selection.hasTimeRange)
                Spacer()
                Text("Sensitivity")
                Slider(value:$sensitivity, in:0...1).frame(width:112)
                Text(sensitivity,format:.percent.precision(.fractionLength(0))).monospacedDigit().frame(width:45)
            }.disabled(busy)
            if busy { ProgressView(value:progress) }
            Text(message).foregroundStyle(.secondary).lineLimit(2).frame(minHeight:30,alignment:.leading)
            findings.disabled(busy)
            HStack {
                Button("Previous") { step(-1) }
                Button("Next") { step(1) }
                Divider().frame(height:18)
                Button("Original") { listen(.original) }
                Button("Repaired") { listen(.repaired) }
                Button("Removed Sound") { listen(.difference) }
                Button("Stop") { sound.pause() }
            }.disabled(busy || current == nil)
            HStack {
                Text("Strength")
                Slider(value:$strength, in:0...1).frame(width:135).disabled(busy)
                Text(strength,format:.percent.precision(.fractionLength(0))).monospacedDigit()
                Spacer()
                Button("Mark Only") { commit(mark:true) }.disabled(busy || picked.isEmpty)
                Button("Repair Selected") { commit(mark:false) }.buttonStyle(.borderedProminent)
                    .disabled(busy || picked.isEmpty || strength == 0)
            }
        }.padding(20).frame(width:750).onDisappear { task?.cancel();sound.pause() }
    }
}
