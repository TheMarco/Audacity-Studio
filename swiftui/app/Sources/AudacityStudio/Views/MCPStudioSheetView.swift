import SwiftUI
import AppKit

// ============================================================================
// AI & MCP Studio (NeuralChroma-Grade Universal Audio MCP Client UI)
// Connect any Audio Generation / Processing MCP (HTTP, SSE, stdio, OAuth 2.1)
// ============================================================================

struct MCPStudioSheetView: View {
    @Bindable var store: StudioStore
    @Bindable var mcp: MCPClientManager
    @Environment(\.dismiss) private var dismiss

    enum StudioTab: String, CaseIterable {
        case connect = "Connect"
        case tools   = "Use Tools"
        case results = "Results"
    }

    @State private var activeTab: StudioTab = .connect
    @State private var selectedServerId: String? = nil
    @State private var selectedToolName: String = ""
    @State private var toolFilter: String = ""
    @State private var showMetaTools: Bool = false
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
        if let found = srv.cachedTools.first(where: { $0.name == selectedToolName }) { return found }
        return MCPAudioIntelligence.sortTools(srv.cachedTools).primary.first ?? srv.cachedTools.first
    }

    private var runningJobCount: Int {
        mcp.jobs.filter { $0.status == .running }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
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
                case .tools:   useToolsTabView
                case .results: resultsTabView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 960, height: 660)
        .background(StudioTheme.bgCanvas)
        .onAppear {
            if let firstConnected = mcp.servers.first(where: { !$0.cachedTools.isEmpty }) {
                selectedServerId = firstConnected.id
                selectDefaultTool(for: firstConnected)
                activeTab = .tools
            } else if let first = mcp.servers.first {
                selectedServerId = first.id
            }
        }
        .onDisappear {
            mcp.stopAudition()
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
                Text("Connect any audio-generation MCP (ElevenLabs, fal.ai, Scenario, Replicate, local stdio) — paste any MCP URL")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.textMuted)
            }

            Spacer()

            // Segmented Tabs (matching NeuralChroma's Connect / Use Tools / Results pill)
            HStack(spacing: 2) {
                tabPill(.connect, label: "Connect (\(mcp.servers.count))")
                tabPill(.tools, label: "Use Tools")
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
                                        for cfg in imported { _ = mcp.upsertServer(cfg) }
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
                                        let saved = mcp.upsertServer(item.config)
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
                                let saved = mcp.upsertServer(cfg)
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
                    if !srv.cachedTools.isEmpty {
                        Text("\(srv.cachedTools.count) tools")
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
                        Button("OAuth Sign In") {
                            Task { await triggerOAuthSignIn(serverId: srv.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Button(srv.cachedTools.isEmpty ? "Connect" : "Refresh") {
                    Task { await connectServer(srv.id, switchToToolsOnSuccess: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !srv.cachedTools.isEmpty {
                    Button("Open Tools") {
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
        let existing = mcp.servers.first(where: { $0.id == p.id })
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
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.textMuted)
                .lineLimit(3)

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
                        if let u = URL(string: p.keysUrl) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Get API Key")
                }
            }

            HStack(spacing: 6) {
                Text(p.pricingSummary)
                    .font(.system(size: 10))
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
                Spacer()
                let isBusy = mcp.busyServerIds.contains(p.id) || mcp.oauthInProgressServerId == p.id
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                if p.supportsOAuth {
                    Button("Sign in (OAuth)") {
                        let saved = mcp.addMarketplaceProvider(p, apiKey: providerApiKeys[p.id] ?? "")
                        selectedServerId = saved.id
                        Task { await triggerOAuthSignIn(serverId: saved.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(accent)
                    .disabled(isBusy)
                }
                Button(existing != nil ? "Reconnect" : "Connect") {
                    let saved = mcp.addMarketplaceProvider(p, apiKey: providerApiKeys[p.id] ?? "")
                    selectedServerId = saved.id
                    providerApiKeys[p.id] = ""
                    Task { await connectServer(saved.id, switchToToolsOnSuccess: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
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
                    Text("Connect ElevenLabs, fal.ai, Scenario, Replicate, or any custom audio MCP in the Connect tab.")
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
                            Text("CONNECTED MCPS")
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
                                        Text("\(srv.cachedTools.count)")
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
                        .frame(maxHeight: 145)

                        Divider().overlay(StudioTheme.borderSubtle).padding(.vertical, 6)

                        // Filter + Refresh Tools
                        HStack(spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(StudioTheme.textMuted)
                                TextField("Filter tools…", text: $toolFilter)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11.5))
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
                                .help("Refresh Tools")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)

                        // Tool List
                        ScrollView {
                            VStack(spacing: 4) {
                                if let srv = selectedServer {
                                    let sorted = MCPAudioIntelligence.sortTools(srv.cachedTools)
                                    let q = toolFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    let primaryFiltered = sorted.primary.filter {
                                        q.isEmpty || $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
                                    }
                                    let metaFiltered = sorted.meta.filter {
                                        q.isEmpty || $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
                                    }

                                    if srv.cachedTools.isEmpty {
                                        VStack(spacing: 8) {
                                            Text("No tools loaded yet.")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(StudioTheme.textMuted)
                                            Button("Connect & Fetch Tools") {
                                                Task { await connectServer(srv.id, switchToToolsOnSuccess: false) }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                        .padding(16)
                                    } else {
                                        ForEach(primaryFiltered) { tool in
                                            toolRow(tool)
                                        }
                                        if !metaFiltered.isEmpty {
                                            Button {
                                                showMetaTools.toggle()
                                            } label: {
                                                HStack {
                                                    Image(systemName: showMetaTools ? "chevron.down" : "chevron.right")
                                                        .font(.system(size: 9))
                                                    Text("UTILITY / ADMIN TOOLS (\(metaFiltered.count))")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                    Spacer()
                                                }
                                                .foregroundStyle(StudioTheme.textMuted)
                                                .padding(.horizontal, 6)
                                                .padding(.top, 8)
                                            }
                                            .buttonStyle(.plain)

                                            if showMetaTools {
                                                ForEach(metaFiltered) { tool in
                                                    toolRow(tool)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 10)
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
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 8) {
                                                Text(tool.displayName)
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(StudioTheme.textPrimary)
                                                Text(tool.name)
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(StudioTheme.textMuted)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                            }
                                            if !tool.description.isEmpty {
                                                Text(tool.description)
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(StudioTheme.textSecondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        Spacer()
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
                                            Label("JSON", systemImage: "chevron.left.forwardslash.chevron.right")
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
                                        if fields.isEmpty {
                                            Text("This tool takes no parameters. Click Run below to execute.")
                                                .font(.system(size: 12))
                                                .foregroundStyle(StudioTheme.textMuted)
                                                .padding(14)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
                                        } else {
                                            ForEach(fields) { field in
                                                fieldEditorView(field: field, server: srv)
                                            }
                                        }
                                    }
                                }
                                .padding(18)
                            }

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
                                Text(targetDesc)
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
                                        Text("Run \(tool.name)")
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
                            Text("Select a connected MCP server and tool on the left.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(StudioTheme.textMuted)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
    }

    private func toolRow(_ tool: MCPToolSpec) -> some View {
        let isSel = selectedTool?.name == tool.name
        return VStack(alignment: .leading, spacing: 2) {
            Text(tool.displayName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isSel ? .white : StudioTheme.textPrimary)
                .lineLimit(1)
            if !tool.description.isEmpty {
                Text(tool.description)
                    .font(.system(size: 10))
                    .foregroundStyle(isSel ? .white.opacity(0.75) : StudioTheme.textMuted)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            isSel ? Color(red: 0.36, green: 0.34, blue: 0.78).opacity(0.32) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isSel ? Color(red: 0.50, green: 0.45, blue: 0.96).opacity(0.75) : Color.clear, lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectTool(tool)
        }
    }

    @ViewBuilder
    private func fieldEditorView(field: MCPParsedField, server: MCPServerConfig) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(field.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                if field.required {
                    Text("*").foregroundStyle(StudioTheme.recordRed).font(.system(size: 11.5, weight: .bold))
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
                    get: { stringValues[field.name] ?? options.first ?? "" },
                    set: { stringValues[field.name] = $0 }
                )) {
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

            case .jsonRaw:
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
                TextField(field.description.isEmpty ? field.title : field.description, text: Binding(
                    get: { stringValues[field.name] ?? "" },
                    set: { stringValues[field.name] = $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }

            if !field.description.isEmpty && field.kind != .boolean {
                Text(field.description)
                    .font(.system(size: 10))
                    .foregroundStyle(StudioTheme.textMuted)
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
                    delivery: server.transport == .stdio ? .filePath : (server.providerHint == "scenario" ? .scenarioUpload : .dataUriWav)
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
                if cur.source != .none {
                    Text("Send as:")
                        .font(.system(size: 10.5))
                        .foregroundStyle(StudioTheme.textMuted)
                    Picker("Delivery", selection: binding.delivery) {
                        ForEach(MCPAudioDeliveryMode.allCases) { mode in
                            Text(mode.label).tag(mode)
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
                        return cur.customFilePath.isEmpty ? "No file chosen" : URL(fileURLWithPath: cur.customFilePath).lastPathComponent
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
                        Text("No MCP runs yet")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Run any connected audio-generation tool in Use Tools to audition and drop generated audio directly onto your timeline.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(StudioTheme.textMuted)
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
                Text("\(job.serverName) · \(job.toolName)")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Text(job.progressMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.textSecondary)
                Spacer()
                if job.status == .running {
                    Button("Cancel") { mcp.cancelJob(job.id) }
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
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(StudioTheme.recordRed)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.recordRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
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
                        Text(asset.filename)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        let durStr = asset.durationSec.map { String(format: "%.2fs · ", $0) } ?? ""
                        let kb = Double(asset.bytes) / 1024.0
                        let sizeStr = kb >= 1024 ? String(format: "%.1f MB", kb / 1024.0) : String(format: "%.0f KB", kb)
                        Text("\(durStr)\(sizeStr) · \(asset.mimeType)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(StudioTheme.textMuted)
                    }

                    Spacer()

                    Button("Insert at Playhead") {
                        let title = "AI · \(job.toolName)"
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
                        let title = "AI · \(job.toolName)"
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
                            let title = "AI · \(job.toolName)"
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

            if !job.textOutput.isEmpty {
                DisclosureGroup("Text / Transcript Output") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.textOutput)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer()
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
        if outcome.ok {
            bannerMessage = (false, "Connected (\(outcome.serverInfo)) — discovered \(outcome.tools.count) tool(s).")
            if let srv = mcp.servers.first(where: { $0.id == id }) {
                selectDefaultTool(for: srv)
                if switchToToolsOnSuccess && !srv.cachedTools.isEmpty {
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
            bannerMessage = (false, "Signed in to \(srv.name) — \(srv.cachedTools.count) tool(s) ready!")
            selectDefaultTool(for: srv)
            if !srv.cachedTools.isEmpty { activeTab = .tools }
        case .failure(let err):
            bannerMessage = (true, err.localizedDescription)
        }
    }

    private func selectDefaultTool(for srv: MCPServerConfig) {
        let sorted = MCPAudioIntelligence.sortTools(srv.cachedTools)
        if let first = sorted.primary.first ?? sorted.meta.first {
            selectTool(first)
        } else {
            selectedToolName = ""
        }
    }

    private func selectTool(_ tool: MCPToolSpec) {
        selectedToolName = tool.name
        rawJsonMode = false
        stringValues = [:]
        numberValues = [:]
        boolValues = [:]
        audioBindings = [:]
        for f in MCPAudioIntelligence.parseFields(for: tool) {
            switch f.kind {
            case .prompt, .text, .jsonRaw:
                if let s = f.defaultValue as? String { stringValues[f.name] = s }
            case .enumChoice(let opts):
                if let s = f.defaultValue as? String { stringValues[f.name] = s }
                else if let first = opts.first { stringValues[f.name] = first }
            case .number(_, _, let isInt):
                if let n = f.defaultValue as? NSNumber {
                    numberValues[f.name] = isInt ? "\(n.intValue)" : "\(n.doubleValue)"
                }
            case .boolean:
                if let b = f.defaultValue as? Bool { boolValues[f.name] = b }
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
            case .prompt, .text, .enumChoice:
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
                    args[f.name] = parsed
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
                        delivery: server.transport == .stdio ? .filePath : (server.providerHint == "scenario" ? .scenarioUpload : .dataUriWav)
                    )
                }
            }
        }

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
            store: store
        )
        activeTab = .results
    }

    // MARK: - Edit Server Sheet & Shell/Env Parsers

    private func beginEditingServer(_ srv: MCPServerConfig) {
        let hydrated = MCPKeychainVault.hydrateSecretsFromKeychain(for: srv)
        editName = hydrated.name
        editUrl = hydrated.url
        if let firstAuth = hydrated.headers.first(where: { MCPAudioIntelligence.isSensitiveKey($0.key) }) ?? hydrated.headers.first {
            editHeaderKey = firstAuth.key
            editHeaderVal = firstAuth.value == kMCPKeychainSentinel ? "" : firstAuth.value
        } else {
            editHeaderKey = "Authorization"
            editHeaderVal = ""
        }
        editCommand = hydrated.command
        editArgsText = hydrated.args.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
        editEnvText = hydrated.env.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
        editTimeout = hydrated.timeoutSeconds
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
                        SecureField("Auth Header Value / API Key (leave empty to keep existing)", text: $editHeaderVal)
                    } else {
                        TextField("Command", text: $editCommand)
                        TextField("Arguments (supports quotes)", text: $editArgsText)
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
                        var updated = MCPKeychainVault.hydrateSecretsFromKeychain(for: existing)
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
                            updated.args = Self.parseShellArguments(editArgsText)
                            updated.env = Self.parseEnvString(editEnvText)
                        }
                        let saved = mcp.upsertServer(updated)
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
