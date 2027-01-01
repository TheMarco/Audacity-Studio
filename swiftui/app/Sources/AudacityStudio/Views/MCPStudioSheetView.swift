import SwiftUI
import AppKit

// ============================================================================
// AI & MCP Studio (NeuralChroma-Grade Universal Audio MCP Client UI)
// Connect any Audio Generation / Processing MCP (HTTP, SSE, stdio, OAuth 2.1)
// ============================================================================

#if canImport(NeuralHub)
import NeuralHub
#endif
struct MCPStudioSheetView: View {
    @State private var hubReport = ""
    @Bindable var store: StudioStore
    @Bindable var mcp: MCPClientManager
    @Environment(\.dismiss) private var dismiss

    enum StudioTab: String, CaseIterable {
        case connect = "Connect"
        case tools   = "Browse"
        case results = "Results"
    }

    @State private var activeTab: StudioTab = .connect
    @State private var selectedServerId: String? = nil
    @State private var selectedActionID: String = ""
    @State private var allTools = false
    @State private var preparedFromResult = false
    @State private var modelSetup: MCPModelSetup?
    @State private var loadSelectedModel = false
    private struct WorkflowDraft {
        var values: [String: String]
        var numbers: [String: String]
        var flags: [String: Bool]
        var audio: [String: MCPAudioFieldBinding]
        var setup: MCPModelSetup?
    }
    @State private var workflowDrafts: [[String]: WorkflowDraft] = [:]
    @State private var sunoKind: SunoKind = .song
    @State private var sunoDrafts: [SunoKind: SunoDraft] = [:]
    @State private var toolFilter: String = ""
    @State private var showOptions = false
    @State private var rawJsonMode: Bool = false
    @State private var rawJsonArgs: String = "{\n}"

    // Dynamic form state for selected tool
    @State private var stringValues: [String: String] = [:]
    @State private var numberValues: [String: String] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var audioBindings: [String: MCPAudioFieldBinding] = [:]

    // Connect / Marketplace state
    @State private var selectedCategory: AudioMCPCategory = .all
    @State private var providerApiKeys: [String: String] = [:]
    @State private var customName: String = ""
    @State private var customTransport: MCPTransportKind = .http
    @State private var customUrl: String = ""
    @State private var customAuthHeaderKey: String = "Authorization"
    @State private var customAuthHeaderVal: String = ""
    @State private var customCommand: String = ""
    @State private var customArgsText: String = ""
    @State private var customEnvText: String = ""
    @State private var showPasteJsonBox: Bool = false
    @State private var pasteJsonText: String = ""
    @State private var bannerMessage: (isError: Bool, text: String)? = nil
    @State private var authHintServerId: String? = nil

    // Inline Edit Server state
    @State private var editingServerId: String? = nil
    @State private var editName: String = ""
    @State private var editUrl: String = ""
    @State private var editHeaderKey: String = "Authorization"
    @State private var editHeaderVal: String = ""
    @State private var editCommand: String = ""
    @State private var editArgsText: String = ""
    @State private var editEnvText: String = ""
    @State private var editTimeout: Int = 180

    private var selectedServer: MCPServerConfig? {
        if let id = selectedServerId, let s = mcp.servers.first(where: { $0.id == id }) { return s }
        return mcp.servers.first
    }

    private var selectedTool: MCPToolSpec? {
        guard let srv = selectedServer else { return nil }
        if let found = srv.actions.first(where: { $0.id == selectedActionID }) {
            if let setup = modelSetup, setup.applies(server: srv, tool: found, values: stringValues) { return setup.form }
            return found
        }
        return srv.preferredTool
    }

    private var guided: MCPGuidedWorkflow? {
        guard !allTools, let server = selectedServer, !server.offersSunoCreation else { return nil }
        return server.guidedWorkflows.first { $0.id == selectedActionID }
    }

    private var runningJobCount: Int {
        mcp.jobs.filter { $0.status == .running }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            #if canImport(NeuralHub)
            if activeTab == .connect {
                HStack {
                    Button("Create in Neural Hub…") { store.createHubTake() }
                        .disabled(store.creatingInHub || store.telemetry.hasRecordingTake)
                    HubConnectionsButton(compact: true)
                    Button("Check compatibility") {
                        let file = StudioStore.appSupportDir.appendingPathComponent("mcp-servers.json")
                        Task {
                            do { hubReport = try await NeuralHub.inspectAudio(file) }
                            catch { hubReport = "Saved servers are missing or unreadable. No changes made." }
                        }
                    }
                    Text(hubReport).font(.caption)
                }.padding(8)
            }
            #endif
            Divider().overlay(StudioTheme.borderSubtle)

            if let b = bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: b.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(b.isError ? StudioTheme.recordRed : StudioTheme.meterGreen)
                    Text(b.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    if let authSrvId = authHintServerId {
                        Button("Sign in with OAuth") {
                            Task { await triggerOAuthSignIn(serverId: authSrvId) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(StudioTheme.auditionBlue)
                    }
                    Button { bannerMessage = nil; authHintServerId = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(b.isError ? StudioTheme.recordRed.opacity(0.16) : StudioTheme.meterGreen.opacity(0.14))
            }

            Group {
                switch activeTab {
                case .connect: connectTabView
                case .tools:
                    if let server = selectedServer, server.offersSunoCreation && !allTools {
                        SunoComposer(
                            server: server, servers: mcp.servers,
                            kind: $sunoKind, drafts: $sunoDrafts,
                            busy: mcp.jobs.contains { $0.serverId == server.id && $0.status == .running &&
                                ["audio-create", "sounds-create"].contains($0.toolName) },
                            selectServer: { other in
                                selectedServerId = other.id
                                selectDefaultTool(for: other)
                            },
                            showTools: { allTools = true },
                            showResults: { activeTab = .results },
                            recentSongs: { startSuno(.library, server: server) },
                            generate: { kind, draft in createWithSuno(server, kind: kind, draft: draft) }
                        )
                    } else if let server = selectedServer, let task = guided {
                        MCPGuidedStudio(server: server, client: mcp, workflow: task,
                            values: $stringValues, setup: $modelSetup, loadSelectedModel: $loadSelectedModel,
                            fromResult: preparedFromResult,
                            switchServer: { other in
                                selectedServerId = other.id
                                selectDefaultTool(for: other)
                            }, choose: { item in
                                changeWorkflow(server, from: task, to: item)
                            }, prepareModel: { item, initial in
                                changeWorkflow(server, from: task, to: item)
                                if let key = item.lookupKey, stringValues[key.name] != initial[key.name] {
                                    modelSetup = nil
                                    if let input = item.inputField { stringValues[input.name] = nil }
                                }
                                stringValues.merge(initial) { _, new in new }
                                loadSelectedModel = modelSetup == nil && item.inputField?.objectFields.isEmpty == true
                            }, browse: { allTools = true },
                            run: { executeSelectedTool(server: server, tool: selectedTool ?? task.tool) },
                            editor: { field in fieldEditorView(field: field, server: server) })
                            .id(server.id)
                    } else {
                        useToolsTabView
                    }
                case .results: resultsTabView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 960, height: 660)
        .background(StudioTheme.bgCanvas)
        .onAppear {
            if let firstConnected = mcp.servers.first(where: { $0.offersSunoCreation && $0.isConnected })
                ?? mcp.servers.first(where: { !$0.actions.isEmpty }) {
                selectedServerId = firstConnected.id
                selectDefaultTool(for: firstConnected)
                activeTab = .tools
            } else if let first = mcp.servers.first {
                selectedServerId = first.id
            }
        }
        .onChange(of: activeTab) { _, tab in
            if tab != .results { mcp.stopAudition() }
        }
        .onDisappear {
            mcp.stopAudition()
            for session in mcp.stemSessions.values { session.cancel() }
        }
        .alert("Connection not saved", isPresented: Binding(
            get: { mcp.credentialError != nil },
            set: { if !$0 { mcp.credentialError = nil } }
        )) { Button("OK") { mcp.credentialError = nil } } message: {
            Text(mcp.credentialError ?? "")
        }
        .onChange(of: mcp.auditionError) { _, err in
            if let err, !err.isEmpty {
                bannerMessage = (true, err)
            }
        }
        .sheet(isPresented: Binding(
            get: { editingServerId != nil },
            set: { if !$0 { editingServerId = nil } }
        )) {
            editServerSheet
        }
    }

    // MARK: - Top Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.36, green: 0.39, blue: 0.98), Color(red: 0.16, green: 0.68, blue: 0.86)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 30, height: 30)
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("AI & MCP Studio")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Text(guided != nil ? "Choose a task and review the result before adding it to your session." : selectedServer?.offersSunoCreation == true && !allTools ? "Create music and sounds with Suno." : "Browse tools, prompts and resources from your providers.")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.textMuted)
            }

            Spacer()

            // Workspace navigation
            HStack(spacing: 2) {
                tabPill(.connect, label: "Connect (\(mcp.servers.count))")
                tabPill(.tools, label: guided != nil ? "Studio" : selectedServer?.offersSunoCreation == true && !allTools ? "Create" : "Browse")
                tabPill(.results, label: runningJobCount > 0 ? "Results (\(runningJobCount) active)" : "Results (\(mcp.jobs.count))")
            }
            .padding(3)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(StudioTheme.bgHeader)
    }

    private func tabPill(_ tab: StudioTab, label: String) -> some View {
        let active = activeTab == tab
        return Button {
            if tab == .tools && activeTab == .tools && selectedServer?.offersSunoCreation == true { allTools = false }
            activeTab = tab
        } label: {
            Text(label)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(active ? Color.white.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 1. CONNECT TAB (Marketplace + Configured + Custom + Local App Scan)

    private var connectTabView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Configured MCP Servers
                if !mcp.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("CONFIGURED MCP SERVERS")
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(StudioTheme.textMuted)
                            Spacer()
                        }
                        ForEach(mcp.servers) { srv in
                            configuredServerRow(srv)
                        }
                    }
                }

                // Curated Audio MCP Marketplace
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("AUDIO MCP MARKETPLACE")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(StudioTheme.textMuted)
                        Spacer()
                        HStack(spacing: 4) {
                            ForEach(AudioMCPCategory.allCases) { cat in
                                let active = selectedCategory == cat
                                Button(cat.rawValue) { selectedCategory = cat }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(active ? StudioTheme.auditionBlue : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }

                    let filtered = AudioMCPCatalog.providers.filter { selectedCategory == .all || $0.category == selectedCategory }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(filtered) { p in
                            marketplaceCard(p)
                        }
                    }
                }

                // Add Any Custom MCP Server (HTTP/SSE or Local stdio)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("ADD ANY CUSTOM MCP SERVER")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(StudioTheme.textMuted)
                        Spacer()
                        Button {
                            mcp.scanLocalApps()
                            if mcp.discoveredLocal.isEmpty {
                                bannerMessage = (false, "No external MCP servers found in Claude Desktop, Cursor, Antigravity, or Windsurf configs.")
                            } else {
                                bannerMessage = (false, "Found \(mcp.discoveredLocal.count) MCP server(s) in your installed apps below.")
                            }
                        } label: {
                            Label("Scan Installed Apps", systemImage: "magnifyingglass")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            showPasteJsonBox.toggle()
                        } label: {
                            Label("Import mcpServers JSON", systemImage: "curlybraces")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if showPasteJsonBox {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Paste a Claude Desktop / Cursor / Antigravity `mcpServers` JSON snippet:")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textSecondary)
                            TextEditor(text: $pasteJsonText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .scrollContentBackground(.hidden)
                                .frame(height: 92)
                                .padding(6)
                                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioTheme.borderSubtle))
                            HStack {
                                Spacer()
                                Button("Import JSON Servers") {
                                    do {
                                        let imported = try MCPClientManager.parseMCPServersJson(pasteJsonText)
                                        guard !imported.isEmpty else {
                                            bannerMessage = (true, "No valid MCP server entries found in JSON.")
                                            return
                                        }
                                        for cfg in imported { guard mcp.upsertServer(cfg) != nil else { return } }
                                        pasteJsonText = ""
                                        showPasteJsonBox = false
                                        bannerMessage = (false, "Imported \(imported.count) MCP server(s). Click Connect to discover tools.")
                                    } catch {
                                        bannerMessage = (true, error.localizedDescription)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .tint(StudioTheme.auditionBlue)
                            }
                        }
                        .padding(10)
                        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 8))
                    }

                    // Discovered local app servers
                    if !mcp.discoveredLocal.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("DISCOVERED IN LOCAL APPS (\(mcp.discoveredLocal.count))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(StudioTheme.auditionCyan)
                            ForEach(mcp.discoveredLocal) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(item.config.name)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(StudioTheme.textPrimary)
                                            Text(item.sourceApp)
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(StudioTheme.auditionCyan.opacity(0.18), in: Capsule())
                                                .foregroundStyle(StudioTheme.auditionCyan)
                                        }
                                        Text(item.config.transport == .http ? item.config.url : "\(item.config.command) \(item.config.args.joined(separator: " "))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(StudioTheme.textMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Import & Connect") {
                                        guard let saved = mcp.upsertServer(item.config) else { return }
                                        selectedServerId = saved.id
                                        Task { await connectServer(saved.id, switchToToolsOnSuccess: true) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(8)
                                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .padding(10)
                        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 8))
                    }

                    // Manual Custom MCP form
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            TextField("Display Name (e.g., My Audio MCP)", text: $customName)
                                .textFieldStyle(.roundedBorder)
                            Picker("Transport", selection: $customTransport) {
                                ForEach(MCPTransportKind.allCases) { t in Text(t.label).tag(t) }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 280)
                        }

                        if customTransport == .http {
                            TextField("MCP Endpoint URL (e.g., https://api.example.com/mcp or .../sse)", text: $customUrl)
                                .textFieldStyle(.roundedBorder)
                            HStack(spacing: 8) {
                                TextField("Auth Header Name", text: $customAuthHeaderKey)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 170)
                                SecureField("Optional API Key / Bearer Token (leave blank for OAuth 2.1)", text: $customAuthHeaderVal)
                                    .textFieldStyle(.roundedBorder)
                            }
                        } else {
                            HStack(spacing: 8) {
                                TextField("Command (e.g., npx, uvx, python3)", text: $customCommand)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 190)
                                TextField("Arguments (supports quotes, e.g., -y my-audio-mcp)", text: $customArgsText)
                                    .textFieldStyle(.roundedBorder)
                            }
                            TextField("Optional Env Vars (KEY=VALUE, separated by commas or semicolons; stored in Keychain)", text: $customEnvText)
                                .textFieldStyle(.roundedBorder)
                        }

                        HStack {
                            Spacer()
                            Button("Add & Connect") {
                                var headers: [String: String] = [:]
                                let hk = customAuthHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                let hv = customAuthHeaderVal.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !hk.isEmpty && !hv.isEmpty { headers[hk] = hv }

                                let envMap = Self.parseEnvString(customEnvText)
                                let args = Self.parseShellArguments(customArgsText)
                                let name = customName.trimmingCharacters(in: .whitespacesAndNewlines)
                                let fallbackName = customTransport == .http
                                    ? (URL(string: customUrl)?.host ?? "Custom MCP")
                                    : customCommand
                                let cfg = MCPServerConfig(
                                    id: MCPServerConfig.sanitizedId(from: name.isEmpty ? fallbackName : name),
                                    name: name.isEmpty ? fallbackName : name,
                                    providerHint: "custom",
                                    transport: customTransport,
                                    enabled: true,
                                    url: customUrl,
                                    headers: headers,
                                    command: customCommand,
                                    args: args,
                                    env: envMap
                                )
                                guard let saved = mcp.upsertServer(cfg) else { return }
                                selectedServerId = saved.id
                                customName = ""; customUrl = ""; customAuthHeaderVal = ""; customCommand = ""; customArgsText = ""; customEnvText = ""
                                Task { await connectServer(saved.id, switchToToolsOnSuccess: true) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(StudioTheme.auditionBlue)
                            .disabled(customTransport == .http ? customUrl.trimmingCharacters(in: .whitespaces).isEmpty : customCommand.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    .padding(12)
                    .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                }
            }
            .padding(16)
        }
    }

    private func configuredServerRow(_ srv: MCPServerConfig) -> some View {
        let requiresOAuth = AudioMCPCatalog.requiresOAuth(srv)
        let busy = mcp.busyServerIds.contains(srv.id) || mcp.oauthInProgressServerId == srv.id
        return HStack(spacing: 10) {
            Circle()
                .fill(srv.isConnected ? StudioTheme.meterGreen : (srv.lastError != nil ? StudioTheme.recordRed : StudioTheme.textMuted))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(srv.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text(srv.transport == .http ? "HTTP" : "stdio")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(StudioTheme.textMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 3))
                    if srv.oauth?.isSignedIn == true {
                        Text("OAuth")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.meterGreen)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(StudioTheme.meterGreen.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                    }
                    if !srv.actions.isEmpty {
                        Text("\(srv.actions.count) actions")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(StudioTheme.auditionCyan)
                    }
                }
                Text(srv.lastError ?? srv.lastServerInfo ?? (srv.transport == .http ? srv.url : "\(srv.command) \(srv.args.joined(separator: " "))"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(srv.lastError != nil ? StudioTheme.recordRed : StudioTheme.textMuted)
                    .lineLimit(1)
            }

            Spacer()

            if busy {
                ProgressView().controlSize(.small)
            } else {
                if srv.transport == .http {
                    if srv.oauth?.isSignedIn == true {
                        Button("Sign Out") { mcp.signOutOAuth(serverId: srv.id) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else {
                        Button(requiresOAuth ? "Sign in with \(srv.name)" : "OAuth Sign In") {
                            Task { await triggerOAuthSignIn(serverId: srv.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if !requiresOAuth || srv.oauth?.isSignedIn == true {
                    Button(srv.actions.isEmpty ? "Connect" : "Refresh") {
                        Task { await connectServer(srv.id, switchToToolsOnSuccess: false) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !srv.actions.isEmpty {
                    Button("Open") {
                        selectedServerId = srv.id
                        selectDefaultTool(for: srv)
                        activeTab = .tools
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(StudioTheme.auditionBlue)
                }

                Button {
                    beginEditingServer(srv)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Edit Server Settings / API Key")

                Button {
                    mcp.deleteServer(id: srv.id)
                    if selectedServerId == srv.id { selectedServerId = mcp.servers.first?.id }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help("Delete Server")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
    }

    private func marketplaceCard(_ p: AudioMCPMarketplaceProvider) -> some View {
        let existing = mcp.servers.first(where: p.matches)
        let serverID = existing?.id ?? p.id
        let needsSignIn = p.requiresOAuth && existing?.oauth?.isSignedIn != true
        let accent = Color(
            red: Double((p.accentHex >> 16) & 0xFF) / 255.0,
            green: Double((p.accentHex >> 8) & 0xFF) / 255.0,
            blue: Double(p.accentHex & 0xFF) / 255.0
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(accent.opacity(0.2))
                        .frame(width: 32, height: 32)
                    Text(p.monogram)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(accent)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(p.name)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        if let ex = existing, ex.isConnected {
                            Text("Connected")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(StudioTheme.meterGreen)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(StudioTheme.meterGreen.opacity(0.15), in: Capsule())
                        }
                    }
                    Text(p.tagline)
                        .font(.system(size: 10.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Text(p.description)
                .font(StudioTheme.captionFont)
                .foregroundStyle(StudioTheme.textSecondary)
                .lineLimit(3, reservesSpace: true)

            // Capability pills
            HStack(spacing: 4) {
                ForEach(p.capabilities.prefix(4), id: \.self) { cap in
                    Text(cap)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                }
            }

            if !p.headerKey.isEmpty {
                HStack(spacing: 6) {
                    SecureField("API Key (\(p.placeholderKey)) — optional if using OAuth", text: Binding(
                        get: { providerApiKeys[p.id] ?? "" },
                        set: { providerApiKeys[p.id] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                    Button {
                        if let u = URL(string: p.setupURL) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Get API Key")
                }
            } else if !p.setupURL.isEmpty, let guide = URL(string: p.setupURL) {
                Link(destination: guide) {
                    Label("Setup guide", systemImage: "arrow.up.right.square")
                        .font(StudioTheme.captionFont)
                }
                .frame(height: 20)
            }

            HStack(spacing: 6) {
                Text(p.pricingSummary)
                    .font(.system(size: 10))
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
                Spacer()
                let isBusy = mcp.busyServerIds.contains(serverID) || mcp.oauthInProgressServerId == serverID
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                if p.supportsOAuth && (!p.requiresOAuth || needsSignIn) {
                    Button(needsSignIn ? "Sign in with \(p.name)" : "Sign in (OAuth)") {
                        guard let saved = mcp.addMarketplaceProvider(p, apiKey: providerApiKeys[p.id] ?? "") else { return }
                        selectedServerId = saved.id
                        Task { await triggerOAuthSignIn(serverId: saved.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(accent)
                    .disabled(isBusy)
                }
                if !needsSignIn {
                    Button(p.providerHint == StudioMacVoices.provider ? "Open Mac Voices" : existing != nil ? "Reconnect" : "Connect") {
                        guard let saved = mcp.addMarketplaceProvider(p, apiKey: providerApiKeys[p.id] ?? "") else { return }
                        selectedServerId = saved.id
                        providerApiKeys[p.id] = ""
                        Task { await connectServer(saved.id, switchToToolsOnSuccess: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
        }
        .padding(12)
        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
    }

    // MARK: - 2. USE TOOLS TAB (NeuralChroma-Style Split Layout + Audio Source Injection!)

    private var useToolsTabView: some View {
        Group {
            if mcp.servers.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "waveform.badge.plus")
                        .font(.system(size: 32))
                        .foregroundStyle(StudioTheme.textMuted)
                    Text("No MCP servers connected yet")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text("Choose a provider such as Suno or ElevenLabs in Connect, or add your own server.")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.textMuted)
                    Button("Go to Connect") { activeTab = .connect }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioTheme.auditionBlue)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    // Left Column: Connected MCPs + Searchable Tool List
                    VStack(spacing: 0) {
                        HStack {
                            Text("PROVIDERS")
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(StudioTheme.textMuted)
                            Spacer()
                            Button("+ Add") { activeTab = .connect }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.auditionBlue)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 6)

                        ScrollView {
                            VStack(spacing: 4) {
                                ForEach(mcp.servers) { srv in
                                    let isSel = selectedServer?.id == srv.id
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(srv.isConnected ? StudioTheme.meterGreen : StudioTheme.textMuted)
                                            .frame(width: 6.5, height: 6.5)
                                        Text(srv.name)
                                            .font(.system(size: 11.5, weight: isSel ? .semibold : .medium))
                                            .foregroundStyle(isSel ? .white : StudioTheme.textPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(srv.actions.count)")
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isSel ? .white.opacity(0.85) : StudioTheme.textMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.white.opacity(0.08), in: Capsule())
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSel ? StudioTheme.auditionBlue.opacity(0.24) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(isSel ? StudioTheme.auditionBlue.opacity(0.65) : Color.clear, lineWidth: 0.75)
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedServerId = srv.id
                                        toolFilter = ""
                                        selectDefaultTool(for: srv)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                        .frame(height: min(145, CGFloat(mcp.servers.count) * 37 + 6))
                        if let server = selectedServer, server.offersSunoCreation || !server.guidedWorkflows.isEmpty {
                            Button {
                                if !server.offersSunoCreation && !server.guidedWorkflows.contains(where: { $0.id == selectedActionID }) {
                                    selectDefaultTool(for: server)
                                }
                                allTools = false
                            } label: {
                                Label(server.offersSunoCreation ? "Back to Create" : "Back to Studio", systemImage: "arrow.left")
                            }
                            .padding(.bottom, 6)
                        }

                        Divider().overlay(StudioTheme.borderSubtle).padding(.vertical, 6)

                        // Filter + Refresh actions
                        HStack(spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(StudioTheme.textMuted)
                                TextField(mcp.servers.count > 1 ? "Search all providers…" : "Search actions…", text: $toolFilter)
                                    .textFieldStyle(.plain)
                                    .font(StudioTheme.controlFont)
                                if !toolFilter.isEmpty {
                                    Button { toolFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))

                            if let srv = selectedServer {
                                Button {
                                    Task { await connectServer(srv.id, switchToToolsOnSuccess: false) }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11))
                                        .foregroundStyle(StudioTheme.textSecondary)
                                }
                                .buttonStyle(.plain)
                                .help("Refresh actions")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)

                        if !toolFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && mcp.servers.count > 1 {
                            MCPProviderSearch(servers: mcp.servers, query: toolFilter, selectedServer: selectedServer?.id,
                                              selectedAction: selectedTool?.id) { server, action in
                                selectedServerId = server.id
                                allTools = true
                                selectTool(action)
                            }
                        } else if let server = selectedServer {
                            MCPToolBrowser(server: server, selection: selectedTool?.id, query: toolFilter,
                                           select: selectTool) {
                                Task { await connectServer(server.id, switchToToolsOnSuccess: false) }
                            }
                            .id(server.id)
                        }
                    }
                    .frame(width: 270)
                    .background(StudioTheme.bgPanel)

                    Divider().overlay(StudioTheme.borderSubtle)

                    // Right Column: Smart Audio Tool Form + Bottom Action Bar
                    VStack(spacing: 0) {
                        if let srv = selectedServer, let tool = selectedTool {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    HStack(alignment: .top) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            if preparedFromResult {
                                                Label("From Results · Review before sending to \(srv.name)", systemImage: "arrow.turn.down.right")
                                                    .font(StudioTheme.captionFont.weight(.medium))
                                                    .foregroundStyle(StudioTheme.auditionCyan)
                                            }
                                            MCPActionHeading(tool: tool).id(tool.id)
                                        }
                                        Button {
                                            if !rawJsonMode {
                                                let built = buildArgumentsDictionary(for: tool)
                                                if let d = try? JSONSerialization.data(withJSONObject: built, options: [.prettyPrinted, .sortedKeys]),
                                                   let s = String(data: d, encoding: .utf8) {
                                                    rawJsonArgs = s
                                                }
                                            }
                                            rawJsonMode.toggle()
                                        } label: {
                                            Label(rawJsonMode ? "Form" : "JSON", systemImage: rawJsonMode ? "list.bullet" : "chevron.left.forwardslash.chevron.right")
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(rawJsonMode ? .white : StudioTheme.textSecondary)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(rawJsonMode ? StudioTheme.auditionBlue : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    if rawJsonMode {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("Raw Tool Arguments (JSON)")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(StudioTheme.textSecondary)
                                            TextEditor(text: $rawJsonArgs)
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(StudioTheme.textPrimary)
                                                .scrollContentBackground(.hidden)
                                                .frame(minHeight: 280)
                                                .padding(8)
                                                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
                                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioTheme.borderSubtle))
                                        }
                                    } else {
                                        let fields = MCPAudioIntelligence.parseFields(for: tool)
                                            .filter { !(srv.isSuno && $0.name == "idempotency_key") }
                                        let main = fields.filter { $0.required || $0.kind == .prompt || $0.kind == .audioInput }
                                        let additional = fields.filter { field in !main.contains { $0.name == field.name } }
                                        if fields.isEmpty {
                                            Label("Ready to use. No input needed.", systemImage: "checkmark.circle")
                                                .font(StudioTheme.controlFont)
                                                .foregroundStyle(StudioTheme.textSecondary)
                                        } else {
                                            ForEach(main) { field in fieldEditorView(field: field, server: srv) }
                                            if !additional.isEmpty {
                                                if main.isEmpty || additional.count <= 2 {
                                                    ForEach(additional) { field in fieldEditorView(field: field, server: srv) }
                                                } else {
                                                    Divider()
                                                    DisclosureGroup("More options (\(additional.count))", isExpanded: $showOptions) {
                                                        VStack(alignment: .leading, spacing: 14) {
                                                            ForEach(additional) { field in fieldEditorView(field: field, server: srv) }
                                                        }.padding(.top, 8)
                                                    }
                                                    .font(StudioTheme.titleFont)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(18)
                            }
                            .id(tool.id)

                            Divider().overlay(StudioTheme.borderSubtle)

                            // Bottom Target & Run Bar (matching NeuralChroma)
                            HStack(spacing: 12) {
                                let targetDesc: String = {
                                    let proj = store.snapshot.projectName
                                    if store.snapshot.selection.hasTimeRange {
                                        return "Target: \(proj) · Selection \(store.formatTime(store.snapshot.selection.t0))–\(store.formatTime(store.snapshot.selection.t1))"
                                    }
                                    if let tr = store.selectedTrack {
                                        return "Target: \(proj) · \(tr.name) (\(Int(store.snapshot.sampleRate)) Hz)"
                                    }
                                    return "Target: \(proj) (\(Int(store.snapshot.sampleRate)) Hz)"
                                }()
                                Text(tool.source == .prompt ? "Preview in Results before using this text." :
                                     tool.source != nil ? "Preview in Results. Your tracks stay unchanged." : targetDesc)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(StudioTheme.textMuted)
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    executeSelectedTool(server: srv, tool: tool)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 10.5))
                                        Text(tool.buttonTitle).lineLimit(2)
                                            .font(.system(size: 12, weight: .semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(
                                        LinearGradient(
                                            colors: [Color(red: 0.36, green: 0.38, blue: 0.96), StudioTheme.auditionBlue],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        ),
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(StudioTheme.bgHeader)
                        } else {
                            Text("Choose a provider and an action on the left.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
    }

    private func recentReferences(_ server: MCPServerConfig) -> [MCPResultReference] {
        var seen = Set<String>()
        return mcp.jobs.filter { $0.serverId == server.id && $0.status == .completed }.flatMap { job in
            job.references + job.sunoClips.filter(\.isReady).map {
                MCPResultReference(id: $0.id, title: $0.title.isEmpty ? "Song" : $0.title, url: $0.url)
            }
        }.filter { seen.insert($0.id).inserted }
    }

    @ViewBuilder
    private func fieldEditorView(field: MCPParsedField, server: MCPServerConfig) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(field.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                if field.required {
                    Text("Required").font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textMuted)
                }
                if let action = selectedTool, server.supportsCompletions == true,
                   action.source == .prompt || action.source == .template {
                    Spacer()
                    MCPSuggestionsButton(provider: server.name, load: {
                        try await mcp.suggestions(serverId: server.id, action: action, field: field.name, values: stringValues)
                    }, choose: { stringValues[field.name] = $0 })
                }
                if field.canPickReference {
                    let items = recentReferences(server)
                    if !items.isEmpty {
                        Spacer()
                        Menu("From results") {
                            ForEach(items) { item in
                                Button("\(item.title) · \(item.id.prefix(8))") {
                                    if field.kind == .stringList {
                                        var ids = field.listValue(stringValues[field.name] ?? "")
                                        if !ids.contains(item.id) { ids.append(item.id) }
                                        stringValues[field.name] = ids.joined(separator: "\n")
                                    } else { stringValues[field.name] = item.id }
                                }
                            }
                        }.fixedSize().controlSize(.small)
                    }
                }
            }

            switch field.kind {
            case .prompt:
                TextEditor(text: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                ))
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 74, maxHeight: 120)
                .padding(6)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.75))

            case .audioInput:
                audioInputSelectorCard(field: field, server: server)

            case .enumChoice(let options):
                Picker(field.title, selection: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                )) {
                    Text(field.required ? "Choose…" : "Provider default").tag("")
                    ForEach(options, id: \.self) { opt in Text(opt).tag(opt) }
                }
                .labelsHidden()
                .pickerStyle(.menu)

            case .number(let minV, let maxV, let isInt):
                HStack(spacing: 10) {
                    TextField(isInt ? "Integer" : "Number", text: Binding(
                        get: { numberValues[field.name] ?? "" },
                        set: { numberValues[field.name] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    if let lo = minV, let hi = maxV, hi > lo, hi - lo <= 1000 {
                        Slider(
                            value: Binding(
                                get: {
                                    let parsed = Double(numberValues[field.name] ?? "") ?? lo
                                    return min(hi, max(lo, parsed))
                                },
                                set: { numberValues[field.name] = isInt ? "\(Int($0.rounded()))" : String(format: "%.2f", $0) }
                            ),
                            in: lo...hi
                        )
                    }
                }

            case .boolean:
                Toggle(field.description.isEmpty ? field.title : field.description, isOn: Binding(
                    get: { boolValues[field.name] ?? false },
                    set: { boolValues[field.name] = $0 }
                ))
                .font(.system(size: 11.5))

            case .jsonRaw where !field.objectFields.isEmpty:
                MCPObjectEditor(field: field, text: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                ))
            case .stringList, .jsonRaw:
                Text(field.kind == .stringList ? "One item per line" : "Enter a JSON object or array")
                    .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                TextEditor(text: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                ))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(StudioTheme.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(height: 64)
                .padding(5)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioTheme.borderSubtle))

            case .text:
                TextField(field.title, text: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }

            if !field.description.isEmpty && field.kind != .boolean {
                Text(field.description)
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(3)
                    .help(field.description)
            }
        }
    }

    /// NeuralChroma-style glowing Audio Source Injection Card (None / Full Mix / Active Track / Selection / Clip / File / URL)
    private func audioInputSelectorCard(field: MCPParsedField, server: MCPServerConfig) -> some View {
        let defaultSource: MCPAudioSourceKind = field.required
            ? (store.snapshot.selection.hasTimeRange ? .selection : .fullMix)
            : .none
        let binding = Binding<MCPAudioFieldBinding>(
            get: {
                audioBindings[field.name] ?? MCPAudioFieldBinding(
                    source: defaultSource,
                    delivery: field.audioDelivery(for: server)
                )
            },
            set: { audioBindings[field.name] = $0 }
        )
        let cur = binding.wrappedValue
        let hasSel = store.snapshot.selection.hasTimeRange
        let hasClip = store.selectedClip != nil
        let choices = MCPAudioSourceKind.allCases.filter { !field.required || $0 != .none }

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Audio Source", systemImage: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                if cur.source != .none && cur.source != .manual {
                    Text("Send as")
                        .font(.system(size: 10.5))
                        .foregroundStyle(StudioTheme.textMuted)
                    Picker("Delivery", selection: binding.delivery) {
                        ForEach(cur.deliveryChoices(for: server)) { mode in
                            Text(cur.deliveryLabel(mode)).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 170)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(choices) { src in
                        let active = cur.source == src
                        let disabled = (src == .selection && !hasSel) || (src == .selectedClip && !hasClip)
                        Button {
                            if src == .file {
                                let panel = NSOpenPanel()
                                panel.allowedContentTypes = [.audio]
                                if panel.runModal() == .OK, let u = panel.url {
                                    var next = cur
                                    next.source = .file
                                    next.customFilePath = u.path
                                    next.customFileLabel = nil
                                    binding.wrappedValue = next
                                }
                            } else {
                                var next = cur
                                next.source = src
                                binding.wrappedValue = next
                            }
                        } label: {
                            Text(src.label)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .white : (disabled ? StudioTheme.textMuted.opacity(0.45) : StudioTheme.textSecondary))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    active ? Color(red: 0.36, green: 0.36, blue: 0.94) : Color.white.opacity(0.06),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                    }
                }
            }

            if cur.source == .manual {
                TextField("Paste audio URL, asset ID, or file path…", text: binding.manualValue)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            } else {
                let caption: String = {
                    switch cur.source {
                    case .none:
                        return "Optional field skipped — no audio will be sent unless you choose a source above"
                    case .fullMix:
                        return "Exports full project mix (\(Int(store.snapshot.sampleRate)) Hz Stereo)"
                    case .activeTrack:
                        return "Exports active track '\(store.selectedTrack?.name ?? "None")'"
                    case .selection:
                        return "Exports selection \(store.formatTime(store.snapshot.selection.t0)) – \(store.formatTime(store.snapshot.selection.t1))"
                    case .selectedClip:
                        return "Exports selected clip '\(store.selectedClip?.name ?? "None")'"
                    case .file:
                        return cur.customFileLabel ?? (cur.customFilePath.isEmpty ? "No file chosen" : URL(fileURLWithPath: cur.customFilePath).lastPathComponent)
                    case .manual:
                        return ""
                    }
                }()
                HStack(spacing: 6) {
                    Image(systemName: cur.source == .none ? "minus.circle" : "sparkles")
                        .font(.system(size: 10))
                        .foregroundStyle(cur.source == .none ? StudioTheme.textMuted : StudioTheme.auditionCyan)
                    Text(caption)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(cur.source == .none ? StudioTheme.textMuted : StudioTheme.textSecondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(11)
        .background(Color(red: 0.22, green: 0.20, blue: 0.42).opacity(0.24), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color(red: 0.42, green: 0.40, blue: 0.92).opacity(0.38), lineWidth: 0.75)
        )
    }

    // MARK: - 3. RESULTS TAB (Live Queue + Inline Audition + One-Click Timeline Placement)

    private var resultsTabView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if mcp.jobs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform.and.magnifyingglass")
                            .font(.system(size: 28))
                            .foregroundStyle(StudioTheme.textMuted)
                        Text("No results yet")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        if selectedServer?.offersSunoCreation == true {
                            Button("Create music") {
                                allTools = false
                                activeTab = .tools
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Text("Choose an action in Browse to get started.")
                                .font(StudioTheme.controlFont).foregroundStyle(StudioTheme.textMuted)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 80)
                } else {
                    ForEach(mcp.jobs) { job in
                        jobResultCard(job)
                    }
                }
            }
            .padding(16)
        }
    }

    private func jobResultCard(_ job: MCPRunJob) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    switch job.status {
                    case .running:
                        ProgressView().controlSize(.small)
                    case .completed:
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioTheme.meterGreen)
                    case .failed:
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(StudioTheme.recordRed)
                    case .cancelled:
                        Image(systemName: "stop.circle").foregroundStyle(StudioTheme.textMuted)
                    }
                }
                let actionName = job.actionTitle ?? mcp.servers.first(where: { $0.id == job.serverId })?.actions.first(where: { $0.name == job.toolName })?.actionTitle
                Text("\(job.serverName) · \(job.sunoRequest?.name ?? actionName ?? job.toolName)").lineLimit(1)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Text(job.progressMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.textSecondary)
                Spacer()
                if job.status == .running {
                    Button(job.sunoRequest == nil ? "Cancel" : "Stop waiting") { mcp.cancelJob(job.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button {
                        mcp.removeJob(job.id)
                    } label: {
                        Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !job.promptSummary.isEmpty && job.promptSummary != job.toolName {
                Text("\"\(job.promptSummary)\"")
                    .font(.system(size: 11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(2)
            }

            if let err = job.error, !err.isEmpty {
                Text(err)
                    .font(job.sunoRequest == nil ? StudioTheme.valueFont : StudioTheme.controlFont)
                    .foregroundStyle(StudioTheme.recordRed)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.recordRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            if let request = job.sunoRequest,
               let server = mcp.servers.first(where: { $0.id == job.serverId && $0.isSuno }) {
                SunoResultActions(job: job, request: request, server: server, mcp: mcp, store: store) { action in
                    startSuno(action, server: server)
                }
            }

            if let ticket = job.modelJob, let server = mcp.servers.first(where: { $0.id == job.serverId }),
               let next = ticket.next(on: server) {
                HStack {
                    Label(ticket.status.isEmpty ? "Request submitted" : ticket.status.capitalized,
                          systemImage: "clock")
                    Spacer()
                    Button(next.task.title) {
                        prepareNextStep(server, tool: next.task.tool)
                        stringValues.merge(next.values) { _, new in new }
                    }
                }
                .font(StudioTheme.controlFont)
                .padding(10).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
            }

            if (2...24).contains(job.audioAssets.count) {
                HStack {
                    Text("Add \(job.audioAssets.count) separate tracks starting at 0:00.")
                        .font(StudioTheme.controlFont).foregroundStyle(StudioTheme.textSecondary)
                    Spacer()
                    Button("Open in Multitrack") {
                        let title = job.actionTitle ?? job.serverName
                        let files = job.audioAssets.map { asset in
                            (name: job.trackName(for: asset), url: URL(fileURLWithPath: asset.localPath))
                        }
                        do {
                            try store.insertGeneratedTracks(files, title: title, provider: job.serverName, action: job.toolName)
                        } catch { bannerMessage = (true, error.localizedDescription) }
                    }
                    .disabled(store.telemetry.hasRecordingTake)
                }
            }

            // Generated Audio Clips with Inline Audition & Timeline Insert
            ForEach(job.audioAssets) { asset in
                let isPlaying = mcp.playingAssetId == asset.id
                HStack(spacing: 10) {
                    Button {
                        mcp.toggleAudition(asset: asset)
                    } label: {
                        Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(isPlaying ? StudioTheme.recordRed : StudioTheme.auditionBlue, in: Circle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.trackName(for: asset))
                            .font(StudioTheme.titleFont).lineLimit(1).help(asset.filename)
                            .foregroundStyle(StudioTheme.textPrimary)
                        let durStr = asset.durationSec.map { String(format: "%.2fs · ", $0) } ?? ""
                        let kb = Double(asset.bytes) / 1024.0
                        let sizeStr = kb >= 1024 ? String(format: "%.1f MB", kb / 1024.0) : String(format: "%.0f KB", kb)
                        Text("\(durStr)\(sizeStr) · \(asset.mimeType)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(StudioTheme.textMuted)
                    }

                    Spacer()

                    MCPNextStepButton(servers: mcp.servers, audio: true) { server, tool, field in
                        prepareNextStep(server, tool: tool)
                        let delivery = field.audioDelivery(for: server, fileType: asset.mimeType)
                        audioBindings[field.name] = MCPAudioFieldBinding(source: .file, delivery: delivery,
                                                                       customFilePath: asset.localPath,
                                                                       customFileLabel: job.trackName(for: asset))
                    }

                    Button("Insert at Playhead") {
                        let title = job.trackName(for: asset)
                        let ok = store.importGeneratedAudio(
                            url: URL(fileURLWithPath: asset.localPath),
                            placement: "playhead",
                            trackTitle: title,
                            sourceServer: job.serverName,
                            toolName: job.toolName,
                            promptSummary: job.promptSummary
                        )
                        if ok {
                            bannerMessage = (false, "Inserted '\(title)' at \(store.formatTime(store.telemetry.playhead)).")
                        } else {
                            bannerMessage = (true, store.errorMessage ?? "Failed to import generated audio.")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(StudioTheme.auditionBlue)

                    Button("New Track (0:00)") {
                        let title = job.trackName(for: asset)
                        let ok = store.importGeneratedAudio(
                            url: URL(fileURLWithPath: asset.localPath),
                            placement: "start",
                            trackTitle: title,
                            sourceServer: job.serverName,
                            toolName: job.toolName,
                            promptSummary: job.promptSummary
                        )
                        if ok {
                            bannerMessage = (false, "Added '\(title)' onto a new track.")
                        } else {
                            bannerMessage = (true, store.errorMessage ?? "Failed to import generated audio.")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if store.snapshot.selection.hasTimeRange {
                        Button("Replace Selection") {
                            let title = job.trackName(for: asset)
                            let ok = store.importGeneratedAudio(
                                url: URL(fileURLWithPath: asset.localPath),
                                placement: "replace_selection",
                                trackTitle: title,
                                sourceServer: job.serverName,
                                toolName: job.toolName,
                                promptSummary: job.promptSummary
                            )
                            if ok {
                                bannerMessage = (false, "Replaced selection with '\(title)'.")
                            } else {
                                bannerMessage = (true, store.errorMessage ?? "Failed to replace selection with generated audio.")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: asset.localPath)])
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Reveal in Finder")
                }
                .padding(9)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
            }

            if !job.resourceLinks.isEmpty || !job.files.isEmpty {
                MCPProviderResults(job: job) { link in
                    _ = mcp.runTool(serverId: job.serverId, toolName: link.name, arguments: [:],
                                    promptSummary: link.name, audioBindings: [:], store: store, entry: link)
                }
            }

            if !job.references.isEmpty {
                ForEach(job.references.prefix(12)) { reference in
                    HStack {
                        Text(reference.title).lineLimit(1).font(StudioTheme.titleFont)
                        Spacer()
                        if let url = reference.url { Link("Open", destination: url) }
                        Button(reference.id == reference.url?.absoluteString ? "Copy link" : "Copy ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(reference.id, forType: .string)
                        }
                    }.padding(9).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                }
            }

            if !job.textOutput.isEmpty {
                if job.sunoRequest == nil && job.references.isEmpty && job.error == nil &&
                    !job.textOutput.hasPrefix("{") && !job.textOutput.hasPrefix("[") {
                    Text(job.textOutput).lineLimit(5).textSelection(.enabled).font(StudioTheme.controlFont)
                }
                if job.sunoRequest == nil && job.error == nil {
                    MCPNextStepButton(servers: mcp.servers, audio: false) { server, tool, field in
                        prepareNextStep(server, tool: tool)
                        stringValues[field.name] = job.textOutput
                    }
                }
                DisclosureGroup(job.sunoRequest == nil ? "Full response" : "Response details") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.textOutput)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer()
                            Button("Copy text") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(job.textOutput, forType: .string)
                            }
                            Button("Add as Marker Note") {
                                let short = String(job.textOutput.prefix(64)).replacingOccurrences(of: "\n", with: " ")
                                store.addMarker(title: short)
                                bannerMessage = (false, "Added marker note at \(store.formatTime(store.telemetry.playhead)).")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
            }
        }
        .padding(12)
        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
    }

    // MARK: - Helpers

    private func connectServer(_ id: String, switchToToolsOnSuccess: Bool) async {
        bannerMessage = nil
        authHintServerId = nil
        let outcome = await mcp.connectAndListTools(serverId: id)
        guard selectedServerId == id || activeTab == .connect else { return }
        if outcome.ok {
            let count = mcp.servers.first(where: { $0.id == id })?.actions.count ?? 0
            bannerMessage = (false, "Connected to \(outcome.serverInfo) · \(count) actions")
            if let srv = mcp.servers.first(where: { $0.id == id }), selectedServerId == id {
                if switchToToolsOnSuccess || !srv.actions.contains(where: { $0.id == selectedActionID }) {
                    selectDefaultTool(for: srv)
                }
                if switchToToolsOnSuccess && !srv.actions.isEmpty {
                    activeTab = .tools
                }
            }
        } else {
            bannerMessage = (true, outcome.error ?? "Failed to connect.")
            if outcome.authRequired {
                authHintServerId = id
            }
        }
    }

    private func triggerOAuthSignIn(serverId: String) async {
        bannerMessage = (false, "Opening browser for OAuth 2.1 sign-in…")
        authHintServerId = nil
        let res = await mcp.signInWithOAuth(serverId: serverId)
        switch res {
        case .success(let srv):
            selectedServerId = srv.id
            toolFilter = ""
            bannerMessage = (false, "Signed in to \(srv.name). Found \(srv.actions.count) actions.")
            selectDefaultTool(for: srv)
            if !srv.actions.isEmpty { activeTab = .tools }
        case .failure(let err):
            bannerMessage = (true, err.localizedDescription)
        }
    }

    private func createWithSuno(_ server: MCPServerConfig, kind: SunoKind, draft: SunoDraft) {
        startSuno(.create(kind, draft, UUID()), server: server)
    }

    private func startSuno(_ request: SunoRequest, server: MCPServerConfig) {
        guard server.isSuno, server.cachedTools.contains(where: { $0.name == request.tool }),
              let arguments = request.arguments else { return }
        let summary: String
        switch request {
        case .create:
            let description = (arguments["title"] ?? arguments["description"] ?? arguments["lyrics"]) as? String
            summary = String((description ?? request.name).prefix(120))
        case .download(let clip, _): summary = clip.title.isEmpty ? "Suno audio" : clip.title
        case .library, .check, .toolResult: summary = request.tool
        }
        bannerMessage = nil
        if mcp.runTool(serverId: server.id, toolName: request.tool, arguments: arguments,
                       promptSummary: summary, audioBindings: [:], store: store, sunoRequest: request) != nil {
            activeTab = .results
        }
    }

    private func prepareNextStep(_ server: MCPServerConfig, tool: MCPToolSpec) {
        selectedServerId = server.id
        toolFilter = ""
        selectTool(tool)
        allTools = !server.guidedWorkflows.contains { $0.id == tool.id }
        activeTab = .tools
        bannerMessage = nil
        preparedFromResult = true
    }

    private func selectDefaultTool(for srv: MCPServerConfig) {
        allTools = false
        toolFilter = ""
        if srv.offersSunoCreation { bannerMessage = nil }
        if let first = srv.guidedWorkflows.first?.tool ?? srv.preferredTool {
            selectTool(first)
        } else {
            selectedActionID = ""
        }
    }

    private func changeWorkflow(_ server: MCPServerConfig, from current: MCPGuidedWorkflow, to next: MCPGuidedWorkflow) {
        bannerMessage = nil
        workflowDrafts[[server.id, current.id, current.tool.inputSchemaJson]] = WorkflowDraft(
            values: stringValues, numbers: numberValues, flags: boolValues, audio: audioBindings, setup: modelSetup)
        let project = server.needsScenarioProject ? MCPWorkflowLookup.projectValues(stringValues) : [:]
        selectTool(next.tool)
        if let draft = workflowDrafts[[server.id, next.id, next.tool.inputSchemaJson]] {
            stringValues = draft.values
            numberValues = draft.numbers
            boolValues = draft.flags
            audioBindings = draft.audio
            modelSetup = draft.setup
        }
        if server.needsScenarioProject {
            if project != MCPWorkflowLookup.projectValues(stringValues) {
                modelSetup = nil
                if let input = next.inputField { stringValues[input.name] = nil }
            }
            stringValues["team_id"] = project["team_id"]
            stringValues["project_id"] = project["project_id"]
        }
    }

    private func selectTool(_ tool: MCPToolSpec) {
        loadSelectedModel = false
        selectedActionID = tool.id
        modelSetup = nil
        preparedFromResult = false
        showOptions = false
        rawJsonMode = false
        stringValues = [:]
        numberValues = [:]
        boolValues = [:]
        audioBindings = [:]
        for f in MCPAudioIntelligence.parseFields(for: tool) {
            switch f.kind {
            case .prompt, .text:
                if let s = f.defaultValue as? String { stringValues[f.name] = s }
            case .stringList:
                if let list = f.defaultValue as? [String] { stringValues[f.name] = list.joined(separator: "\n") }
            case .jsonRaw:
                if let value = f.defaultValue, JSONSerialization.isValidJSONObject(value),
                   let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]) {
                    stringValues[f.name] = String(decoding: data, as: UTF8.self)
                }
            case .enumChoice:
                if let value = f.defaultValue, !(value is NSNull) { stringValues[f.name] = "\(value)" }
            case .number(_, _, let isInt):
                if let n = f.defaultValue as? NSNumber {
                    numberValues[f.name] = isInt ? "\(n.intValue)" : "\(n.doubleValue)"
                }
            case .boolean:
                if let b = f.defaultValue as? Bool { boolValues[f.name] = b }
                else if f.required { boolValues[f.name] = false }
            case .audioInput:
                break
            }
        }
        rawJsonArgs = "{\n}"
    }

    private func buildArgumentsDictionary(for tool: MCPToolSpec) -> [String: Any] {
        var args: [String: Any] = [:]
        for f in MCPAudioIntelligence.parseFields(for: tool) {
            switch f.kind {
            case .stringList:
                let values = f.listValue(stringValues[f.name] ?? "")
                if !values.isEmpty { args[f.name] = values }
            case .enumChoice:
                if let value = stringValues[f.name], !value.isEmpty {
                    args[f.name] = f.enumValues.first { "\($0)" == value } ?? value
                }
            case .prompt, .text:
                let v = (stringValues[f.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { args[f.name] = v }
            case .number(_, _, let isInt):
                let raw = (numberValues[f.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    if isInt, let iv = Int(raw) { args[f.name] = iv }
                    else if let dv = Double(raw) { args[f.name] = dv }
                }
            case .boolean:
                if let b = boolValues[f.name] { args[f.name] = b }
            case .jsonRaw:
                let raw = (stringValues[f.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty, let d = raw.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) {
                    args[f.name] = f.typedObject(parsed)
                }
            case .audioInput:
                break // Resolved via audioBindings
            }
        }
        return args
    }

    private func executeSelectedTool(server: MCPServerConfig, tool: MCPToolSpec) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        var args: [String: Any] = [:]
        var activeBindings: [String: MCPAudioFieldBinding] = [:]

        if rawJsonMode {
            guard let d = rawJsonArgs.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                bannerMessage = (true, "Raw JSON arguments must be a valid JSON object.")
                return
            }
            args = parsed
        } else {
            // Validate typed numeric and JSON fields before running
            let fields = MCPAudioIntelligence.parseFields(for: tool)
            for f in fields {
                switch f.kind {
                case .number(_, _, let isInt):
                    let raw = (numberValues[f.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty {
                        if isInt && Int(raw) == nil {
                            bannerMessage = (true, "'\(f.title)' must be a valid whole integer.")
                            return
                        } else if !isInt && Double(raw) == nil {
                            bannerMessage = (true, "'\(f.title)' must be a valid number.")
                            return
                        }
                    }
                case .jsonRaw:
                    let raw = (stringValues[f.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty {
                        guard let d = raw.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d)) != nil else {
                            bannerMessage = (true, "'\(f.title)' contains invalid JSON.")
                            return
                        }
                    }
                default:
                    break
                }
            }

            args = buildArgumentsDictionary(for: tool)
            for f in fields where f.kind == .audioInput {
                if let b = audioBindings[f.name] {
                    if b.source != .none { activeBindings[f.name] = b }
                } else if f.required {
                    activeBindings[f.name] = MCPAudioFieldBinding(
                        source: store.snapshot.selection.hasTimeRange ? .selection : .fullMix,
                        delivery: f.audioDelivery(for: server)
                    )
                }
            }
        }

        if server.isSuno, args["idempotency_key"] == nil,
           MCPAudioIntelligence.parseFields(for: tool).contains(where: { $0.name == "idempotency_key" }) {
            args["idempotency_key"] = UUID().uuidString
        }
        if !rawJsonMode {
            for field in MCPAudioIntelligence.parseFields(for: tool) {
                if let audio = activeBindings[field.name] {
                    if audio.source == .manual && audio.manualValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        bannerMessage = (true, "Add a value for \(field.title).")
                        return
                    }
                    continue
                }
                if let message = field.validationError(value: args[field.name]) {
                    bannerMessage = (true, message)
                    return
                }
            }
        }
        bannerMessage = nil
        let promptSummary: String = {
            for key in ["prompt", "text", "lyrics", "script", "description"] {
                if let s = args[key] as? String, !s.isEmpty { return String(s.prefix(120)) }
            }
            return tool.name
        }()

        _ = mcp.runTool(
            serverId: server.id,
            toolName: tool.name,
            arguments: args,
            promptSummary: promptSummary,
            audioBindings: activeBindings,
            store: store,
            sunoRequest: server.isSuno && tool.source == nil ? SunoRequest.forTool(tool) : nil,
            entry: tool
        )
        activeTab = .results
    }

    // MARK: - Edit Server Sheet & Shell/Env Parsers

    private func beginEditingServer(_ srv: MCPServerConfig) {
        editName = srv.name
        editUrl = srv.url
        if let firstAuth = srv.headers.first(where: { MCPAudioIntelligence.isSensitiveKey($0.key) }) ?? srv.headers.first {
            editHeaderKey = firstAuth.key
            editHeaderVal = ""
        } else {
            editHeaderKey = "Authorization"
            editHeaderVal = ""
        }
        editCommand = srv.command
        editArgsText = Self.argumentText(srv.args)
        editEnvText = srv.env.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
        editTimeout = srv.timeoutSeconds
        editingServerId = srv.id
    }

    @ViewBuilder
    private var editServerSheet: some View {
        if let sid = editingServerId, let existing = mcp.servers.first(where: { $0.id == sid }) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Edit MCP Server — \(existing.name)", systemImage: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)

                Form {
                    TextField("Display Name", text: $editName)
                    if existing.transport == .http {
                        TextField("Endpoint URL", text: $editUrl)
                        TextField("Auth Header Name", text: $editHeaderKey)
                        if existing.sharesHTTPOrigin(with: editUrl.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            SecureField("Auth Header Value / API Key (leave empty to keep existing)", text: $editHeaderVal)
                        } else {
                            Text("Changing the host, protocol or port clears the saved sign-in. Enter a new key or sign in again after reconnecting.")
                                .foregroundStyle(.secondary)
                            SecureField("New API key", text: $editHeaderVal)
                        }
                    } else {
                        let arguments = editArgsText == Self.argumentText(existing.args) ? existing.args : Self.parseShellArguments(editArgsText)
                        TextField("Command", text: $editCommand)
                        TextField("Arguments (supports quotes)", text: $editArgsText)
                        if existing.command != editCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                            || existing.args != arguments {
                            Text("Changing the command or arguments clears saved keys and previous environment values. Enter any new values below.")
                                .foregroundStyle(.secondary)
                        }
                        TextField("Env Vars (KEY=VAL; KEY2=VAL2)", text: $editEnvText)
                    }
                    Stepper("Timeout: \(editTimeout) s", value: $editTimeout, in: 15...600, step: 15)
                }
                .formStyle(.grouped)

                HStack {
                    Spacer()
                    Button("Cancel") { editingServerId = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Save & Reconnect") {
                        var updated = existing
                        updated.name = editName.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.timeoutSeconds = editTimeout
                        if existing.transport == .http {
                            updated.url = editUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                            let hk = editHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            let hv = editHeaderVal.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !hk.isEmpty && !hv.isEmpty {
                                updated.headers[hk] = hv
                            }
                        } else {
                            updated.command = editCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                            if editArgsText != Self.argumentText(existing.args) {
                                updated.args = Self.parseShellArguments(editArgsText)
                            }
                            updated.env = Self.parseEnvString(editEnvText)
                        }
                        guard let saved = mcp.upsertServer(updated) else { return }
                        editingServerId = nil
                        Task { await connectServer(saved.id, switchToToolsOnSuccess: false) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionBlue)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 500)
            .frame(minHeight: 310)
            .background(StudioTheme.bgPanel)
        }
    }

    private static func argumentText(_ arguments: [String]) -> String {
        arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    private static func parseShellArguments(_ raw: String) -> [String] {
        var args: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for ch in raw {
            if escaped {
                cur.append(ch)
                escaped = false
            } else if ch == "\\" && !inSingle {
                escaped = true
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch.isWhitespace && !inSingle && !inDouble {
                if !cur.isEmpty { args.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { args.append(cur) }
        return args
    }

    private static func parseEnvString(_ raw: String) -> [String: String] {
        var envMap: [String: String] = [:]
        let delimiters: CharacterSet = raw.contains("\n") ? CharacterSet.newlines : (raw.contains(";") ? CharacterSet(charactersIn: ";") : CharacterSet(charactersIn: ","))
        for part in raw.components(separatedBy: delimiters) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { continue }
            let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { envMap[k] = v }
        }
        return envMap
    }
}
