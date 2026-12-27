import SwiftUI
import UniformTypeIdentifiers
import StemKit

@MainActor
struct AudioToolsSheet: View {
    @Bindable var store: StudioStore
    let target: AudioToolTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var settings: AudioSettings
    @State private var numberText: String?
    @State private var linked: Set<Int64> = []
    @State private var reference: Int64?
    @State private var task: Task<Void, Never>?
    @State private var cancelling = false
    @State private var stage = ""
    @State private var fraction = 0.0
    @State private var issue: String?
    @State private var preview: AudioRender?
    @State private var comparison = AudioComparison()
    @State private var preparing = true
    @State private var showModels = false
    @State private var workflowName = ""
    @State private var workflowIssue: String?
    @State private var muteSource = false
    @State private var selectedPart = 0
    @State private var trusted = false
    @State private var details = false

    init(store: StudioStore, target: AudioToolTarget) {
        self.store = store
        self.target = target
        _settings = State(initialValue: AudioSettings(target.mode, tempo: store.snapshot.tempo))
        _reference = State(initialValue: target.others.first?.id)
    }

    #if DEBUG
    /// Reproduce the completed stereo example for the illustrated manual.
    /// The test supplies a finished local render. This view queues no work.
    init(store: StudioStore, target: AudioToolTarget, stereoExample: AudioSettings,
         rendered: AudioRender, sound: AudioComparison) {
        self.init(store: store, target: target)
        _settings = State(initialValue: stereoExample)
        _workflowName = State(initialValue: AudioWorkflowExample.split.title)
        _comparison = State(initialValue: sound)
        _preview = State(initialValue: rendered)
        _selectedPart = State(initialValue: 1)
        _trusted = State(initialValue: true)
    }
    #endif

    private var tool: AudioToolMode { settings.tool }
    private var busy: Bool { task != nil }
    private var needsDownload: Bool { settings.model.map { $0.state != .installed } ?? false }
    private var canApplyPreview: Bool { preview?.report.frames == target.focus.frames }
    private var requestSettings: AudioSettings? { settings.resolvingInput(numberText, locale: locale) }
    private var numberIssue: String? {
        guard requestSettings == nil else { return nil }
        return tool == .timing ? "Enter a tempo from 20 to 400 BPM." : "Enter a whole port number from 1 to 65535."
    }
    private var numberInput: Binding<String> {
        Binding(get: {
            if let numberText { return numberText }
            if tool == .workflow { return String(settings.port) }
            return settings.bpm.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        }, set: { text in
            numberText = text
            // A full preview can be applied without another worker request.
            // Invalidate it immediately, even for a temporarily empty field.
            clearPreview()
        })
    }
    private var blocked: Bool {
        if preparing || requestSettings == nil { return true }
        if tool == .workflow { return !trusted || settings.workflow == nil || settings.amount == 0 }
        if tool == .clarity && target.focus.rate < 22050 || tool == .isolate && target.focus.rate < 32000 { return true }
        if tool == .timing {
            return settings.amount == 0 || (settings.anchor == "reference" && reference == nil)
        }
        if tool == .speech { return settings.amount == 0 && settings.room == 0 && settings.wind == 0 }
        return settings.amount == 0
    }

    var body: some View {
        Group {
            if showModels {
                AudioModelManager { showModels = false }
            } else {
                VStack(spacing: 0) {
                    header
                    Divider()
                    HStack(spacing: 0) {
                        navigation.frame(width: 192)
                        Divider()
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(tool.name).font(.title2.bold())
                                Text(tool.detail).font(StudioTheme.controlFont).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            AudioComparisonView(sound: comparison, report: preview?.report,
                                                frames: target.previewFrames, rate: target.focus.rate)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    controls
                                    if tool == .clarity && target.focus.rate < 22050 {
                                        Text("Use a track at 22.05 kHz or higher for Speech Detail.").foregroundStyle(StudioTheme.muteOrange)
                                    } else if tool == .isolate && target.focus.rate < 32000 {
                                        Text("Voice Isolation needs at least 32 kHz. Try Speech Cleanup for this track.").foregroundStyle(StudioTheme.muteOrange)
                                    } else if let model = settings.model { modelLine(model) }
                                    if let report = preview?.report {
                                        Label(report.summary, systemImage: report.exceedsFullScale ? "exclamationmark.triangle.fill" :
                                                (report.changed ? "checkmark.circle" : "info.circle"))
                                            .font(StudioTheme.controlFont)
                                            .foregroundStyle(report.exceedsFullScale ? StudioTheme.muteOrange : StudioTheme.timecodeGreen)
                                    }
                                    if settings.outputCount == 1 && target.focus.source.needsStretching {
                                        Text("Applying also renders this clip’s pitch and speed settings.")
                                            .font(StudioTheme.captionFont).foregroundStyle(.secondary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 6).padding(.vertical, 2)
                            }
                            if let issue = numberIssue ?? issue ?? workflowIssue {
                                Label(issue, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(StudioTheme.muteOrange).font(StudioTheme.controlFont)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                        }.padding(.horizontal, 20).padding(.vertical, 16)
                    }.disabled(busy)
                    Divider()
                    footer
                }
                .frame(width: 762, height: 580)
                .background(StudioTheme.bgPanel)
                .interactiveDismissDisabled(busy)
            }
        }
        .onChange(of: settings) { _, _ in clearPreview() }
        .onChange(of: linked) { _, _ in clearPreview() }
        .onChange(of: reference) { _, _ in clearPreview() }
        .task(id: settings.outputCount > 1) {
            preparing = true
            do { try await comparison.prepare(target, includingEnvelope: settings.outputCount > 1) }
            catch is CancellationError { return }
            catch { issue = error.localizedDescription }
            if !Task.isCancelled { preparing = false }
        }
        .onDisappear { task?.cancel(); comparison.pause() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.title).foregroundStyle(StudioTheme.timecodeGreen)
            VStack(alignment: .leading, spacing: 3) {
                Text("AI Audio Tools").font(.headline)
                Text(target.focus.source.title).lineLimit(1).truncationMode(.middle)
                    .font(StudioTheme.controlFont).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(target.selection ? "SELECTION" : "CLIP").tracking(0.6)
                    .font(StudioTheme.badgeFont).foregroundStyle(.secondary)
                Text(store.formatTime(target.focus.start) + " – " + store.formatTime(target.focus.end))
                    .font(StudioTheme.valueFont)
            }
        }.padding(.horizontal, 20).frame(height: 64).background(StudioTheme.bgHeader)
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 3) {
            section("Restore", modes: [.speech, .isolate, .clarity, .repair])
            section("Timing", modes: [.timing])
            section("Workflows", modes: [.workflow])
            Spacer()
            Button {
                comparison.pause()
                showModels = true
            } label: {
                Label("Model Manager", systemImage: "square.stack.3d.up")
                    .font(StudioTheme.controlFont).frame(maxWidth: .infinity, alignment: .leading).padding(9)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(StudioTheme.textSecondary)
        }.padding(10).background(StudioTheme.bgCanvas)
    }

    private func section(_ title: String, modes: [AudioToolMode]) -> some View {
        Group {
            Text(title.uppercased()).tracking(0.85).font(StudioTheme.badgeFont).foregroundStyle(StudioTheme.textMuted)
                .padding(.horizontal, 9).padding(.top, 12).padding(.bottom, 3)
            ForEach(modes) { mode in
                Button {
                    if tool != mode {
                        numberText = nil
                        settings = AudioSettings(mode, tempo: store.snapshot.tempo)
                        linked = []; details = false; trusted = false; workflowName = ""; workflowIssue = nil
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: mode.icon).frame(width: 18)
                            .foregroundStyle(tool == mode ? .white : StudioTheme.auditionCyan)
                        Text(mode.name).font(StudioTheme.titleFont)
                        Spacer()
                    }.padding(.horizontal, 9).frame(height: 32)
                        .background(tool == mode ? StudioTheme.actionBlue : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(mode == tool ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch tool {
        case .speech:
            Picker("Filter", selection: $settings.quality) {
                Text("Fast").tag("fast"); Text("Studio").tag("studio")
            }.pickerStyle(.segmented)
            percent("Noise reduction", $settings.amount)
            percent("Reduce room", $settings.room)
            percent("Wind & rumble", $settings.wind)
        case .isolate:
            percent("Isolation", $settings.amount)
            Text("Slower than Speech Cleanup. Preview a short passage first.").font(StudioTheme.captionFont).foregroundStyle(.secondary)
        case .clarity:
            percent("Added detail", $settings.amount)
            Text("The track’s sample rate stays the same. Use 44.1 or 48 kHz for the full effect.")
                .font(StudioTheme.captionFont).foregroundStyle(.secondary)
        case .repair:
            percent("Clip threshold", $settings.threshold, lower: 0.1)
            percent("Reconstruction", $settings.amount)
            Text("Looks for short flat peaks above the threshold. Uses the surrounding slopes if there aren’t enough intact examples.")
                .font(StudioTheme.captionFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .timing:
            timing
        case .workflow:
            workflow
        }
    }

    private var timing: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Align to", selection: $settings.anchor) {
                Text("Project grid").tag("project")
                Text("First attack").tag("first")
                if !target.others.isEmpty { Text("Another track").tag("reference") }
            }.pickerStyle(.segmented)
            if settings.anchor == "reference" {
                Picker("Reference", selection: $reference) {
                    ForEach(target.others) { item in Text(item.source.trackName).tag(Optional(item.id)) }
                }
                Text("Use the other track’s timing. Its audio stays unchanged.").font(StudioTheme.captionFont).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("BPM")
                    TextField("BPM", text: numberInput)
                        .frame(width: 77).disabled(settings.autoTempo)
                    Toggle("Detect", isOn: $settings.autoTempo)
                        .help("Estimate tempo from the selected audio. Apply uses the tempo you previewed.")
                    Spacer()
                    Picker("Grid", selection: $settings.division) {
                        ForEach([4, 8, 12, 16, 24, 32], id: \.self) { n in
                            Text(n == 12 ? "1/8 triplet" : n == 24 ? "1/16 triplet" : "1/\(n)").tag(n)
                        }
                    }.frame(width: 164)
                    .onChange(of: settings.division) { _, value in
                        if value == 12 || value == 24 { settings.swing = 50 }
                    }
                }
            }
            percent("Strength", $settings.amount)
            if settings.anchor != "reference" && settings.division != 12 && settings.division != 24 {
                control("Swing", $settings.swing, range: 50...75, suffix: "%")
            }
            control("Catch within", $settings.window, range: 5...200, suffix: " ms")
                .help("Leave attacks farther from the nearest beat or reference hit alone.")
            DisclosureGroup("Detection & linked tracks", isExpanded: $details) {
                VStack(alignment: .leading, spacing: 9) {
                    percent("Sensitivity", $settings.sensitivity)
                    Text("Use the same timing moves on aligned tracks. Only clips covering the entire range at this rate appear here.")
                        .font(StudioTheme.captionFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(target.others.filter { settings.anchor != "reference" || $0.id != reference }) { item in
                        Toggle(item.source.trackName, isOn: Binding(get: { linked.contains(item.id) }, set: { value in
                            if value { linked.insert(item.id) } else { linked.remove(item.id) }
                        }))
                    }
                }.padding(.top, 6)
            }.font(StudioTheme.controlFont)
        }
    }

    private func chooseWorkflow(_ url: URL?, title: String) {
        trusted = false
        muteSource = false
        workflowIssue = nil
        clearPreview()
        do {
            guard let url else { throw StemFailure("The example is missing from this build.") }
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_000_000 else {
                throw StemFailure("Choose an API workflow under 2 MB.")
            }
            try settings.chooseWorkflow(String(contentsOf: url, encoding: .utf8))
            workflowName = title
        } catch {
            settings.workflow = nil
            settings.outputCount = 1
            workflowName = ""
            workflowIssue = error.localizedDescription
        }
    }

    private var workflow: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Workflow")
                Menu {
                    Button("Choose API JSON…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.json]
                        if panel.runModal() == .OK, let url = panel.url {
                            chooseWorkflow(url, title: url.lastPathComponent)
                        }
                    }
                    Section("Examples") {
                        ForEach(AudioWorkflowExample.allCases, id: \.self) { example in
                            Button(example.title) { chooseWorkflow(example.url, title: example.title) }
                                .disabled(example == .split && target.focus.channels != 2)
                        }
                    }
                } label: {
                    Text(workflowName.isEmpty ? "Choose a file or example…" : workflowName)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text("Port")
                TextField("Port", text: numberInput).frame(width: 68)
            }
            if settings.outputCount > 1 {
                if let preview, let names = preview.report.stemNames {
                    Picker("Listen to", selection: Binding(get: { selectedPart }, set: { index in
                        do {
                            try comparison.compare(preview, part: index)
                            selectedPart = index
                        } catch { issue = error.localizedDescription }
                    })) {
                        ForEach(names.indices, id: \.self) { index in Text(names[index]).tag(index) }
                    }
                }
                if !target.selection {
                    Toggle("Mute original track, including all its clips", isOn: $muteSource)
                }
                Text(target.selection ? "New tracks start muted at the selection. The original stays unchanged." :
                    muteSource ? "New tracks play in place of the original." : "New tracks start muted. Your current mix stays unchanged.")
                    .font(StudioTheme.captionFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                if settings.workflow == nil {
                    Text("Use one Load Audio and 1–12 Save Audio nodes set to FLAC.")
                        .font(StudioTheme.captionFont).foregroundStyle(.secondary)
                }
                percent("Wet mix", $settings.amount)
            }
            Text("Studio sends a WAV to 127.0.0.1. The workflow may use external services. Files and queued jobs can remain in ComfyUI after cancellation.")
                .font(StudioTheme.captionFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("I trust this workflow and its installed nodes", isOn: $trusted).disabled(settings.workflow == nil)
        }
    }

    private func percent(_ label: String, _ value: Binding<Double>, lower: Double = 0) -> some View {
        control(label, Binding(get: { value.wrappedValue * 100 }, set: { value.wrappedValue = $0 / 100 }),
                range: lower*100...100, suffix: "%")
    }

    private func control(_ label: String, _ value: Binding<Double>, range: ClosedRange<Double>, suffix: String) -> some View {
        HStack(spacing: 10) {
            Text(label).font(StudioTheme.controlFont).frame(width: 110, alignment: .leading)
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0.rounded() }), in: range)
                .accessibilityLabel(label).accessibilityValue("\(Int(value.wrappedValue.rounded()))\(suffix)")
            Text("\(Int(value.wrappedValue.rounded()))\(suffix)").font(StudioTheme.valueFont)
                .foregroundStyle(StudioTheme.timecodeGreen).frame(width: 56, alignment: .trailing)
        }
    }

    private func modelLine(_ model: LocalAudioModel) -> some View {
        Label(needsDownload ? "\(model.engine) · \(model.size) download · Runs locally" :
                "\(model.engine) · Ready offline", systemImage: needsDownload ? "arrow.down.circle" : "checkmark.circle")
            .font(StudioTheme.captionFont).foregroundStyle(.secondary)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if busy {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(cancelling ? "Cancelling…" : stage).lineLimit(1)
                        Spacer()
                        if fraction > 0 { Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                    }.font(StudioTheme.controlFont)
                    ProgressView(value: fraction > 0 ? fraction : nil).progressViewStyle(.linear)
                }
                Button("Cancel Processing") { cancelling = true; task?.cancel() }.disabled(cancelling)
                    .keyboardShortcut(.cancelAction)
            } else {
                Text(preparing ? "Reading audio…" : target.focus.frames > target.previewFrames ? "Preview the first 12 s" : "Preview the full range")
                    .font(StudioTheme.captionFont).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { comparison.pause(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(preview != nil ? "Replay" : needsDownload ? "Download & Preview" : "Preview") { start(previewOnly: true) }
                    .disabled(blocked)
                Button(applyTitle) { start(previewOnly: false) }.keyboardShortcut(.defaultAction)
                    .disabled(blocked || (canApplyPreview && preview?.report.changed == false))
            }
        }.padding(.horizontal, 20).frame(height: 63).background(StudioTheme.bgHeader)
    }

    private var applyTitle: String {
        if settings.outputCount > 1 { return "Add \(settings.outputCount) Tracks" }
        if needsDownload && !canApplyPreview { return "Download & Apply" }
        let count = 1 + linked.filter { settings.anchor != "reference" || $0 != reference }.count
        if tool == .timing && count > 1 { return "Apply to \(count) Tracks" }
        return target.selection ? "Apply to Selection" : "Apply to Clip"
    }

    private func clearPreview() {
        preview = nil
        selectedPart = 0
        issue = nil
        comparison.discardResult()
    }

    private func start(previewOnly: Bool) {
        guard !busy, !blocked, let requestSettings else { return }
        comparison.pause()
        issue = nil
        if previewOnly && preview != nil {
            comparison.select(true)
            comparison.seek(0)
            comparison.toggle()
            return
        }
        cancelling = false
        stage = "Preparing audio"
        fraction = 0
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let result: AudioRender
                if !previewOnly, canApplyPreview, let preview { result = preview }
                else {
                    var request = requestSettings
                    if request.anchor == "reference" { request.bpm = 120; request.autoTempo = false }
                    if request.autoTempo, let tempo = preview?.report.bpm {
                        request.autoTempo = false
                        request.bpm = tempo
                    }
                    result = try await store.processAudio(target, settings: request, links: linked, reference: reference,
                                                          preview: previewOnly) { title, value in stage = title; fraction = value }
                }
                try Task.checkCancellation()
                if previewOnly {
                    try comparison.compare(result)
                    preview = result
                    if NSApp.isActive { comparison.toggle() }
                } else if result.report.changed {
                    try store.applyAudio(result, to: target, mode: tool,
                                         muteSource: settings.outputCount > 1 && !target.selection && muteSource)
                    dismiss()
                } else {
                    issue = "No audio changed. Try a different range or adjust the settings."
                }
            } catch is CancellationError { issue = "Cancelled. No audio was changed." }
            catch { issue = error.localizedDescription }
        }
    }
}
