import SwiftUI
import Demucs
import StemKit

private enum StemTarget: String, CaseIterable {
    case vocals = "Vocals & instrumental"
    case four = "4 stems"
    case six = "6 stems"
    case harmonies = "Lead & backing vocals"
    case drums = "Individual drums"

    var choices: [StemMode] {
        switch self {
        case .vocals: return [.vocals, .fineVocals, .roformer]
        case .four: return [.four, .fineFour]
        case .six: return [.six]
        case .harmonies: return [.harmonies]
        case .drums: return [.drums]
        }
    }
}

private extension StemMode {
    var label: String {
        switch self {
        case .vocals, .four: return "Demucs · Standard"
        case .fineVocals, .fineFour: return "Demucs · Fine-tuned"
        case .six: return "Demucs · 6 stems"
        case .roformer: return "BS-RoFormer"
        case .harmonies: return "Demucs + Mel-Band RoFormer"
        case .drums: return "Demucs + DrumSep"
        }
    }
}

struct SplitStemsSheet: View {
    @Bindable var store: StudioStore
    let source: StemSource
    @Environment(\.dismiss) private var dismiss
    @State private var target: StemTarget = .four
    @State private var mode: StemMode = .four
    @State private var engine: StemEngine = .automatic
    @State private var muteSource = false
    @State private var task: Task<Void, Never>?
    @State private var failure: String?
    @State private var cached = false
    @State private var showModels = false
    @State private var cancelling = false
    @State private var showSetup = false
    @State private var started = Date()
    @State private var batch = StemBatch()
    @State private var extras: [StemSource] = []
    @State private var selected: Set<UUID> = []
    @AppStorage("studio.audioSeparatorPath") private var customRunner = ""

    private var queue: [StemSource] { [source] + extras.filter { selected.contains($0.id) } }
    private var separator: URL? { SpecialistStems.executable(custom: customRunner) }
    private var locked: Bool { task != nil || batch.completed > 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 26)).foregroundStyle(StudioTheme.auditionCyan)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Split Stems").font(.title2.bold())
                    Text(source.title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                Text(store.formatTime(source.clip.duration)).monospacedDigit().foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Picker("Separate", selection: Binding(get: { target }, set: { choice in
                    target = choice
                    mode = choice.choices[0]
                })) {
                    ForEach(StemTarget.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if target.choices.count > 1 {
                    Picker("Model", selection: $mode) {
                        ForEach(target.choices, id: \.self) { Text($0.label).tag($0) }
                    }
                } else if mode.specialist {
                    Text(mode.label).foregroundStyle(.secondary)
                }
                #if arch(arm64)
                if mode.model != nil {
                    Picker(mode.specialist ? "Demucs engine" : "Engine", selection: $engine) {
                        Text("Automatic · Apple Silicon").tag(StemEngine.automatic)
                        Text("Original · Demucs").tag(StemEngine.original)
                    }
                    .help("Automatic accelerates Demucs on Apple Silicon when available. Both engines use the same model download.")
                }
                #endif
                Text(mode.names.joined(separator: " · ")).font(.callout).fixedSize(horizontal: false, vertical: true)
                if mode.specialist && mode.model != nil {
                    Text("Demucs isolates \(mode == .drums ? "drums" : "vocals") first. Audio Separator then splits that track.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if mode == .fineFour {
                    Text("Runs four dedicated models, one per part. Allow extra processing time.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if mode == .fineVocals {
                    Text("Runs only the dedicated vocal model and subtracts the vocals to create the instrumental.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(locked)
            if !extras.isEmpty { queuePicker.disabled(locked) }
            VStack(alignment: .leading, spacing: 5) {
                Toggle(queue.count == 1 ? "Mute original track" : "Mute original tracks", isOn: $muteSource)
                Text(muteSource ? "All clips on each original track will be muted. Stems play at their original positions."
                                : "New tracks start muted, so the original mix stays unchanged.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.disabled(locked)
            Divider()
            if task != nil {
                HStack {
                    Text(cancelling ? "Stopping…" : batch.stage)
                    Spacer()
                    Text(started, style: .timer).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    if let value = batch.fraction {
                        Text(value, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)).monospacedDigit()
                    }
                }
                ProgressView(value: batch.fraction).progressViewStyle(.linear)
                if !cancelling && batch.fraction == nil {
                    Text("The first step can take a minute or more. You can cancel at any time.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if queue.count > 1 {
                    Text("Clip \(min(queue.count, batch.completed + 1)) of \(queue.count) · \(batch.currentTitle)")
                        .lineLimit(1).truncationMode(.middle)
                }
            } else {
                setup
            }
            if let failure {
                Text(failure).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(task == nil && batch.completed > 0 ? "Done" : "Cancel") {
                    if let task { cancelling = true; task.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(cancelling)
                Button(buttonTitle) { start() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(task != nil || store.telemetry.hasRecordingTake || (mode.specialist && separator == nil))
            }
        }
        .padding(22).frame(width: 500, alignment: .leading)
        .background(StudioTheme.bgPanel)
        .interactiveDismissDisabled(task != nil)
        .onAppear {
            muteSource = source.muteByDefault
            cached = mode.weightsReady
            extras = store.snapshot.tracks.filter(\.isWave).flatMap { track in
                (track.clips ?? []).filter { track.id != source.trackID || $0.id != source.clip.id }
                    .map { StemSource(track: track, clip: $0, projectRate: store.snapshot.sampleRate) }
            }
        }
        .onChange(of: mode) { _, item in
            cached = item.weightsReady
            failure = nil
        }
        .onChange(of: engine) { failure = nil }
        .sheet(isPresented: $showModels, onDismiss: { cached = mode.weightsReady; failure = nil }) {
            AudioModelManager { showModels = false }
        }
        .onDisappear { task?.cancel() }
    }

    private var buttonTitle: String {
        if batch.completed > 0 { return "Resume Queue" }
        if !cached { return "Download & Split" }
        if queue.count > 1 { return "Split \(queue.count) Clips" }
        return "Split Stems"
    }

    private var queuePicker: some View {
        DisclosureGroup("Include more clips · \(queue.count) queued") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("All") { selected = Set(extras.map(\.id)) }
                    Button("None") { selected.removeAll() }
                    Text("One at a time · Undo once per clip").font(.callout).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(extras) { item in
                            Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                                if value { selected.insert(item.id) } else { selected.remove(item.id) }
                            })) {
                                HStack {
                                    Text(item.trackName == item.title ? item.title : item.trackName + " · " + item.title)
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(store.formatTime(item.clip.start)).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.frame(height: min(108, CGFloat(extras.count) * 24))
            }.padding(.top, 5)
        }.onChange(of: selected) { _, _ in
            if queue.contains(where: { !$0.muteByDefault }) { muteSource = false }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let model = mode.model {
                let size = mode.catalogModel?.size ?? "\(DemucsEngine.info(for: model).sizeMB) MB"
                HStack {
                    Label(cached ? "Demucs is ready on this Mac." : "One-time Demucs download · \(size)",
                          systemImage: cached ? "checkmark.circle" : "arrow.down.circle")
                    Spacer()
                    if mode.catalogModel != nil {
                        Button("Model Manager") { showModels = true }.buttonStyle(.link)
                    }
                }
            }
            if mode.specialist {
                HStack {
                    Label(separator == nil ? "Audio Separator required" : "Audio Separator ready",
                          systemImage: separator == nil ? "puzzlepiece.extension" : "checkmark.circle")
                        .help(separator?.path ?? "Choose the audio-separator executable.")
                    Spacer()
                    Button("Setup") { showSetup = true }
                        .popover(isPresented: $showSetup) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Set up Audio Separator").font(.headline)
                                Text("Install FFmpeg and Audio Separator on this Mac. If you already use uv, run this in Terminal.")
                                Text("uv tool install --python 3.12 'audio-separator[cpu]==0.49.2'")
                                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                                Text("Choose Tool… lets you select audio-separator in ~/.local/bin or a Python environment’s bin folder.")
                                Link("Installation guide", destination: URL(string: "https://github.com/nomadkaraoke/python-audio-separator#installation")!)
                            }.frame(width: 330, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(18)
                        }
                    Button("Choose Tool…") {
                        let panel = NSOpenPanel()
                        panel.message = "Choose the audio-separator executable from your local installation."
                        panel.showsHiddenFiles = true
                        guard panel.runModal() == .OK, let url = panel.url else { return }
                        if url.lastPathComponent == "audio-separator", FileManager.default.isExecutableFile(atPath: url.path) {
                            customRunner = url.path
                            failure = nil
                        } else { failure = "Select an executable named audio-separator." }
                    }
                }
                Text("This local tool needs FFmpeg and may download up to 1 GB for the selected model on first use.")
            } else {
                Text("Separation runs on this Mac. Your audio stays here and uses no credits.")
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func start() {
        guard task == nil else { return }
        failure = nil
        cancelling = false
        started = Date()
        let clips = queue
        task = Task { @MainActor in
            defer {
                task = nil
                cancelling = false
                cached = mode.weightsReady
            }
            do {
                try await batch.run(clips, store: store, sheetID: source.id, mode: mode, engine: engine,
                                    mute: muteSource, separator: separator)
                dismiss()
            } catch {
                let detail = Task.isCancelled ? "Stopped." : error.localizedDescription
                failure = batch.completed == 0 ? detail : "\(detail) Kept \(batch.completed) of \(clips.count) completed clips."
            }
        }
    }
}
