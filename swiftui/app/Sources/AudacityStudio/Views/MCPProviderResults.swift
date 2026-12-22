import SwiftUI
import AppKit

struct MCPProviderResults: View {
    let job: MCPRunJob
    let read: (MCPToolSpec) -> Void

    var body: some View {
        ForEach(job.resourceLinks) { link in
            HStack {
                Label(link.actionTitle, systemImage: "doc.viewfinder")
                    .font(StudioTheme.titleFont).lineLimit(2)
                Spacer()
                Button("Open resource") { read(link) }
            }
            .padding(10).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
        }
        ForEach(job.files) { file in
            VStack(alignment: .leading, spacing: 9) {
                if file.isImage, let image = NSImage(contentsOf: file.url) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                        .accessibilityLabel(file.name)
                }
                HStack {
                    Label(file.name, systemImage: file.isImage ? "photo" : "doc")
                        .font(StudioTheme.titleFont).lineLimit(1)
                    Text(file.mimeType).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    Button("Save as…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = file.name
                        guard panel.runModal() == .OK, let target = panel.url else { return }
                        do { try Data(contentsOf: file.url, options: .mappedIfSafe).write(to: target, options: .atomic) }
                        catch { NSAlert(error: error).runModal() }
                    }
                }
            }
            .padding(10).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

struct MCPNextStepButton: View {
    let servers: [MCPServerConfig]
    let audio: Bool
    let select: (MCPServerConfig, MCPToolSpec, MCPParsedField) -> Void
    @State private var visible = false
    var body: some View {
        Button("Use in…") { visible = true }
            .controlSize(.small)
            .popover(isPresented: $visible, arrowEdge: .bottom) {
                MCPDestinationPicker(choices: MCPDestination.choices(servers, audio: audio), audio: audio) { item in
                    visible = false
                    select(item.server, item.tool, item.field)
                }
            }
    }
}

private struct MCPDestinationPicker: View {
    let choices: [MCPDestination]
    let audio: Bool
    let select: (MCPDestination) -> Void
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(audio ? "Use audio in another tool" : "Use text in another tool")
                .font(StudioTheme.titleFont)
            Text("Review the next step before sending anything.")
                .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
            TextField("Search providers and actions", text: $filter)
            let matches = choices.filter { filter.isEmpty || $0.server.name.localizedCaseInsensitiveContains(filter) || $0.tool.matches(filter) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if matches.isEmpty {
                        Text(choices.isEmpty ? "No connected tools accept this input yet." : "No matching actions.")
                            .foregroundStyle(StudioTheme.textSecondary).padding(.top, 12)
                    }
                    ForEach(matches) { item in
                        Button {
                            select(item)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.tool.actionTitle).lineLimit(2)
                                    Text("\(item.server.name) · \(item.field.title)")
                                        .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .padding(8).contentShape(Rectangle())
                            .background(StudioTheme.bgVoid.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: min(268, max(64, CGFloat(matches.count) * 55)))
        }
        .font(StudioTheme.controlFont).padding(14).frame(width: 342)
    }
}

struct MCPSuggestionsButton: View {
    let provider: String
    let load: () async throws -> [String]
    let choose: (String) -> Void
    @State private var visible = false

    var body: some View {
        Button("Suggestions…") { visible = true }
            .controlSize(.small)
            .help("Ask \(provider) for suggestions using the values in this form.")
            .popover(isPresented: $visible) {
                MCPProviderSuggestions(provider: provider, load: load) { value in
                    visible = false
                    choose(value)
                }
            }
    }
}

private struct MCPProviderSuggestions: View {
    let provider: String
    let load: () async throws -> [String]
    let choose: (String) -> Void
    @State private var suggestions: [String]?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Suggestions from \(provider)").font(StudioTheme.titleFont)
            if let message {
                Text(message).foregroundStyle(StudioTheme.soloYellow)
            } else if let suggestions {
                if suggestions.isEmpty {
                    Text("No matches. Try entering a few characters first.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(suggestions, id: \.self) { value in
                                Button {
                                    choose(value)
                                } label: {
                                    Text(value).frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(6).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(height: min(220, CGFloat(suggestions.count * 31)))
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(14).font(StudioTheme.controlFont).frame(width: 280)
        .task {
            do {
                let items = try await load()
                try Task.checkCancellation()
                suggestions = items
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
