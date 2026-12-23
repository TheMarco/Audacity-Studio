import SwiftUI
import Demucs

struct SplitStemsSheet: View {
    private enum Stage: String {
        case download = "Downloading Demucs…"
        case load = "Preparing the model…"
        case separate = "Separating audio…"
    }

    @Bindable var store: StudioStore
    let source: StemSource
    @Environment(\.dismiss) private var dismiss
    @State private var mix: StemMix = .four
    @State private var muteSource = false
    @State private var task: Task<Void, Never>?
    @State private var progress: Double?
    @State private var stage = Stage.load
    @State private var failure: String?
    @State private var cached = false
    @State private var cancelling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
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
                Picker("Separation", selection: $mix) {
                    ForEach(StemMix.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: mix) { _, choice in
                    cached = DemucsEngine.isDownloaded(choice.model)
                    failure = nil
                }
                Text(mix.parts).font(.callout)
            }
            .disabled(task != nil)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Mute original track", isOn: $muteSource).disabled(task != nil)
                Text(muteSource
                    ? "All clips on “\(source.trackName)” will be muted. The stems will play from \(store.formatTime(source.clip.start))."
                    : "The new tracks will start muted at \(store.formatTime(source.clip.start)) so the original mix stays unchanged.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if task != nil {
                HStack {
                    Text(cancelling ? "Stopping…" : stage.rawValue)
                    Spacer()
                    if let progress { Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                }
                if let progress { ProgressView(value: progress) }
                else { ProgressView().progressViewStyle(.linear) }
            } else {
                Label(cached ? "Demucs is ready on this Mac." :
                      "This option needs a one-time model download (about \(DemucsEngine.info(for: mix.model).sizeMB) MB).",
                      systemImage: cached ? "checkmark.circle" : "arrow.down.circle")
                Text("Separation runs on your Mac. Your audio stays here and uses no credits.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let failure {
                Text(failure).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    if let task { cancelling = true; task.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(cancelling)
                Button(cached ? "Split Stems" : "Download & Split") { start() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(task != nil || store.telemetry.hasRecordingTake)
            }
        }
        .padding(22).frame(width: 462, alignment: .leading)
        .background(StudioTheme.bgPanel)
        .interactiveDismissDisabled(task != nil)
        .onAppear {
            muteSource = source.muteByDefault
            cached = DemucsEngine.isDownloaded(mix.model)
        }
        .onDisappear { task?.cancel() }
    }

    private func start() {
        guard task == nil else { return }
        failure = nil
        cancelling = false
        progress = nil
        task = Task { @MainActor in
            defer {
                task = nil
                cancelling = false
                cached = DemucsEngine.isDownloaded(mix.model)
            }
            do {
                if !cached {
                    stage = .download
                    try await DemucsEngine.download(mix.model) { update in
                        Task { @MainActor in
                            if stage == .download { progress = update.fraction }
                        }
                    }
                }
                try Task.checkCancellation()
                stage = .load
                progress = nil
                let engine = DemucsEngine()
                _ = try await engine.load(mix.model)
                try Task.checkCancellation()
                guard source.matches(store.snapshot) else { throw StemFailure("This clip has changed. Reopen Split Stems.") }
                let input = try StemAudio.read(source, mix: mix)
                stage = .separate
                let parts = try await input.separate(using: engine, mix: mix) { fraction in
                    Task { @MainActor in
                        if stage == .separate { progress = fraction }
                    }
                }
                try Task.checkCancellation()
                guard case .splitStems(let active) = store.activeSheet, active.id == source.id else { return }
                try store.addSeparatedParts(parts, to: source, muteSource: muteSource)
                dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
