import SwiftUI

/// Search stays next to the model picker. Selecting a match prepares a draft,
/// and only the separate Run button starts work on the provider.
struct MCPModelBrowser: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    let workflow: MCPGuidedWorkflow
    @Binding var query: String
    let project: [String: String]
    @State private var publicModels = true
    let select: (MCPGuidedWorkflow, [String: String]) -> Void
    let browse: () -> Void
    @State private var choices: [MCPWorkflowChoice] = []
    @State private var request = 0
    @State private var loading = false
    @State private var summary = ""
    @State private var message = ""
    @State private var rawText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(workflow.title).font(.system(size: 23, weight: .semibold))
            Text("Search \(server.name) for an audio task, then choose a model to set up.")
                .foregroundStyle(StudioTheme.textSecondary)
            HStack {
                TextField("Try voice isolation or instrumental music", text: $query)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .onSubmit { if !loading { request += 1 } }
                Button("Search") { request += 1 }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(loading || !server.isConnected)
            }
            if server.workflowProvider == "scenario", workflow.fields.contains(where: { $0.name == "public" }) {
                Picker("Catalog", selection: $publicModels) {
                    Text("Public models").tag(true)
                    Text("Project models").tag(false)
                }
                .pickerStyle(.segmented).frame(maxWidth: 350).disabled(loading)
                .onChange(of: publicModels) { _, _ in
                    choices = []
                    if !query.isEmpty { request += 1 }
                }
            }
            HStack(spacing: 8) {
                ForEach(["Stem separation", "Voiceover", "Transcription", "Sound effects"], id: \.self) { term in
                    Button(term) { query = term; request += 1 }.disabled(loading || !server.isConnected)
                }
            }
            Divider()
            if loading {
                ProgressView("Searching \(server.name)…").controlSize(.small)
            } else if !message.isEmpty {
                Text(message).foregroundStyle(StudioTheme.textSecondary).textSelection(.enabled)
                if !rawText.isEmpty { ScrollView { Text(rawText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }
                Button("Open full search form", action: browse)
            } else if !choices.isEmpty {
                Text(summary).font(StudioTheme.titleFont).lineLimit(1)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(choices) { choice in
                            row(choice)
                            Divider()
                        }
                    }
                }
            } else {
                Label("Choose a suggestion or enter a search above. Selecting a model won’t start a run.", systemImage: "magnifyingglass")
                    .foregroundStyle(StudioTheme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(28)
        .task(id: request) {
            guard request > 0, server.isConnected, let field = workflow.queryField else { return }
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            choices = []
            message = ""
            rawText = ""
            guard !term.isEmpty else { message = "Enter a search or select an audio task."; return }
            loading = true
            defer { loading = false }
            do {
                var values = project
                values[field.name] = term
                if server.workflowProvider == "scenario" { values["public"] = String(publicModels) }
                let result = try await client.lookUp(workflow.tool, on: server, values: values)
                choices = MCPWorkflowLookup.choices(result, voices: false)
                summary = "\(choices.count) \(choices.count == 1 ? "match" : "matches") for “\(term)”"
                if choices.isEmpty {
                    rawText = MCPWorkflowLookup.readableText(result)
                    message = "No selectable models for “\(term)”. Try a different search."
                }
            } catch is CancellationError {} catch { message = error.localizedDescription }
        }
    }

    private func row(_ item: MCPWorkflowChoice) -> some View {
        let run = server.guidedWorkflows.first { $0.kind == .runModel && $0.modelValues(item) != nil }
        return HStack(spacing: 15) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(StudioTheme.titleFont)
                if !item.detail.isEmpty {
                    Text(item.detail).lineLimit(2).foregroundStyle(StudioTheme.textSecondary)
                }
                if item.name != item.id {
                    Text(item.id).font(StudioTheme.captionFont.monospaced()).foregroundStyle(StudioTheme.textMuted)
                        .lineLimit(1).textSelection(.enabled)
                }
            }
            Spacer()
            if let run, let values = run.modelValues(item) {
                Button("Set up") { select(run, values) }.accessibilityLabel("Set up \(item.name)")
            } else {
                Button("Copy model ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.id, forType: .string)
                }
            }
        }.padding(.vertical, 2)
    }
}

struct MCPModelControls: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    let workflow: MCPGuidedWorkflow
    let key: MCPParsedField
    @Binding var model: String
    let project: [String: String]
    @Binding var setup: MCPModelSetup?
    @Binding var loadSelected: Bool
    @Binding var fetching: Bool
    @State private var pending: MCPToolSpec?
    @State private var price = ""
    @State private var error = ""
    @State private var request = 0

    var body: some View {
        let schema = server.schemaTool(for: workflow.kind)
        let pricing = workflow.kind == .runModel ? server.pricingTool : nil
        VStack(alignment: .leading, spacing: 8) {
            Text(workflow.kind == .workflow ? "Workflow" : key.workflowKey == "version" ? "Model version" : "Model")
                .font(StudioTheme.titleFont)
            HStack {
                TextField(key.title, text: $model).textFieldStyle(.roundedBorder).controlSize(.large)
                if let schema, workflow.inputField != nil {
                    Button("Load inputs") { pending = schema; request += 1 }
                        .disabled(disabled)
                }
                if let pricing {
                    Button("Check price") { pending = pricing; request += 1 }
                        .disabled(disabled)
                }
            }
            if pending != nil { ProgressView("Checking \(server.name)…").controlSize(.small) }
            if !error.isEmpty { Text(error).foregroundStyle(StudioTheme.soloYellow).textSelection(.enabled) }
            if !price.isEmpty { Text(price).foregroundStyle(StudioTheme.textSecondary).textSelection(.enabled) }
            if schema != nil, let input = workflow.inputField, input.objectFields.isEmpty, setup == nil, pending == nil {
                Text("Load this model’s controls before running. You can also enter custom inputs below.")
                    .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
            }
        }
        .onChange(of: pending, initial: true) { _, value in fetching = value != nil }
        .onDisappear { fetching = false }
        .onChange(of: model) { _, _ in
            setup = nil
            pending = nil
            price = ""
            error = ""
            request += 1
        }
        .task(id: request) {
            if request == 0 && loadSelected {
                loadSelected = false
                if let schema, workflow.inputField != nil, !disabled { pending = schema }
            }
            guard let tool = pending else { return }
            let selected = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestID = request
            defer { if requestID == request { pending = nil } }
            error = ""
            let keys = MCPWorkflowLookup.modelKeys + ["workflow", "workflowid", "id"]
            let fields = MCPAudioIntelligence.parseFields(for: tool)
            guard let field = fields.first(where: { keys.contains($0.workflowKey) }) else {
                error = "Open All tools to use \(tool.actionTitle)."
                return
            }
            var values = project
            values[field.name] = selected
            if let owner = fields.first(where: { $0.workflowKey == "owner" }) {
                let parts = selected.split(separator: "/", maxSplits: 1)
                guard parts.count == 2 else { error = "Include the owner and model name, separated by /."; return }
                values[owner.name] = String(parts[0])
                values[field.name] = String(parts[1])
            }
            do {
                let result = try await client.lookUp(tool, on: server, values: values)
                guard requestID == request else { return }
                if tool == pricing {
                    price = MCPWorkflowLookup.readableText(result)
                    if price.isEmpty { error = "No pricing details were returned." }
                } else {
                    setup = try MCPModelSetup(serverID: server.id, workflow: workflow, model: selected, result: result)
                }
            } catch is CancellationError {} catch { if requestID == request { self.error = error.localizedDescription } }
        }
    }

    private var disabled: Bool {
        pending != nil || !server.isConnected || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
