import SwiftUI
import AppKit

// ============================================================================
// Audacity Studio Agent Hub — Local MCP Server, Tools & AI Provenance Ledger
// Mirrors NeuralChroma's Agent Hub UX in crisp Apple Pro / macOS SwiftUI
// ============================================================================

struct AgentHubSheetView: View {
    @Bindable var store: StudioStore
    @Bindable var server: LocalMCPServerManager
    @Environment(\.dismiss) private var dismiss

    enum HubTab: String, CaseIterable {
        case server     = "Local MCP Server"
        case activity   = "Live Activity"
        case provenance = "AI Provenance"
    }

    @State private var activeTab: HubTab = .server
    @State private var portDraft: String = "47421"
    @State private var portError: String? = nil
    @State private var copiedKey: String? = nil
    @State private var showToken: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(server.isRunning ? StudioTheme.meterGreen : StudioTheme.auditionCyan)
                Text("Audacity Studio Agent Hub · Local MCP Server & Provenance")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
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

            Divider().overlay(StudioTheme.borderSubtle)

            // Tab Bar
            HStack(spacing: 6) {
                hubTabButton(.server, badge: nil, dotGreen: server.isRunning)
                hubTabButton(.activity, badge: server.recentActivity.count, dotGreen: false)
                hubTabButton(.provenance, badge: store.provenanceLog.count, dotGreen: false)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(StudioTheme.bgPanel)

            Divider().overlay(StudioTheme.borderSubtle)

            Group {
                switch activeTab {
                case .server:     localServerTab
                case .activity:   activityTab
                case .provenance: provenanceTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 820, height: 630)
        .background(StudioTheme.bgCanvas)
        .onAppear {
            portDraft = "\(server.port)"
        }
    }

    private func hubTabButton(_ tab: HubTab, badge: Int?, dotGreen: Bool) -> some View {
        let active = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            HStack(spacing: 6) {
                Text(tab.rawValue)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                if let badge, badge > 0 {
                    Text("(\(badge))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(active ? .white.opacity(0.85) : StudioTheme.textMuted)
                }
                if dotGreen {
                    Circle().fill(StudioTheme.meterGreen).frame(width: 6.5, height: 6.5)
                }
            }
            .foregroundStyle(active ? .white : StudioTheme.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(active ? StudioTheme.auditionBlue.opacity(0.24) : Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(active ? StudioTheme.auditionBlue.opacity(0.65) : StudioTheme.borderSubtle, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 1. Local MCP Server Tab

    private var localServerTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Status & Controls Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(server.isRunning ? "LISTENING (127.0.0.1)" : "STOPPED")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(server.isRunning ? StudioTheme.meterGreen : StudioTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                (server.isRunning ? StudioTheme.meterGreen : Color.white).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 5)
                            )

                        Text(server.endpointURL)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .textSelection(.enabled)

                        Spacer()

                        Button {
                            if server.isRunning { server.stop() } else { server.start() }
                        } label: {
                            Text(server.isRunning ? "Stop Server" : "Start Server")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(server.isRunning ? StudioTheme.recordRed : StudioTheme.meterGreen)
                    }

                    Text("External AI agents (Claude Code, Cursor, Antigravity) can inspect your open session, run ITU-R BS.1770-4 loudness mastering, apply any of 93+ effects or Nyquist DSP, import/arrange clips, and export stems live.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(StudioTheme.textSecondary)

                    if let err = portError ?? server.lastError {
                        Text(err)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(StudioTheme.recordRed)
                    }

                    HStack(spacing: 14) {
                        HStack(spacing: 6) {
                            Text("Port")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textSecondary)
                            TextField("47421", text: $portDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .onSubmit { applyPort() }
                            if portDraft != "\(server.port)" {
                                Button("Apply") { applyPort() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }

                        Toggle("Auto-start on launch", isOn: Binding(
                            get: { server.autoStartOnLaunch },
                            set: { server.setAutoStart($0) }
                        ))
                        .font(.system(size: 11.5))

                        Toggle("Require Bearer Token", isOn: Binding(
                            get: { server.requireBearerAuth },
                            set: { server.setRequireAuth($0) }
                        ))
                        .font(.system(size: 11.5))

                        Spacer()
                    }

                    // Keychain Bearer Token strip
                    if server.requireBearerAuth {
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(StudioTheme.soloYellow)
                            Text("Bearer Token (Keychain):")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Text(showToken ? server.authToken : "as_••••••••••••••••••••••••••••")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .textSelection(.enabled)
                            Spacer()
                            Button(showToken ? "Hide" : "Reveal") {
                                if !showToken { server.prepareTokenIfNeeded() }
                                showToken.toggle()
                            }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Button(copiedKey == "token" ? "Copied" : "Copy") {
                                server.prepareTokenIfNeeded()
                                copyToClipboard(server.authToken, key: "token")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("Rotate") { server.rotateToken() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                    }

                    HStack(spacing: 18) {
                        statTag("Requests Served:", "\(server.requestCount)")
                        statTag("Exposed Tools:", "\(LocalMCPServerManager.toolCatalog.count)")
                        statTag("Resources:", "\(LocalMCPServerManager.resourceCatalog.count)")
                        statTag("Active Project:", "\(store.snapshot.projectName) (Synced Live)")
                    }
                    .padding(.top, 2)
                }
                .padding(14)
                .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

                // 1-Click Client Config Copy Cards (masked on screen when token hidden; Copy always copies real token!)
                HStack(alignment: .top, spacing: 12) {
                    configSnippetCard(
                        title: "Claude Code / Cursor Config",
                        key: "claude",
                        displayJson: server.claudeCursorConfigJson(masked: !showToken),
                        copyJson: { server.claudeCursorConfigJson(masked: false) }
                    )
                    configSnippetCard(
                        title: "Antigravity Config",
                        key: "antigravity",
                        displayJson: server.antigravityConfigJson(masked: !showToken),
                        copyJson: { server.antigravityConfigJson(masked: false) }
                    )
                }

                // Built-in Agent MCP Tools Inventory
                VStack(alignment: .leading, spacing: 8) {
                    Text("BUILT-IN AUDIO STUDIO MCP TOOLS (\(LocalMCPServerManager.toolCatalog.count))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(StudioTheme.textMuted)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(LocalMCPServerManager.toolCatalog) { tool in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tool.name)
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                Text(tool.description)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(9)
                            .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func configSnippetCard(title: String, key: String, displayJson: String, copyJson: @escaping () -> String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                Button {
                    server.prepareTokenIfNeeded()
                    copyToClipboard(copyJson(), key: key)
                } label: {
                    Label(copiedKey == key ? "Copied!" : "Copy JSON", systemImage: copiedKey == key ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(displayJson)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
    }

    private func statTag(_ label: String, _ val: String) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(StudioTheme.textMuted).lineLimit(1)
            Text(val).foregroundStyle(StudioTheme.textPrimary).fontWeight(.semibold).lineLimit(1)
        }
        .font(.system(size: 11))
    }

    // MARK: - 2. Live Activity Tab

    private var activityTab: some View {
        VStack(spacing: 0) {
            if !server.recentActivity.isEmpty {
                HStack {
                    Text("\(server.recentActivity.count) recent request(s)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                    Spacer()
                    Button("Clear Activity") { server.clearActivity() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                Divider().overlay(StudioTheme.borderSubtle)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if server.recentActivity.isEmpty {
                        Text("No external MCP agent requests yet. Start the Local MCP Server and connect Claude Code, Cursor, or Antigravity.")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else {
                        ForEach(server.recentActivity) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(item.ok ? StudioTheme.meterGreen : StudioTheme.recordRed)
                                Text(item.method)
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                Text(item.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .lineLimit(1)
                                Spacer()
                                Text(item.timestamp, style: .time)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - 3. AI Provenance Ledger Tab

    private var provenanceTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Records every AI-generated clip imported from MCP Studio, loudness normalization, and external MCP agent edit.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
                Spacer()
                if !store.provenanceLog.isEmpty {
                    Button("Clear Ledger") { store.clearProvenanceLedger() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider().overlay(StudioTheme.borderSubtle)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if store.provenanceLog.isEmpty {
                        Text("No provenance entries recorded yet.")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else {
                        ForEach(store.provenanceLog) { entry in
                            HStack(spacing: 10) {
                                Text(entry.actor)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        entry.actor == "mcp-generator" ? Color.indigo : (entry.actor == "external-agent" ? StudioTheme.auditionBlue : StudioTheme.auditionCyan),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("\(entry.serverOrAgent) · \(entry.action)")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(StudioTheme.textPrimary)
                                        if let tn = entry.trackName, !tn.isEmpty {
                                            Text("[\(tn)]")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(StudioTheme.auditionCyan)
                                        }
                                    }
                                    Text(entry.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(StudioTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer()
                                Text(Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000.0).formatted(date: .abbreviated, time: .standard))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            .padding(9)
                            .background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func applyPort() {
        let trimmed = portDraft.trimmingCharacters(in: .whitespaces)
        if let p = UInt16(trimmed), p >= 1024 {
            portError = nil
            server.setPort(p)
        } else {
            portError = "Port must be an integer between 1024 and 65535."
            portDraft = "\(server.port)"
        }
    }

    private func copyToClipboard(_ text: String, key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedKey = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedKey == key { copiedKey = nil }
        }
    }
}
