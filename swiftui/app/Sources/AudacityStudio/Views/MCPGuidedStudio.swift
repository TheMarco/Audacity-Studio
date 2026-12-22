import SwiftUI
import AVFoundation

private extension MCPWorkflowKind {
    var icon: String {
        switch self {
        case .speech: "mic"
        case .effects: "waveform"
        case .music: "music.note"
        case .transcribe: "text.quote"
        case .isolate: "person.wave.2"
        case .dub: "globe"
        case .findModel: "magnifyingglass"
        case .runModel: "slider.horizontal.3"
        case .workflow: "square.stack.3d.up"
        case .status: "clock"
        }
    }

    var instruction: String {
        switch self {
        case .speech: "Write a script and choose how it should sound."
        case .effects: "Describe one sound, its surroundings and how it changes."
        case .music: "Describe the instruments, mood and tempo."
        case .transcribe: "Choose a recording to turn into editable text."
        case .isolate: "Choose a recording to separate the voice from background noise."
        case .dub: "Select the original recording and the language for your new take."
        case .findModel: "Search for an audio task to find a model for your project."
        case .runModel: "Select a model and review its inputs before starting a run."
        case .workflow: "Choose a saved workflow and supply its inputs."
        case .status: "Look up a previous run without starting a new one."
        }
    }

    var example: String {
        switch self {
        case .speech: "By the time the last ferry left the island, the lights were already coming on across the bay."
        case .effects: "A single metal key drops onto a wooden floor, bounces twice, then settles in a quiet room."
        case .music: "A warm instrumental theme with brushed drums, upright bass and a mellow Rhodes piano at 86 BPM."
        default: ""
        }
    }
}

struct MCPGuidedStudio<FieldView: View>: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    let workflow: MCPGuidedWorkflow
    @Binding var values: [String: String]
    @Binding var setup: MCPModelSetup?
    @Binding var loadSelectedModel: Bool
    let fromResult: Bool
    let switchServer: (MCPServerConfig) -> Void
    let choose: (MCPGuidedWorkflow) -> Void
    let prepareModel: (MCPGuidedWorkflow, [String: String]) -> Void
    let browse: () -> Void
    let run: () -> Void
    let editor: (MCPParsedField) -> FieldView
    @State private var more = false
    @State private var editingParameter = false
    @State private var fetchingControls = false

    private var project: [String: String] {
        server.needsScenarioProject ? MCPWorkflowLookup.projectValues(values) : [:]
    }

    private var creativeNode: String? {
        server.workflowProvider == "elevenlabs" ? workflow.creativeNode(values) : nil
    }

    private var working: Bool {
        client.jobs.contains { $0.serverId == server.id && $0.toolName == workflow.tool.name && $0.status == .running }
    }

    private var input: MCPParsedField? {
        let keys = ["text", "script", "prompt", "description", "message", "inputtext", "lyrics", "input", "query"]
        guard [.speech, .music, .effects, .findModel].contains(workflow.kind) else { return nil }
        return workflow.fields.first { ($0.kind == .prompt || $0.kind == .text) && keys.contains($0.workflowKey) }
    }

    private var voice: MCPParsedField? {
        guard workflow.kind == .speech else { return nil }
        return workflow.fields.first { $0.kind == .text && ["voice", "voiceid", "voicename"].contains($0.workflowKey) }
    }

    private var warning: String? {
        if creativeNode != nil, values["model_id", default: ""].trimmingCharacters(in: .whitespaces).isEmpty {
            return "Choose a model to continue."
        }
        if editingParameter { return "Add or clear the unfinished parameter." }
        if fetchingControls { return "Loading model controls…" }
        if !server.isConnected { return "Check this connection in Connect." }
        if working { return "Already running. Follow progress in Results." }
        for field in [input, voice, workflow.lookupKey].compactMap({ $0 }) {
            let text = (values[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty && field.required {
                return field.id == voice?.id ? "Choose a voice to continue." : "Enter \(field.id == input?.id && workflow.kind == .speech ? "your script" : field.title.lowercased()) to continue."
            }
            if let issue = field.validationError(value: text.isEmpty ? nil : text) { return issue }
        }
        return nil
    }

    private var footerCopy: String {
        if let warning { return warning }
        if workflow.isLookup { return "Results will appear in Studio." }
        if workflow.isLocal { return "Uses speech synthesis on this Mac." }
        return "\(server.name) may charge for this request."
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                if server.needsScenarioProject {
                    ScenarioProjectPicker(server: server, client: client, values: $values)
                    Divider()
                }
                if server.needsScenarioProject && project.count < 2 {
                    ContentUnavailableView("Choose a project", systemImage: "folder",
                                           description: Text("Scenario needs a team and project for searches and model settings."))
                } else if workflow.supportsInlineSearch, let field = workflow.queryField {
                    MCPModelBrowser(server: server, client: client, workflow: workflow, query: binding(field),
                                    project: project, select: prepareModel, browse: browse)
                        .id([workflow.id, project["team_id"] ?? "", project["project_id"] ?? ""])
                } else {
                    taskForm
                }
            }
            .onChange(of: project) { old, new in
                guard old != new else { return }
                setup = nil
                if let input = workflow.inputField { values[input.name] = nil }
            }
        }
        .font(StudioTheme.controlFont).foregroundStyle(StudioTheme.textPrimary)
        .onChange(of: workflow.id) { _, _ in more = false }
    }

    private var taskForm: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    VStack(alignment: .leading, spacing: 6) {
                        if fromResult {
                            Label("From Results · Review before sending to \(server.name)", systemImage: "arrow.turn.down.right")
                                .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.auditionCyan)
                        }
                        Text(workflow.title).font(.system(size: 23, weight: .semibold))
                        Text(workflow.isCreativeFlow ? "Choose a format and describe the sound you want." : workflow.kind.instruction)
                            .foregroundStyle(StudioTheme.textSecondary)
                    }
                    if let creativeNode {
                        ElevenCreativeModel(server: server, client: client, workflow: workflow, node: creativeNode, values: $values)
                    }
                    if let input { writingArea(input) }
                    if let voice {
                        MCPVoiceField(field: voice, workflow: workflow, server: server, client: client, value: binding(voice))
                            .id(voice.name)
                    }
                    if let key = workflow.lookupKey {
                        MCPModelControls(server: server, client: client, workflow: workflow,
                                         key: key, model: binding(key), project: project, setup: $setup,
                                         loadSelected: $loadSelectedModel, fetching: $fetchingControls)
                    }
                    otherFields
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28).padding(.vertical, 24)
            }
            .id(workflow.id)
            Divider()
            HStack(spacing: 12) {
                Text(footerCopy).foregroundStyle(StudioTheme.textSecondary).lineLimit(2)
                Spacer()
                Button(action: run) {
                    Label(working ? "Running…" : creativeNode == "music" ? "Create music" : workflow.action, systemImage: workflow.kind.icon)
                        .padding(.horizontal, 6).frame(minHeight: 25)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(warning != nil)
            }
            .padding(.horizontal, 23).padding(.vertical, 13).background(StudioTheme.bgHeader)
        }
    }

    private func binding(_ field: MCPParsedField) -> Binding<String> {
        Binding(get: { values[field.name] ?? "" }, set: { values[field.name] = $0 })
    }

    @ViewBuilder private var otherFields: some View {
        let fields = setup.flatMap { $0.applies(server: server, tool: workflow.tool, values: values) ? MCPAudioIntelligence.parseFields(for: $0.form) : nil } ?? workflow.fields
        let skip = Set([input?.id, voice?.id, workflow.lookupKey?.id].compactMap { $0 })
        let remaining = fields.filter { field in
            if creativeNode != nil && ["model_id", "node_type"].contains(field.name) { return false }
            if server.needsScenarioProject && ["team_id", "project_id"].contains(field.name) { return false }
            return !skip.contains(field.id)
        }
        let priority = ["input", "inputs", "parameters", "params", "voice", "voiceid", "model", "modelid", "speed", "durationseconds", "duration", "language", "languagecode", "targetlanguage", "rate", "stability"]
        let main = remaining.filter { $0.required || $0.kind == .audioInput || priority.contains($0.workflowKey) }
        let optional = remaining.filter { field in !main.contains { $0.id == field.id } }
        ForEach(main) { field in
            if field.id == workflow.inputField?.id && field.objectFields.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Custom inputs").font(StudioTheme.titleFont)
                    MCPParameterEditor(text: binding(field), unfinished: $editingParameter)
                }
            } else {
                editor(field)
            }
        }
        if !optional.isEmpty {
            Divider()
            DisclosureGroup("More options (\(optional.count))", isExpanded: $more) {
                VStack(alignment: .leading, spacing: 15) {
                    ForEach(optional) { field in editor(field) }
                }.padding(.top, 10)
            }.font(StudioTheme.titleFont)
        }
    }

    private func writingArea(_ field: MCPParsedField) -> some View {
        let value = binding(field)
        let limit = field.schema["maxLength"] as? Int
        let title = workflow.kind == .speech ? "Script" : workflow.kind == .findModel ? "Search" : "Description"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(StudioTheme.titleFont)
                Spacer()
                let example = creativeNode == "music" ? MCPWorkflowKind.music.example : workflow.kind.example
                if !example.isEmpty && value.wrappedValue.isEmpty {
                    Button("Try an example") { value.wrappedValue = example }
                        .buttonStyle(.link)
                        .disabled(example.count > (limit ?? .max))
                }
                let count = value.wrappedValue.count
                Text(limit.map { "\(count) / \($0)" } ?? "\(count) characters")
                    .monospacedDigit().font(StudioTheme.captionFont)
                    .foregroundStyle(count > (limit ?? .max) ? StudioTheme.recordRed : StudioTheme.textMuted)
            }
            TextEditor(text: value)
                .accessibilityLabel(title)
                .font(.system(size: 15)).lineSpacing(4)
                .scrollContentBackground(.hidden)
                .frame(height: workflow.kind == .speech ? 126 : 88)
                .padding(10)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioTheme.borderLight, lineWidth: 0.7))
        }
    }

    private var providerName: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform").foregroundStyle(StudioTheme.auditionCyan)
            Text(server.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
        }
    }

    private var sidebar: some View {
        let options = server.guidedWorkflows
        return VStack(alignment: .leading, spacing: 10) {
            Group {
                if client.servers.count > 1 {
                    Menu {
                        ForEach(client.servers) { other in Button(other.name) { switchServer(other) } }
                    } label: { providerName }
                    .menuStyle(.borderlessButton)
                } else {
                    providerName
                }
            }
            .padding(.horizontal, 10).padding(.top, 13)
            HStack(spacing: 6) {
                Circle().fill(server.isConnected ? StudioTheme.meterGreen : StudioTheme.soloYellow).frame(width: 6, height: 6)
                Text(server.isConnected ? "Connected" : "Check connection").foregroundStyle(StudioTheme.textSecondary)
            }.font(StudioTheme.captionFont).padding(.leading, 11)
            Divider().padding(.vertical, 5)
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(options) { item in
                        let selected = item.id == workflow.id
                        Button { if !selected { choose(item) } } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.kind.icon).font(.system(size: 15)).frame(width: 22)
                                    .foregroundStyle(selected ? StudioTheme.auditionCyan : StudioTheme.textSecondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title).font(StudioTheme.titleFont)
                                    if options.filter({ $0.title == item.title }).count > 1 {
                                        Text(item.tool.actionTitle).font(StudioTheme.captionFont).lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 11).frame(minHeight: 43)
                            .background(selected ? StudioTheme.auditionCyan.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                        .help(item.tool.actionTitle)
                    }
                }
            }
            Divider()
            Button(action: browse) {
                HStack {
                    Label("All tools", systemImage: "slider.horizontal.3")
                    Spacer()
                    Text("\(server.actions.count)").monospacedDigit()
                    Image(systemName: "chevron.right").font(StudioTheme.captionFont)
                }.padding(10).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(StudioTheme.textSecondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 9).frame(width: 224)
        .background(StudioTheme.bgPanel)
    }
}

private struct MCPVoiceField: View {
    let field: MCPParsedField
    let workflow: MCPGuidedWorkflow
    let server: MCPServerConfig
    let client: MCPClientManager
    @Binding var value: String
    @State private var choosing = false
    @State private var selected: MCPWorkflowChoice?

    var body: some View {
        let local = workflow.tool.workflowKey == "saytts"
        let lookup = server.voiceLookup
        VStack(alignment: .leading, spacing: 7) {
            Text("Voice").font(StudioTheme.titleFont)
            HStack {
                if let selected, (field.workflowKey == "voicename" ? selected.name : selected.id) == value {
                    Label(selected.name, systemImage: "person.wave.2")
                    Button { value = ""; self.selected = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear voice")
                    Spacer()
                } else {
                    TextField(field.required ? "Choose a voice or enter its ID" : "Provider default", text: $value)
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                }
                if local || lookup != nil {
                    Button("Choose voice…") { choosing = true }
                        .popover(isPresented: $choosing) {
                            MCPVoiceList(server: server, client: client, lookup: lookup) { item in
                                selected = item
                                value = field.workflowKey == "voicename" ? item.name : item.id
                                choosing = false
                            }
                        }
                }
            }
        }
    }
}

private struct MCPVoiceList: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    let lookup: MCPToolSpec?
    let choose: (MCPWorkflowChoice) -> Void
    @State private var search = ""
    @State private var items: [MCPWorkflowChoice] = []
    @State private var error = ""
    @State private var loading = false
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose a voice").font(StudioTheme.titleFont)
            HStack {
                TextField("Search voices", text: $search).onSubmit { refresh += 1 }
                if lookup != nil { Button("Search") { refresh += 1 }.disabled(loading) }
            }
            if loading { ProgressView("Loading voices…").controlSize(.small) }
            if !error.isEmpty { Text(error).foregroundStyle(StudioTheme.textSecondary).lineLimit(4) }
            let matches = items.filter { search.isEmpty || "\($0.name) \($0.detail) \($0.id)".localizedCaseInsensitiveContains(search) }
            if matches.isEmpty && !loading && error.isEmpty { Text("No matching voices.").foregroundStyle(StudioTheme.textMuted) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(matches) { item in
                        Button { choose(item) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).font(StudioTheme.titleFont)
                                Text(item.detail.isEmpty ? item.id : item.detail).lineLimit(2)
                                    .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(height: 230)
        }
        .padding(14).frame(width: 335)
        .task(id: refresh) {
            loading = true
            error = ""
            defer { loading = false }
            guard let lookup else {
                var names = Set<String>()
                items = AVSpeechSynthesisVoice.speechVoices().filter { names.insert($0.name).inserted }
                    .map { MCPWorkflowChoice(id: $0.name, name: $0.name, detail: $0.language, version: nil) }
                    .sorted { $0.name < $1.name }
                return
            }
            let key = MCPAudioIntelligence.parseFields(for: lookup).first { MCPWorkflowLookup.queryKeys.contains($0.workflowKey) }
            if key?.required == true && search.isEmpty { error = "Enter a voice name and press Search."; return }
            do {
                let data = try await client.lookUp(lookup, on: server, values: key.map { [$0.name: search] } ?? [:])
                items = MCPWorkflowLookup.choices(data, voices: true)
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}
