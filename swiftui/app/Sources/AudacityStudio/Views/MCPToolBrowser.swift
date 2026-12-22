import SwiftUI

struct MCPToolBrowser: View {
    let server: MCPServerConfig
    let selection: String?
    let query: String
    let select: (MCPToolSpec) -> Void
    let reload: () -> Void

    @State private var section = "All"

    private func section(for entry: MCPToolSpec) -> String {
        switch entry.source {
        case .prompt: "Prompts"
        case .resource, .template: "Resources"
        case nil: "Tools"
        }
    }

    var body: some View {
        let available = Set(server.actions.map(section(for:)))
        let sections = ["Tools", "Prompts", "Resources"].filter(available.contains)
        let matches = server.actions.filter { action in
            (section == "All" || !available.contains(section) || section(for: action) == section) && action.matches(query)
        }
        let groups = Dictionary(grouping: matches, by: \.group)
        if sections.count > 1 {
            Picker("Browse", selection: $section) {
                Text("All").tag("All")
                ForEach(sections, id: \.self) { item in Text(item).tag(item) }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.small)
            .padding(.horizontal, 10).padding(.bottom, 5)
        }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if matches.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            if server.actions.isEmpty {
                                Text("No actions loaded yet.")
                                Button("Load actions", action: reload)
                            } else {
                                Text("No matching actions")
                                Text("Try another word or clear the search.")
                                    .foregroundStyle(StudioTheme.textSecondary)
                            }
                        }.padding(12)
                    }
                    ForEach(MCPToolGroup.allCases, id: \.self) { group in
                        if let tools = groups[group] {
                            HStack {
                                Label(group.rawValue, systemImage: group.symbol)
                                Spacer()
                                Text("\(tools.count)").monospacedDigit()
                            }
                            .font(StudioTheme.captionFont.weight(.semibold))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 4)
                            ForEach(tools) { tool in
                                Button { select(tool) } label: {
                                    HStack(spacing: 5) {
                                        Text(tool.actionTitle).lineLimit(2).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        if selection == tool.id {
                                            Image(systemName: "chevron.right").font(.caption2)
                                        }
                                    }
                                    .foregroundStyle(selection == tool.id ? .white : StudioTheme.textPrimary)
                                    .padding(.horizontal, 9).padding(.vertical, 7)
                                    .background(selection == tool.id ? StudioTheme.auditionBlue.opacity(0.38) : .clear,
                                                in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selection == tool.id ? .isSelected : [])
                                .help(tool.guidance.isEmpty ? tool.name : tool.guidance)
                                .id(tool.id)
                            }
                        }
                    }
                }
                .font(StudioTheme.controlFont)
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
            .onAppear { if let selection { proxy.scrollTo(selection, anchor: .center) } }
            .onChange(of: section) { _, _ in
                if let first = MCPToolGroup.allCases.compactMap({ groups[$0]?.first }).first {
                    select(first)
                }
            }
            .onChange(of: query) { _, _ in
                if let first = MCPToolGroup.allCases.compactMap({ groups[$0]?.first }).first {
                    proxy.scrollTo(first.id, anchor: .top)
                }
            }
        }
    }
}

struct MCPActionHeading: View {
    let tool: MCPToolSpec
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(tool.actionTitle).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)
            if !tool.guidance.isEmpty {
                Text(tool.guidance).lineLimit(expanded ? nil : 3)
                    .foregroundStyle(StudioTheme.textSecondary)
            }
            DisclosureGroup(tool.source == nil ? "Tool details" : "Details", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tool.name).font(StudioTheme.valueFont)
                    if !tool.description.isEmpty && tool.guidance != tool.description {
                        Text(tool.description).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(StudioTheme.textSecondary)
                .textSelection(.enabled).padding(.vertical, 6)
            }
            .font(StudioTheme.captionFont)
        }
        .font(StudioTheme.controlFont)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Global search uses only the local catalog. Choosing a match opens its
/// provider's form and never contacts the server by itself.
struct MCPProviderSearch: View {
    let servers: [MCPServerConfig]
    let query: String
    let selectedServer: String?
    let selectedAction: String?
    let select: (MCPServerConfig, MCPToolSpec) -> Void

    var body: some View {
        let groups = servers.compactMap { server -> Group? in
            let matches = server.matchingActions(query)
            return matches.isEmpty ? nil : Group(server: server, matches: matches)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if groups.isEmpty {
                    Text("No matching actions in your providers.").foregroundStyle(StudioTheme.textSecondary).padding(10)
                }
                ForEach(groups) { group in
                    HStack {
                        Text(group.server.name).lineLimit(1)
                        Spacer()
                        Text("\(group.matches.count)").monospacedDigit()
                    }
                    .font(StudioTheme.captionFont.weight(.semibold)).foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 8).padding(.top, 10)
                    ForEach(group.matches) { tool in
                        let active = selectedServer == group.id && selectedAction == tool.id
                        Button { select(group.server, tool) } label: {
                            HStack {
                                Image(systemName: tool.group.symbol).frame(width: 16)
                                Text(tool.actionTitle).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(8)
                            .background(active ? StudioTheme.auditionBlue.opacity(0.38) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(tool.guidance)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 8).font(StudioTheme.controlFont)
        }
        .id(query)
    }

    private struct Group: Identifiable {
        let server: MCPServerConfig
        let matches: [MCPToolSpec]
        var id: String { server.id }
    }
}
