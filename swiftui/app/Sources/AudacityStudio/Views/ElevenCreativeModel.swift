import SwiftUI

/// Ask the connected workspace which audio models it supports. Model choices
/// change between regions and generations, so don't bake model IDs into drafts.
struct ElevenCreativeModel: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    let workflow: MCPGuidedWorkflow
    let node: String
    @Binding var values: [String: String]
    @State private var types: [String: Any] = [:]
    @State private var loading = false
    @State private var error = ""
    @State private var retry = 0

    private var model: Binding<String> {
        Binding(get: { values["model_id"] ?? "" }, set: { values["model_id"] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if workflow.isCreativeFlow {
                Picker("Create", selection: Binding(get: { node }, set: { next in
                    guard next != node else { return }
                    values["model_id"] = nil
                    values["model_parameters"] = nil
                    values["node_type"] = next
                })) {
                    ForEach(workflow.audioNodes, id: \.self) { item in
                        Text(item == "music" ? "Music" : "Sound effect").tag(item)
                    }
                }.pickerStyle(.segmented).frame(maxWidth: 365)
            }
            HStack {
                Text("Model").font(StudioTheme.titleFont)
                TextField("Model ID", text: model).textFieldStyle(.roundedBorder)
                if loading {
                    ProgressView().controlSize(.small)
                } else if let tool, server.isConnected {
                    Button("Use recommended") { values["model_id"] = nil; retry += 1 }
                        .help("Use the default model for this workspace from \(tool.displayName)")
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(StudioTheme.soloYellow) }
            if workflow.tool.name == "creative_transcribe_audio" {
                Text("Use More options to specify the ElevenLabs flow and the audio node to transcribe.")
                    .foregroundStyle(StudioTheme.textSecondary)
            }
        }
        .task(id: [node, String(retry)]) {
            if workflow.isCreativeFlow { values["node_type"] = node }
            error = ""
            guard model.wrappedValue.isEmpty, server.isConnected, let tool else { return }
            loading = true
            defer { loading = false }
            do {
                if types.isEmpty { types = try await client.lookUp(tool, on: server, values: [:]) }
                try Task.checkCancellation()
                guard model.wrappedValue.isEmpty else { return }
                if let id = MCPGuidedWorkflow.suggestedModel(types, node: node) {
                    model.wrappedValue = id
                } else {
                    error = "No recommended model was returned. Enter a model ID from ElevenLabs."
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    private var tool: MCPToolSpec? { server.cachedTools.first { $0.name == "creative_get_flow_node_types" } }
}
