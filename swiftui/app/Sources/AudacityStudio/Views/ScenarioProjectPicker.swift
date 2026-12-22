import SwiftUI

/// Scenario's schema marks these IDs optional for API keys, but the same
/// endpoints require both for OAuth. Only retain names and identifiers.
struct ScenarioProjectPicker: View {
    let server: MCPServerConfig
    let client: MCPClientManager
    @Binding var values: [String: String]
    @State private var teams: [Choice] = []
    @State private var projects: [Choice] = []
    @State private var pending = false
    @State private var message = ""
    @State private var request = 0

    struct Choice: Identifiable {
        let id: String
        let name: String

        static func parse(_ result: [String: Any], key: String) -> [Choice] {
            let rows = SunoClip.payload(result)[key] as? [[String: Any]] ?? []
            var seen = Set<String>()
            return rows.compactMap { row in
                guard let id = row["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
                return Choice(id: id, name: row["name"] as? String ?? id)
            }
        }
    }

    private var team: String { values["team_id"] ?? "" }
    private var project: String { values["project_id"] ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if teams.isEmpty {
                    Label(project.isEmpty ? "Choose a Scenario project to get started." : "Project · \(project)",
                          systemImage: "folder").lineLimit(1)
                    Spacer()
                    Button(project.isEmpty ? "Choose project…" : "Change project…") { request += 1 }
                        .disabled(pending || !server.isConnected)
                } else {
                    Picker("Team", selection: Binding(get: { team }, set: { new in
                        guard new != team else { return }
                        projects = []
                        values["project_id"] = nil
                        values["team_id"] = new
                        request += 1
                    })) {
                        Text("Choose team").tag("")
                        ForEach(teams) { Text($0.name).tag($0.id) }
                    }
                    Picker("Project", selection: Binding(get: { project }, set: { values["project_id"] = $0 })) {
                        Text("Choose project").tag("")
                        ForEach(projects) { Text($0.name).tag($0.id) }
                    }.disabled(projects.isEmpty)
                    Button { request += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Reload teams and projects")
                }
                if pending { ProgressView().controlSize(.small) }
            }.disabled(pending)
            if !message.isEmpty {
                Text(message).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.soloYellow)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 13).background(StudioTheme.bgHeader)
        .task(id: request) {
            guard request > 0 else { return }
            let current = request
            pending = true
            defer { if current == request { pending = false } }
            message = ""
            do {
                let list = try await fetch("teams", arguments: [:])
                try Task.checkCancellation()
                teams = list
                if !list.contains(where: { $0.id == team }) {
                    values["team_id"] = list.count == 1 ? list[0].id : nil
                    values["project_id"] = nil
                    projects = []
                }
                if list.isEmpty { message = "No Scenario teams were returned." }
                guard !team.isEmpty else { return }
                let found = try await fetch("projects", arguments: ["team_id": team])
                try Task.checkCancellation()
                projects = found
                if !found.contains(where: { $0.id == project }) {
                    values["project_id"] = found.count == 1 ? found[0].id : nil
                }
                if found.isEmpty { message = "This team has no available projects." }
            } catch is CancellationError {} catch { message = error.localizedDescription }
        }
    }

    private func fetch(_ key: String, arguments: [String: String]) async throws -> [Choice] {
        guard let tool = server.cachedTools.first(where: { $0.name == "\(key)_list" }) else {
            throw MCPActionError("Refresh Scenario in Connect to load the project list.")
        }
        let result = try await client.lookUp(tool, on: server, values: arguments)
        return Choice.parse(result, key: key)
    }
}
