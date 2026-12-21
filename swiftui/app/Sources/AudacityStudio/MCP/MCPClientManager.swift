import Foundation
import AVFoundation

// ============================================================================
// Universal Audio MCP Client Manager
// Supports Streamable HTTP, Legacy SSE, Local stdio, Keychain secrets,
// OAuth 2.1 PKCE, Local App Auto-Discovery, Audio Output Extraction & Audition
// ============================================================================

@Observable
@MainActor
final class MCPClientManager {
    var servers: [MCPServerConfig] = []
    var jobs: [MCPRunJob] = []
    var discoveredLocal: [MCPDiscoveredLocalServer] = []
    var busyServerIds: Set<String> = []
    var oauthInProgressServerId: String? = nil
    var playingAssetId: String? = nil
    var auditionError: String? = nil

    @ObservationIgnored private var audioPlayer: AVAudioPlayer? = nil
    @ObservationIgnored private var runningTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var sessionIds: [String: String] = [:]

    private static var serversFileURL: URL {
        StudioStore.appSupportDir.appendingPathComponent("mcp-servers.json")
    }

    private static var outputCacheDir: URL {
        let dir = StudioStore.appSupportDir.appendingPathComponent("mcp-audio-outputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        loadServers()
    }

    // MARK: - Persistence & Keychain Redaction

    func loadServers() {
        guard let data = try? Data(contentsOf: Self.serversFileURL),
              let loaded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else {
            servers = []
            return
        }
        servers = loaded
    }

    private func saveServers() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(servers) {
            try? data.write(to: Self.serversFileURL, options: .atomic)
        }
    }

    func cancelAllJobs() {
        for task in runningTasks.values {
            task.cancel()
        }
        runningTasks.removeAll()
        stopAudition()
    }

    func upsertServer(_ config: MCPServerConfig) -> MCPServerConfig {
        var clean = config
        clean.id = MCPServerConfig.sanitizedId(from: clean.id.isEmpty ? clean.name : clean.id)
        clean.name = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.name.isEmpty { clean.name = clean.id }
        clean.url = clean.url.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.command = clean.command.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.timeoutSeconds = max(15, min(600, clean.timeoutSeconds))

        let redacted = MCPKeychainVault.stripSecretsIntoKeychain(for: clean)
        if let idx = servers.firstIndex(where: { $0.id == redacted.id }) {
            servers[idx] = redacted
        } else {
            servers.append(redacted)
        }
        saveServers()
        return redacted
    }

    func deleteServer(id: String) {
        servers.removeAll { $0.id == id }
        sessionIds.removeValue(forKey: id)
        MCPKeychainVault.deleteSecrets(for: id)
        saveServers()
    }

    func addMarketplaceProvider(_ provider: AudioMCPMarketplaceProvider, apiKey: String = "") -> MCPServerConfig {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = servers.first(where: { $0.id == provider.id }) {
            var merged = MCPKeychainVault.hydrateSecretsFromKeychain(for: existing)
            merged.name = provider.name
            merged.providerHint = provider.providerHint
            merged.transport = provider.transport
            merged.url = provider.url
            merged.command = provider.command
            merged.args = provider.args
            if !trimmedKey.isEmpty && !provider.headerKey.isEmpty {
                merged.headers[provider.headerKey] = provider.headerPrefix + trimmedKey
            }
            return upsertServer(merged)
        }
        var headers: [String: String] = [:]
        if !trimmedKey.isEmpty && !provider.headerKey.isEmpty {
            headers[provider.headerKey] = provider.headerPrefix + trimmedKey
        }
        let cfg = MCPServerConfig(
            id: provider.id,
            name: provider.name,
            providerHint: provider.providerHint,
            transport: provider.transport,
            enabled: true,
            url: provider.url,
            headers: headers,
            command: provider.command,
            args: provider.args,
            timeoutSeconds: 180
        )
        return upsertServer(cfg)
    }

    // MARK: - Local App Config Auto-Discovery & mcpServers JSON Import

    func scanLocalApps() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [(String, URL)] = [
            ("Claude Desktop", home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")),
            ("Claude Code", home.appendingPathComponent(".claude.json")),
            ("Cursor", home.appendingPathComponent(".cursor/mcp.json")),
            ("Antigravity", home.appendingPathComponent(".gemini/antigravity/mcp_config.json")),
            ("Windsurf", home.appendingPathComponent(".codeium/windsurf/mcp_config.json")),
        ]

        var found: [MCPDiscoveredLocalServer] = []
        for (appName, fileUrl) in candidates {
            guard let data = try? Data(contentsOf: fileUrl),
                  let raw = String(data: data, encoding: .utf8),
                  let parsed = try? Self.parseMCPServersJson(raw) else { continue }
            for cfg in parsed {
                found.append(MCPDiscoveredLocalServer(sourceApp: appName, sourcePath: fileUrl.path, config: cfg))
            }
        }
        discoveredLocal = found
    }

    static func parseMCPServersJson(_ rawJson: String) throws -> [MCPServerConfig] {
        guard let data = rawJson.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "MCPImport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON object"])
        }
        let map: [String: Any]
        if let m = root["mcpServers"] as? [String: Any] {
            map = m
        } else if let m = root["servers"] as? [String: Any] {
            map = m
        } else {
            map = root
        }

        var out: [MCPServerConfig] = []
        for (key, val) in map {
            guard let entry = val as? [String: Any] else { continue }
            let url = (entry["url"] as? String) ?? (entry["serverUrl"] as? String) ?? (entry["endpoint"] as? String) ?? ""
            let cmd = (entry["command"] as? String) ?? ""
            guard !url.isEmpty || !cmd.isEmpty else { continue }
            let args = (entry["args"] as? [Any])?.map { "\($0)" } ?? []
            var headers: [String: String] = [:]
            if let rawH = entry["headers"] as? [String: Any] {
                for (hk, hv) in rawH { headers[hk] = "\(hv)" }
            }
            var env: [String: String] = [:]
            if let rawE = entry["env"] as? [String: Any] {
                for (ek, ev) in rawE { env[ek] = "\(ev)" }
            }
            let transport: MCPTransportKind = !cmd.isEmpty ? .stdio : .http

            out.append(MCPServerConfig(
                id: MCPServerConfig.sanitizedId(from: key),
                name: key,
                providerHint: key.lowercased(),
                transport: transport,
                enabled: true,
                url: url,
                headers: headers,
                command: cmd,
                args: args,
                env: env
            ))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - OAuth 2.1 Sign-In / Sign-Out

    func signInWithOAuth(serverId: String) async -> Result<MCPServerConfig, Error> {
        guard let srv = servers.first(where: { $0.id == serverId }) else {
            return .failure(NSError(domain: "MCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "Server not found"]))
        }
        guard srv.transport == .http, !srv.url.isEmpty else {
            return .failure(MCPOAuthError.invalidUrl)
        }
        oauthInProgressServerId = serverId
        defer { oauthInProgressServerId = nil }

        do {
            let oauth = try await MCPOAuthEngine.performBrowserSignIn(serverName: srv.name, mcpUrlString: srv.url)
            guard let current = servers.first(where: { $0.id == serverId }) else {
                return .failure(NSError(domain: "MCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "Server was removed during sign-in"]))
            }
            var updated = MCPKeychainVault.hydrateSecretsFromKeychain(for: current)
            updated.oauth = oauth
            updated.lastError = nil
            let saved = upsertServer(updated)
            _ = await connectAndListTools(serverId: saved.id)
            if let fresh = servers.first(where: { $0.id == saved.id }) {
                return .success(fresh)
            }
            return .success(saved)
        } catch {
            if var failed = servers.first(where: { $0.id == serverId }) {
                failed.lastError = error.localizedDescription
                _ = upsertServer(failed)
            }
            return .failure(error)
        }
    }

    func signOutOAuth(serverId: String) {
        guard let srv = servers.first(where: { $0.id == serverId }) else { return }
        var hydrated = MCPKeychainVault.hydrateSecretsFromKeychain(for: srv)
        hydrated.oauth = nil
        sessionIds.removeValue(forKey: serverId)
        _ = upsertServer(hydrated)
    }

    // MARK: - Connect & Discover Tools (`initialize` + `tools/list`)

    struct ConnectOutcome {
        var ok: Bool
        var authRequired: Bool = false
        var serverInfo: String = ""
        var tools: [MCPToolSpec] = []
        var error: String? = nil
    }

    func connectAndListTools(serverId: String) async -> ConnectOutcome {
        guard let rawSrv = servers.first(where: { $0.id == serverId }) else {
            return ConnectOutcome(ok: false, error: "Server not found")
        }
        busyServerIds.insert(serverId)
        defer { busyServerIds.remove(serverId) }

        var hydrated = MCPKeychainVault.hydrateSecretsFromKeychain(for: rawSrv)
        if let oa = hydrated.oauth, oa.isExpired {
            let refreshed = await MCPOAuthEngine.refreshIfNeeded(oa)
            hydrated.oauth = refreshed
            _ = upsertServer(hydrated)
        }

        do {
            let result = try await Self.performConnectAndList(server: hydrated)
            if let sid = result.sessionId {
                sessionIds[serverId] = sid
            }
            var updated = hydrated
            updated.cachedTools = result.tools
            updated.lastConnectedMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            updated.lastServerInfo = result.serverInfo
            updated.lastError = nil
            _ = upsertServer(updated)
            return ConnectOutcome(ok: true, serverInfo: result.serverInfo, tools: result.tools)
        } catch let err as MCPTransportError {
            var updated = hydrated
            updated.lastError = err.localizedDescription
            _ = upsertServer(updated)
            return ConnectOutcome(ok: false, authRequired: err.isAuthRequired, error: err.localizedDescription)
        } catch {
            var updated = hydrated
            updated.lastError = error.localizedDescription
            _ = upsertServer(updated)
            return ConnectOutcome(ok: false, error: error.localizedDescription)
        }
    }

    // MARK: - Tool Invocation (Background Async Job + Audio Extraction + Async Job Polling)

    @discardableResult
    func runTool(
        serverId: String,
        toolName: String,
        arguments: [String: Any],
        promptSummary: String,
        audioBindings: [String: MCPAudioFieldBinding],
        store: StudioStore
    ) -> String? {
        guard let rawSrv = servers.first(where: { $0.id == serverId }) else { return nil }
        var hydrated = MCPKeychainVault.hydrateSecretsFromKeychain(for: rawSrv)

        let job = MCPRunJob(
            serverId: rawSrv.id,
            serverName: rawSrv.name,
            toolName: toolName,
            promptSummary: promptSummary.isEmpty ? toolName : promptSummary
        )
        jobs.insert(job, at: 0)
        if jobs.count > 40 { jobs = Array(jobs.prefix(40)) }
        let jobId = job.id

        // Export any timeline audio sources on MainActor (fast AU3 engine call);
        // defer base64 file encoding and uploads to the background Task!
        var resolvedArgs = arguments
        var stagedFilesToClean: [URL] = []
        var pendingFileEncodings: [(fieldName: String, fileUrl: URL, delivery: MCPAudioDeliveryMode)] = []
        var scenarioUploads: [(fieldName: String, fileUrl: URL)] = []

        for (fieldName, binding) in audioBindings {
            switch binding.source {
            case .none:
                continue
            case .manual:
                let v = binding.manualValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { resolvedArgs[fieldName] = v }
            case .file:
                let p = binding.customFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !p.isEmpty else { continue }
                let fileUrl = URL(fileURLWithPath: p)
                if binding.delivery == .scenarioUpload {
                    scenarioUploads.append((fieldName, fileUrl))
                } else {
                    pendingFileEncodings.append((fieldName, fileUrl, binding.delivery))
                }
            case .fullMix, .activeTrack, .selection, .selectedClip:
                let fmt = (binding.delivery == .dataUriMp3) ? "MP3" : "WAV"
                guard let exported = store.exportAudioSnippetForMCP(source: binding.source.rawValue, formatId: fmt) else {
                    for u in stagedFilesToClean { try? FileManager.default.removeItem(at: u) }
                    updateJob(jobId) {
                        $0.status = .failed
                        $0.error = "Failed to export \(binding.source.label) from session (add or select audio first)."
                        $0.finishedAt = Date()
                    }
                    return jobId
                }
                stagedFilesToClean.append(exported)
                if binding.delivery == .scenarioUpload {
                    scenarioUploads.append((fieldName, exported))
                } else {
                    pendingFileEncodings.append((fieldName, exported, binding.delivery))
                }
            }
        }

        let existingSessionId = sessionIds[serverId]
        let serverTools = rawSrv.cachedTools
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                for u in stagedFilesToClean {
                    try? FileManager.default.removeItem(at: u)
                }
            }

            if let oa = hydrated.oauth, oa.isExpired {
                let refreshed = await MCPOAuthEngine.refreshIfNeeded(oa)
                hydrated.oauth = refreshed
                _ = self.upsertServer(hydrated)
            }

            do {
                // Encode local/exported audio files off MainActor so large WAVs never stall UI
                if !pendingFileEncodings.isEmpty {
                    self.updateJob(jobId) { $0.progressMessage = "Encoding audio input…" }
                    let encodedPairs: [(String, String)] = try await Task.detached(priority: .userInitiated) {
                        try pendingFileEncodings.map { item in
                            (item.fieldName, try Self.encodeAudioFile(item.fileUrl, mode: item.delivery))
                        }
                    }.value
                    for (k, v) in encodedPairs {
                        resolvedArgs[k] = v
                    }
                }

                // Optional Scenario asset upload pre-step
                var activeSessionId = existingSessionId
                for upload in scenarioUploads {
                    self.updateJob(jobId) { $0.progressMessage = "Uploading audio reference (\(upload.fileUrl.lastPathComponent))…" }
                    let upOut = try await Self.uploadScenarioAudioAsset(server: hydrated, sessionId: activeSessionId, fileUrl: upload.fileUrl)
                    if let sid = upOut.sessionId {
                        activeSessionId = sid
                        self.sessionIds[serverId] = sid
                    }
                    if let assetId = upOut.assetId {
                        resolvedArgs[upload.fieldName] = assetId
                    }
                }

                self.updateJob(jobId) { $0.progressMessage = "Running \(toolName) on \(hydrated.name)…" }
                let callRes = try await Self.performToolCall(
                    server: hydrated,
                    sessionId: activeSessionId,
                    toolName: toolName,
                    arguments: resolvedArgs
                )
                if let sid = callRes.sessionId {
                    activeSessionId = sid
                    self.sessionIds[serverId] = sid
                }

                var resultObj = callRes.result
                var textOut = Self.extractPlainText(from: resultObj)
                var assets = await Self.extractAudioAssets(from: resultObj, server: hydrated)

                // If the MCP returned an async job ID (e.g., Scenario `model_run` / `workflow_run`) and exposes `jobs_wait`/`job_get`, poll automatically!
                let toolNames = Set(serverTools.map(\.name))
                if assets.isEmpty,
                   let remoteJobId = Self.findAsyncJobId(in: resultObj, text: textOut),
                   (toolNames.contains("jobs_wait") || toolNames.contains("job_get")) {
                    self.updateJob(jobId) { $0.progressMessage = "Waiting for remote audio job \(remoteJobId)…" }
                    let polled = try await Self.pollRemoteAsyncJob(
                        server: hydrated,
                        sessionId: activeSessionId,
                        remoteJobId: remoteJobId,
                        hasJobsWait: toolNames.contains("jobs_wait"),
                        hasJobGet: toolNames.contains("job_get")
                    ) { msg in
                        Task { @MainActor in
                            self.updateJob(jobId) { $0.progressMessage = msg }
                        }
                    }
                    if let polled {
                        resultObj = polled
                        let polledText = Self.extractPlainText(from: polled)
                        if !polledText.isEmpty { textOut = polledText }
                        assets = await Self.extractAudioAssets(from: polled, server: hydrated)
                    }
                }

                let isToolErr = (resultObj["isError"] as? Bool) == true
                self.updateJob(jobId) {
                    $0.textOutput = textOut
                    $0.audioAssets = assets
                    $0.finishedAt = Date()
                    if isToolErr && assets.isEmpty {
                        $0.status = .failed
                        $0.error = textOut.isEmpty ? "MCP tool returned an error." : textOut
                    } else {
                        $0.status = .completed
                        $0.progressMessage = assets.isEmpty ? "Completed (text response)" : "Generated \(assets.count) audio clip(s)"
                    }
                }
            } catch is CancellationError {
                self.updateJob(jobId) {
                    $0.status = .cancelled
                    $0.progressMessage = "Cancelled"
                    $0.finishedAt = Date()
                }
            } catch {
                self.updateJob(jobId) {
                    $0.status = .failed
                    $0.error = error.localizedDescription
                    $0.progressMessage = "Failed"
                    $0.finishedAt = Date()
                }
            }
            self.runningTasks.removeValue(forKey: jobId)
        }
        runningTasks[jobId] = task
        return jobId
    }

    func cancelJob(_ jobId: String) {
        runningTasks[jobId]?.cancel()
        runningTasks.removeValue(forKey: jobId)
        updateJob(jobId) {
            if $0.status == .running {
                $0.status = .cancelled
                $0.finishedAt = Date()
            }
        }
    }

    func removeJob(_ jobId: String) {
        cancelJob(jobId)
        if let job = jobs.first(where: { $0.id == jobId }) {
            for asset in job.audioAssets {
                if playingAssetId == asset.id { stopAudition() }
                try? FileManager.default.removeItem(atPath: asset.localPath)
            }
        }
        jobs.removeAll { $0.id == jobId }
    }

    private func updateJob(_ id: String, mutate: (inout MCPRunJob) -> Void) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        var copy = jobs[idx]
        mutate(&copy)
        jobs[idx] = copy
    }

    // MARK: - Inline Audio Audition (`AVAudioPlayer`)

    func toggleAudition(asset: MCPOutputAudioAsset) {
        auditionError = nil
        if playingAssetId == asset.id {
            stopAudition()
            return
        }
        stopAudition()
        let url = URL(fileURLWithPath: asset.localPath)
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            player.play()
            audioPlayer = player
            playingAssetId = asset.id
            Task { [weak self] in
                while let self, self.playingAssetId == asset.id {
                    try? await Task.sleep(for: .milliseconds(150))
                    if !(self.audioPlayer?.isPlaying ?? false) {
                        self.playingAssetId = nil
                        break
                    }
                }
            }
        } catch {
            let ext = url.pathExtension.lowercased()
            auditionError = "Inline preview isn't supported for .\(ext.isEmpty ? "audio" : ext) by CoreAudio — click Insert to play via Audacity's native decoder."
        }
    }

    func stopAudition() {
        audioPlayer?.stop()
        audioPlayer = nil
        playingAssetId = nil
    }

    // MARK: - Low-Level MCP Transport (Streamable HTTP, Legacy SSE & Local stdio)

    private struct MCPTransportError: LocalizedError {
        let message: String
        let isAuthRequired: Bool
        var statusCode: Int? = nil
        var errorDescription: String? { message }
    }

    private struct ConnectWireResult {
        var serverInfo: String
        var tools: [MCPToolSpec]
        var sessionId: String?
    }

    private struct CallWireResult {
        var result: [String: Any]
        var sessionId: String?
    }

    private static func performConnectAndList(server: MCPServerConfig) async throws -> ConnectWireResult {
        if server.transport == .stdio {
            let responses = try await runStdioSession(
                server: server,
                requests: [
                    ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                        "protocolVersion": "2025-03-26",
                        "capabilities": [:],
                        "clientInfo": ["name": "Audacity Studio", "version": StudioVersion.current]
                    ]],
                    ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
                    ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]
                ]
            )
            let initRes = (responses[1]?["result"] as? [String: Any]) ?? [:]
            let toolsRes = (responses[2]?["result"] as? [String: Any]) ?? [:]
            return ConnectWireResult(
                serverInfo: formatServerInfo(initRes),
                tools: parseToolsList(toolsRes),
                sessionId: nil
            )
        }

        // Streamable HTTP (with automatic fallback to Legacy SSE for /sse endpoints!)
        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-03-26",
                "capabilities": [:],
                "clientInfo": ["name": "Audacity Studio", "version": StudioVersion.current]
            ]
        ]

        do {
            let (initPayload, sid1) = try await httpJsonRpc(server: server, sessionId: nil, body: initReq)
            let initRes = (initPayload["result"] as? [String: Any]) ?? [:]

            // Best-effort initialized notification
            _ = try? await httpJsonRpc(
                server: server,
                sessionId: sid1,
                body: ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
                expectResponse: false
            )

            let (toolsPayload, sid2) = try await httpJsonRpc(
                server: server,
                sessionId: sid1,
                body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]
            )
            let toolsRes = (toolsPayload["result"] as? [String: Any]) ?? [:]
            return ConnectWireResult(
                serverInfo: formatServerInfo(initRes),
                tools: parseToolsList(toolsRes),
                sessionId: sid2 ?? sid1
            )
        } catch let err as MCPTransportError where !err.isAuthRequired && server.url.lowercased().contains("/sse") {
            let legacy = try await runLegacySSESession(
                server: server,
                requests: [
                    initReq,
                    ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
                    ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]
                ]
            )
            let initRes = (legacy[1]?["result"] as? [String: Any]) ?? [:]
            let toolsRes = (legacy[2]?["result"] as? [String: Any]) ?? [:]
            return ConnectWireResult(serverInfo: formatServerInfo(initRes), tools: parseToolsList(toolsRes), sessionId: nil)
        }
    }

    private static func performToolCall(
        server: MCPServerConfig,
        sessionId: String?,
        toolName: String,
        arguments: [String: Any]
    ) async throws -> CallWireResult {
        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-03-26",
                "capabilities": [:],
                "clientInfo": ["name": "Audacity Studio", "version": StudioVersion.current]
            ]
        ]
        let callReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": toolName, "arguments": arguments]
        ]

        if server.transport == .stdio {
            let resps = try await runStdioSession(
                server: server,
                requests: [initReq, ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]], callReq]
            )
            guard let msg = resps[2] else {
                throw MCPTransportError(message: "Local stdio MCP closed before returning a tool result.", isAuthRequired: false)
            }
            if let errObj = msg["error"] as? [String: Any] {
                throw MCPTransportError(message: (errObj["message"] as? String) ?? "MCP RPC error", isAuthRequired: false)
            }
            return CallWireResult(result: (msg["result"] as? [String: Any]) ?? [:], sessionId: nil)
        }

        // HTTP: ensure valid session (initialize if needed, and auto-reinitialize on 404 session expiry!)
        var sid = sessionId
        if sid == nil {
            do {
                let (_, freshSid) = try await httpJsonRpc(server: server, sessionId: nil, body: initReq)
                sid = freshSid
                _ = try? await httpJsonRpc(server: server, sessionId: sid, body: ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]], expectResponse: false)
            } catch let err as MCPTransportError where !err.isAuthRequired && server.url.lowercased().contains("/sse") {
                let legacy = try await runLegacySSESession(
                    server: server,
                    requests: [initReq, ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]], callReq]
                )
                let msg = legacy[2] ?? [:]
                if let errObj = msg["error"] as? [String: Any] {
                    throw MCPTransportError(message: (errObj["message"] as? String) ?? "MCP RPC error", isAuthRequired: false)
                }
                return CallWireResult(result: (msg["result"] as? [String: Any]) ?? [:], sessionId: nil)
            }
        }

        let payload: [String: Any]
        let nextSid: String?
        do {
            (payload, nextSid) = try await httpJsonRpc(server: server, sessionId: sid, body: callReq)
        } catch let err as MCPTransportError where err.statusCode == 404 && sid != nil {
            // Streamable HTTP spec: HTTP 404 indicates expired session -> re-initialize once and retry!
            let (_, freshSid) = try await httpJsonRpc(server: server, sessionId: nil, body: initReq)
            sid = freshSid
            _ = try? await httpJsonRpc(server: server, sessionId: sid, body: ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]], expectResponse: false)
            (payload, nextSid) = try await httpJsonRpc(server: server, sessionId: sid, body: callReq)
        }
        if let errObj = payload["error"] as? [String: Any] {
            throw MCPTransportError(message: (errObj["message"] as? String) ?? "MCP RPC error", isAuthRequired: false)
        }
        return CallWireResult(result: (payload["result"] as? [String: Any]) ?? [:], sessionId: nextSid ?? sid)
    }

    private static func applyAuthHeaders(to req: inout URLRequest, server: MCPServerConfig) {
        var hasExplicitAuth = false
        for (k, v) in server.headers {
            guard !v.isEmpty, v != kMCPKeychainSentinel else { continue }
            req.setValue(v, forHTTPHeaderField: k)
            if k.lowercased() == "authorization" { hasExplicitAuth = true }
        }
        if !hasExplicitAuth, let tok = server.oauth?.accessToken, !tok.isEmpty, tok != kMCPKeychainSentinel {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
    }

    private static func httpJsonRpc(
        server: MCPServerConfig,
        sessionId: String?,
        body: [String: Any],
        expectResponse: Bool = true
    ) async throws -> ([String: Any], String?) {
        guard let url = URL(string: server.url) else {
            throw MCPTransportError(message: "Invalid MCP URL: \(server.url)", isAuthRequired: false)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(max(20, server.timeoutSeconds))
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("2025-03-26", forHTTPHeaderField: "MCP-Protocol-Version")
        if let sid = sessionId, !sid.isEmpty {
            req.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuthHeaders(to: &req, server: server)
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw MCPTransportError(message: "Invalid HTTP response from server.", isAuthRequired: false)
        }
        let nextSid = http.value(forHTTPHeaderField: "Mcp-Session-Id") ?? http.value(forHTTPHeaderField: "mcp-session-id")

        if http.statusCode == 401 || http.statusCode == 403 {
            throw MCPTransportError(
                message: "Authentication required (HTTP \(http.statusCode)). Sign in with OAuth or add an API key header.",
                isAuthRequired: true,
                statusCode: http.statusCode
            )
        }
        if !expectResponse && (200..<300).contains(http.statusCode) {
            return ([:], nextSid)
        }
        guard (200..<300).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw MCPTransportError(message: "HTTP \(http.statusCode): \(errText.prefix(240))", isAuthRequired: false, statusCode: http.statusCode)
        }

        let expectedId = (body["id"] as? Int)
        let parsed = try parseJsonOrSSEPayload(data: data, expectedId: expectedId)
        return (parsed, nextSid)
    }

    private static func parseJsonOrSSEPayload(data: Data, expectedId: Int?) throws -> [String: Any] {
        if let direct = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return direct
        }
        // Parse SSE events (supports multi-line `data:` frames separated by blank lines!)
        let text = String(data: data, encoding: .utf8) ?? ""
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lastObj: [String: Any]? = nil
        var dataLines: [String] = []

        func flushEvent() -> [String: Any]? {
            guard !dataLines.isEmpty else { return nil }
            let joined = dataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            dataLines.removeAll()
            guard let d = joined.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
            lastObj = obj
            if let exp = expectedId, let got = (obj["id"] as? NSNumber)?.intValue, got == exp {
                return obj
            }
            return nil
        }

        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if let matched = flushEvent() { return matched }
            } else if line.hasPrefix("data:") {
                let rest = line.dropFirst(5)
                let piece = rest.hasPrefix(" ") ? String(rest.dropFirst()) : String(rest)
                dataLines.append(piece)
            }
        }
        if let matched = flushEvent() { return matched }
        if let lastObj { return lastObj }
        throw MCPTransportError(message: "Could not parse JSON-RPC response from server.", isAuthRequired: false)
    }

    /// Legacy HTTP+SSE transport (`GET /sse` -> `event: endpoint` -> `initialize` -> `POST` JSON-RPC).
    private static func runLegacySSESession(
        server: MCPServerConfig,
        requests: [[String: Any]]
    ) async throws -> [Int: [String: Any]] {
        guard let sseUrl = URL(string: server.url) else {
            throw MCPTransportError(message: "Invalid SSE URL", isAuthRequired: false)
        }
        var getReq = URLRequest(url: sseUrl)
        getReq.httpMethod = "GET"
        getReq.timeoutInterval = TimeInterval(max(30, server.timeoutSeconds))
        getReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &getReq, server: server)

        let (bytes, resp) = try await URLSession.shared.bytes(for: getReq)
        guard let http = resp as? HTTPURLResponse else {
            throw MCPTransportError(message: "Invalid SSE response", isAuthRequired: false)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw MCPTransportError(message: "Authentication required (HTTP \(http.statusCode)).", isAuthRequired: true, statusCode: http.statusCode)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MCPTransportError(message: "SSE HTTP \(http.statusCode)", isAuthRequired: false, statusCode: http.statusCode)
        }

        let expectedIds = Set(requests.compactMap { $0["id"] as? Int })
        var responses: [Int: [String: Any]] = [:]
        var currentEvent = ""
        var postEndpoint: URL? = nil
        var sentInit = false
        var sentRest = false
        var postTasks: [Task<Void, Never>] = []
        defer { for t in postTasks { t.cancel() } }

        func postOne(_ r: [String: Any], to url: URL) async {
            var pr = URLRequest(url: url)
            pr.httpMethod = "POST"
            pr.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeaders(to: &pr, server: server)
            pr.httpBody = try? JSONSerialization.data(withJSONObject: r)
            _ = try? await URLSession.shared.data(for: pr)
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            if line.hasPrefix("event:") {
                currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if currentEvent == "endpoint" && !sentInit {
                    sentInit = true
                    guard let postUrl = URL(string: payload, relativeTo: sseUrl)?.absoluteURL else { continue }
                    postEndpoint = postUrl
                    if let firstReq = requests.first {
                        let t = Task { await postOne(firstReq, to: postUrl) }
                        postTasks.append(t)
                    }
                } else if let d = payload.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let rid = (obj["id"] as? NSNumber)?.intValue {
                    responses[rid] = obj
                    // Wait until initialize (id: 1) returns before sending initialized notification + follow-up calls!
                    if rid == 1 && !sentRest, let postUrl = postEndpoint {
                        sentRest = true
                        let remaining = Array(requests.dropFirst())
                        let t = Task {
                            for r in remaining {
                                if Task.isCancelled { break }
                                await postOne(r, to: postUrl)
                            }
                        }
                        postTasks.append(t)
                    }
                    if expectedIds.isSubset(of: Set(responses.keys)) {
                        break
                    }
                }
            }
        }
        return responses
    }

    /// Runs a self-contained local `stdio` MCP exchange with augmented macOS PATH (`uvx`, `npx`, `node`, `python3`),
    /// supporting BOTH NDJSON and LSP `Content-Length` framing, async stderr draining, handshake ordering & cancellation.
    private static func runStdioSession(
        server: MCPServerConfig,
        requests: [[String: Any]]
    ) async throws -> [Int: [String: Any]] {
        guard !server.command.isEmpty else {
            throw MCPTransportError(message: "Missing local command for stdio MCP server.", isAuthRequired: false)
        }

        final class ProcBox: @unchecked Sendable {
            let lock = NSLock()
            var process: Process? = nil
            var cancelled = false
            func cancel() {
                lock.lock()
                cancelled = true
                let p = process
                lock.unlock()
                if let p, p.isRunning { p.terminate() }
            }
        }
        let procBox = ProcBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    proc.arguments = [server.command] + server.args

                    var env = ProcessInfo.processInfo.environment
                    let home = FileManager.default.homeDirectoryForCurrentUser.path
                    let extraPaths = [
                        "/opt/homebrew/bin", "/opt/homebrew/sbin",
                        "/usr/local/bin", "\(home)/.local/bin",
                        "\(home)/.cargo/bin", "\(home)/.volta/bin",
                        "\(home)/.asdf/shims", "/usr/bin", "/bin"
                    ]
                    let existingPath = env["PATH"] ?? ""
                    env["PATH"] = (extraPaths + [existingPath]).filter { !$0.isEmpty }.joined(separator: ":")
                    for (k, v) in server.env where v != kMCPKeychainSentinel {
                        env[k] = v
                    }
                    proc.environment = env

                    let inPipe = Pipe()
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardInput = inPipe
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe

                    procBox.lock.lock()
                    if procBox.cancelled {
                        procBox.lock.unlock()
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    procBox.process = proc
                    procBox.lock.unlock()

                    do {
                        try proc.run()
                    } catch {
                        cont.resume(throwing: MCPTransportError(message: "Failed to launch '\(server.command)': \(error.localizedDescription)", isAuthRequired: false))
                        return
                    }

                    let expectedIds = Set(requests.compactMap { $0["id"] as? Int })
                    var collected: [Int: [String: Any]] = [:]
                    let lock = NSLock()
                    var readBuf = Data()
                    var stderrBuf = Data()
                    var initSignaled = false
                    var done = false

                    let initSem = DispatchSemaphore(value: 0)
                    let doneSem = DispatchSemaphore(value: 0)

                    // Continuously drain stderr into a 16 KB ring buffer to prevent 64 KB pipe deadlocks!
                    let errHandle = errPipe.fileHandleForReading
                    errHandle.readabilityHandler = { fh in
                        let chunk = fh.availableData
                        if chunk.isEmpty {
                            fh.readabilityHandler = nil
                            return
                        }
                        lock.lock()
                        if stderrBuf.count < 16384 {
                            stderrBuf.append(chunk.prefix(16384 - stderrBuf.count))
                        }
                        lock.unlock()
                    }

                    func recordMessage(_ obj: [String: Any]) {
                        guard let rid = (obj["id"] as? NSNumber)?.intValue else { return }
                        collected[rid] = obj
                        if rid == 1 && !initSignaled {
                            initSignaled = true
                            initSem.signal()
                        }
                        if expectedIds.isSubset(of: Set(collected.keys)) && !done {
                            done = true
                            if !initSignaled { initSignaled = true; initSem.signal() }
                            doneSem.signal()
                        }
                    }

                    // Parse BOTH LSP `Content-Length:` headers and newline-delimited JSON
                    let outHandle = outPipe.fileHandleForReading
                    outHandle.readabilityHandler = { fh in
                        let chunk = fh.availableData
                        if chunk.isEmpty {
                            fh.readabilityHandler = nil
                            lock.lock()
                            if !initSignaled { initSignaled = true; initSem.signal() }
                            if !done { done = true; doneSem.signal() }
                            lock.unlock()
                            return
                        }
                        lock.lock()
                        readBuf.append(chunk)
                        let headerSep = Data("\r\n\r\n".utf8)
                        var progress = true
                        while progress && !readBuf.isEmpty {
                            progress = false
                            // Skip leading whitespace/newlines
                            while let first = readBuf.first, first == 0x20 || first == 0x09 || first == 0x0D || first == 0x0A {
                                readBuf.removeFirst()
                            }
                            if readBuf.isEmpty { break }

                            // Check for Content-Length header framing
                            if let firstByte = readBuf.first, firstByte == 0x43 || firstByte == 0x63, // 'C' or 'c'
                               let hRange = readBuf.range(of: headerSep) {
                                let headerStr = String(data: readBuf.subdata(in: 0..<hRange.lowerBound), encoding: .utf8) ?? ""
                                var contentLen: Int? = nil
                                for line in headerStr.split(separator: "\r\n") {
                                    let parts = line.split(separator: ":", maxSplits: 1)
                                    if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                                       let n = Int(parts[1].trimmingCharacters(in: .whitespaces)), n >= 0 {
                                        contentLen = n
                                    }
                                }
                                if let len = contentLen {
                                    let total = hRange.upperBound + len
                                    guard readBuf.count >= total else { break } // wait for more bytes
                                    let bodyData = readBuf.subdata(in: hRange.upperBound..<total)
                                    readBuf.removeSubrange(0..<total)
                                    progress = true
                                    if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                                        recordMessage(obj)
                                    }
                                    continue
                                }
                            }

                            // Otherwise parse newline-delimited JSON
                            if let nlRange = readBuf.range(of: Data([0x0A])) {
                                let lineData = readBuf.subdata(in: 0..<nlRange.lowerBound)
                                readBuf.removeSubrange(0..<nlRange.upperBound)
                                progress = true
                                if let lineStr = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   lineStr.hasPrefix("{"),
                                   let d = lineStr.data(using: .utf8),
                                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                                    recordMessage(obj)
                                }
                            }
                        }
                        lock.unlock()
                    }

                    let inHandle = inPipe.fileHandleForWriting
                    func writeRequest(_ r: [String: Any]) throws {
                        var d = try JSONSerialization.data(withJSONObject: r)
                        d.append(0x0A)
                        try inHandle.write(contentsOf: d)
                    }

                    var writeError: Error? = nil
                    do {
                        if let first = requests.first {
                            try writeRequest(first)
                            // Wait for initialize response (id: 1) up to 20s before sending initialized + follow-up calls
                            if (first["id"] as? Int) == 1 && requests.count > 1 {
                                _ = initSem.wait(timeout: .now() + .seconds(min(20, max(5, server.timeoutSeconds))))
                            }
                        }
                        for r in requests.dropFirst() {
                            if procBox.cancelled { break }
                            try writeRequest(r)
                        }
                    } catch {
                        writeError = error
                    }

                    let timeoutSec = max(20, server.timeoutSeconds)
                    let waitRes = doneSem.wait(timeout: .now() + .seconds(timeoutSec))
                    outHandle.readabilityHandler = nil
                    errHandle.readabilityHandler = nil
                    try? inHandle.close()
                    if proc.isRunning { proc.terminate() }

                    lock.lock()
                    let finalMap = collected
                    let errStr = String(data: stderrBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    lock.unlock()

                    if procBox.cancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let we = writeError, finalMap.isEmpty {
                        let detail = errStr.isEmpty ? we.localizedDescription : "\(we.localizedDescription) — \(errStr.prefix(240))"
                        cont.resume(throwing: MCPTransportError(message: "Failed writing to stdio MCP '\(server.command)': \(detail)", isAuthRequired: false))
                        return
                    }
                    if waitRes == .timedOut && finalMap.isEmpty {
                        cont.resume(throwing: MCPTransportError(
                            message: "Timed out waiting for stdio MCP '\(server.command)'. \(errStr.prefix(240))",
                            isAuthRequired: false
                        ))
                        return
                    }
                    if finalMap.isEmpty && !errStr.isEmpty {
                        cont.resume(throwing: MCPTransportError(
                            message: "Stdio MCP '\(server.command)' exited without responding: \(errStr.prefix(240))",
                            isAuthRequired: false
                        ))
                        return
                    }
                    cont.resume(returning: finalMap)
                }
            }
        } onCancel: {
            procBox.cancel()
        }
    }

    // MARK: - Scenario Upload & Async Job Polling Helpers

    private static func uploadScenarioAudioAsset(
        server: MCPServerConfig,
        sessionId: String?,
        fileUrl: URL
    ) async throws -> (assetId: String?, sessionId: String?) {
        let data = try Data(contentsOf: fileUrl)
        let mime = sniffAudioFormat(data)?.1 ?? (fileUrl.pathExtension.lowercased() == "mp3" ? "audio/mpeg" : "audio/wav")
        let upRes = try await performToolCall(
            server: server,
            sessionId: sessionId,
            toolName: "upload_asset",
            arguments: ["filename": fileUrl.lastPathComponent, "mimeType": mime, "contentLength": data.count]
        )
        let nextSid = upRes.sessionId ?? sessionId
        let txt = extractPlainText(from: upRes.result)
        guard let json = parseEmbeddedJsonObject(txt),
              let putUrlStr = (json["uploadUrl"] as? String) ?? (json["presignedUrl"] as? String),
              let putUrl = URL(string: putUrlStr) else {
            return (nil, nextSid)
        }
        var putReq = URLRequest(url: putUrl)
        putReq.httpMethod = "PUT"
        putReq.setValue(mime, forHTTPHeaderField: "Content-Type")
        putReq.httpBody = data
        let (_, putResp) = try await URLSession.shared.data(for: putReq)
        guard let http = putResp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (putResp as? HTTPURLResponse)?.statusCode ?? 0
            throw MCPTransportError(message: "Audio asset upload failed (HTTP \(code)).", isAuthRequired: false)
        }

        if let assetId = (json["assetId"] as? String) ?? (json["id"] as? String) {
            let comp = try? await performToolCall(
                server: server,
                sessionId: nextSid,
                toolName: "upload_asset_complete",
                arguments: ["assetId": assetId]
            )
            return (assetId, comp?.sessionId ?? nextSid)
        }
        return (nil, nextSid)
    }

    private static func findAsyncJobId(in obj: [String: Any], text: String) -> String? {
        for key in ["jobId", "job_id", "predictionId", "prediction_id"] {
            if let v = obj[key] as? String, !v.isEmpty { return v }
        }
        if let parsed = parseEmbeddedJsonObject(text) {
            for key in ["jobId", "job_id", "predictionId", "prediction_id"] {
                if let v = parsed[key] as? String, !v.isEmpty { return v }
            }
            if let job = parsed["job"] as? [String: Any], let id = job["jobId"] as? String ?? job["id"] as? String {
                return id
            }
        }
        return nil
    }

    private static func pollRemoteAsyncJob(
        server: MCPServerConfig,
        sessionId: String?,
        remoteJobId: String,
        hasJobsWait: Bool,
        hasJobGet: Bool,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> [String: Any]? {
        if hasJobsWait {
            onStatus("Waiting for remote audio job \(remoteJobId)…")
            let res = try await performToolCall(
                server: server,
                sessionId: sessionId,
                toolName: "jobs_wait",
                arguments: ["jobIds": [remoteJobId]]
            )
            return res.result
        }
        if hasJobGet {
            let terminalStatuses: Set<String> = ["success", "succeeded", "completed", "done", "failed", "failure", "error", "cancelled", "canceled"]
            let activeStatuses: Set<String> = ["queued", "pending", "starting", "running", "processing", "in_progress", "in-progress"]
            for attempt in 1...60 {
                try Task.checkCancellation()
                onStatus("Polling remote job \(remoteJobId) (\(attempt)/60)…")
                let res = try await performToolCall(
                    server: server,
                    sessionId: sessionId,
                    toolName: "job_get",
                    arguments: ["jobId": remoteJobId]
                )
                let txt = extractPlainText(from: res.result)
                if let parsed = parseEmbeddedJsonObject(txt) {
                    let jobObj = (parsed["job"] as? [String: Any]) ?? parsed
                    let statusVal = ((jobObj["status"] as? String) ?? (jobObj["state"] as? String) ?? "").lowercased()
                    if terminalStatuses.contains(statusVal) {
                        return res.result
                    }
                    if let errStr = jobObj["error"] as? String, !errStr.isEmpty {
                        return res.result
                    }
                    if let errObj = jobObj["error"] as? [String: Any], !errObj.isEmpty {
                        return res.result
                    }
                    if activeStatuses.contains(statusVal) {
                        try await Task.sleep(for: .seconds(2))
                        continue
                    }
                }
                let low = txt.lowercased()
                if low.contains("succeeded") || low.contains("completed") || low.contains(".wav") || low.contains(".mp3") {
                    return res.result
                }
                try await Task.sleep(for: .seconds(2))
            }
        }
        return nil
    }

    // MARK: - Universal Audio Output Extractor (Native MCP Audio, Data URIs, URLs & Local Paths)

    private static func extractAudioAssets(from result: [String: Any], server: MCPServerConfig) async -> [MCPOutputAudioAsset] {
        var assets: [MCPOutputAudioAsset] = []
        var seenSources = Set<String>()

        func appendSaved(data: Data, ext: String, mime: String, sourceTag: String, sourceUrl: String? = nil) {
            guard !data.isEmpty, !seenSources.contains(sourceTag) else { return }
            seenSources.insert(sourceTag)
            let salt = UUID().uuidString.prefix(6)
            let name = "ai_\(Int(Date().timeIntervalSince1970))_\(salt)_\(assets.count + 1).\(ext)"
            let dst = outputCacheDir.appendingPathComponent(name)
            do {
                try data.write(to: dst, options: .atomic)
                let dur = (try? AVAudioPlayer(contentsOf: dst))?.duration
                assets.append(MCPOutputAudioAsset(
                    index: assets.count,
                    localPath: dst.path,
                    filename: name,
                    mimeType: mime,
                    bytes: data.count,
                    durationSec: dur,
                    sourceUrl: sourceUrl
                ))
            } catch {}
        }

        // 1. Native MCP content blocks (`audio`, `resource`, `text`)
        var candidateUrls: [String] = []
        var candidateLocalPaths: [String] = []

        if let content = result["content"] as? [[String: Any]] {
            for block in content {
                let type = (block["type"] as? String)?.lowercased() ?? ""
                if type == "audio", let b64 = block["data"] as? String, let data = Data(base64Encoded: b64) {
                    let mime = (block["mimeType"] as? String) ?? "audio/wav"
                    let ext = extForAudioMime(mime) ?? sniffAudioFormat(data)?.0 ?? "wav"
                    appendSaved(data: data, ext: ext, mime: mime, sourceTag: "b64:\(data.count):\(assets.count)")
                } else if type == "resource", let res = block["resource"] as? [String: Any] {
                    let mime = (res["mimeType"] as? String) ?? ""
                    if let blob = res["blob"] as? String, let data = Data(base64Encoded: blob),
                       (mime.lowercased().hasPrefix("audio/") || sniffAudioFormat(data) != nil) {
                        let sniffed = sniffAudioFormat(data)
                        let ext = extForAudioMime(mime) ?? sniffed?.0 ?? "wav"
                        appendSaved(data: data, ext: ext, mime: mime.isEmpty ? (sniffed?.1 ?? "audio/wav") : mime, sourceTag: "res:\(data.count):\(assets.count)")
                    }
                    if let uri = res["uri"] as? String {
                        if uri.hasPrefix("http://") || uri.hasPrefix("https://") { candidateUrls.append(uri) }
                        else if uri.hasPrefix("file://"), let u = URL(string: uri) { candidateLocalPaths.append(u.path) }
                    }
                } else if type == "text", let txt = block["text"] as? String {
                    extractCandidatesFromText(txt, dataUris: { data, ext, mime in
                        appendSaved(data: data, ext: ext, mime: mime, sourceTag: "datauri:\(data.count):\(assets.count)")
                    }, urls: &candidateUrls, localPaths: &candidateLocalPaths)
                }
            }
        }

        // 2. Also walk `structuredContent` or top-level JSON fields for audio URLs/paths
        collectUrlsAndPathsRecursively(result, urls: &candidateUrls, localPaths: &candidateLocalPaths)

        // 3. Import verified local audio files returned by local `stdio` servers
        for path in candidateLocalPaths {
            guard !seenSources.contains("file:\(path)"),
                  FileManager.default.fileExists(atPath: path) else { continue }
            let url = URL(fileURLWithPath: path)
            if let data = try? Data(contentsOf: url), let sniff = sniffAudioFormat(data) {
                appendSaved(data: data, ext: sniff.0, mime: sniff.1, sourceTag: "file:\(path)", sourceUrl: path)
            }
        }

        // 4. Download & verify remote HTTPS audio URLs (capped at 128 MB)
        for urlStr in candidateUrls.prefix(8) {
            guard !seenSources.contains("url:\(urlStr)"),
                  let u = URL(string: urlStr),
                  (u.scheme == "https" || u.scheme == "http") else { continue }
            var req = URLRequest(url: u)
            req.timeoutInterval = 45
            // Include auth headers only if same host as MCP server
            if let srvHost = URL(string: server.url)?.host, srvHost == u.host {
                applyAuthHeaders(to: &req, server: server)
            }
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               data.count > 128, data.count <= 128 * 1024 * 1024 {
                let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let sniff = sniffAudioFormat(data)
                if let sniff {
                    appendSaved(data: data, ext: sniff.0, mime: sniff.1, sourceTag: "url:\(urlStr)", sourceUrl: urlStr)
                } else if ct.contains("audio/") {
                    let ext = extForAudioMime(ct) ?? "mp3"
                    appendSaved(data: data, ext: ext, mime: ct, sourceTag: "url:\(urlStr)", sourceUrl: urlStr)
                }
            }
        }

        return assets
    }

    private static func extractCandidatesFromText(
        _ txt: String,
        dataUris: (Data, String, String) -> Void,
        urls: inout [String],
        localPaths: inout [String]
    ) {
        // Data URIs: data:audio/...;base64,...
        if let regex = try? NSRegularExpression(pattern: #"data:(audio/[a-zA-Z0-9.+-]+);base64,([A-Za-z0-9+/=]+)"#) {
            let ns = txt as NSString
            for m in regex.matches(in: txt, range: NSRange(location: 0, length: ns.length)) {
                let mime = ns.substring(with: m.range(at: 1))
                let b64 = ns.substring(with: m.range(at: 2))
                if let data = Data(base64Encoded: b64) {
                    let ext = extForAudioMime(mime) ?? sniffAudioFormat(data)?.0 ?? "wav"
                    dataUris(data, ext, mime)
                }
            }
        }
        // HTTP(S) URLs
        if let regex = try? NSRegularExpression(pattern: #"https?://[^\s"'<>)\]}]+"#) {
            let ns = txt as NSString
            for m in regex.matches(in: txt, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
                if looksLikeAudioUrlOrAsset(raw) { urls.append(raw) }
            }
        }
        // Local macOS paths to audio files
        if let regex = try? NSRegularExpression(pattern: #"/(?:Users|tmp|var|private|Volumes)[^\s"'<>)\]}]+\.(?:wav|mp3|flac|ogg|opus|m4a|aac|aiff|aif)"#, options: .caseInsensitive) {
            let ns = txt as NSString
            for m in regex.matches(in: txt, range: NSRange(location: 0, length: ns.length)) {
                localPaths.append(ns.substring(with: m.range))
            }
        }
    }

    private static func collectUrlsAndPathsRecursively(_ val: Any, urls: inout [String], localPaths: inout [String]) {
        if let dict = val as? [String: Any] {
            for (_, v) in dict { collectUrlsAndPathsRecursively(v, urls: &urls, localPaths: &localPaths) }
        } else if let arr = val as? [Any] {
            for v in arr { collectUrlsAndPathsRecursively(v, urls: &urls, localPaths: &localPaths) }
        } else if let s = val as? String {
            if (s.hasPrefix("https://") || s.hasPrefix("http://")) && looksLikeAudioUrlOrAsset(s) {
                urls.append(s)
            } else if s.hasPrefix("/") && looksLikeAudioFilePath(s) {
                localPaths.append(s)
            }
        }
    }

    private static func looksLikeAudioUrlOrAsset(_ s: String) -> Bool {
        let low = s.lowercased()
        let exts = [".wav", ".mp3", ".flac", ".ogg", ".opus", ".m4a", ".aac", ".aiff", ".aif", ".webm"]
        if exts.contains(where: { low.contains($0) }) { return true }
        return low.contains("audio") || low.contains("fal.media") || low.contains("replicate.delivery")
            || low.contains("cdn.scenario") || low.contains("elevenlabs") || low.contains("storage.googleapis")
    }

    private static func looksLikeAudioFilePath(_ s: String) -> Bool {
        let low = s.lowercased()
        return [".wav", ".mp3", ".flac", ".ogg", ".opus", ".m4a", ".aac", ".aiff", ".aif"].contains { low.hasSuffix($0) }
    }

    private nonisolated static func sniffAudioFormat(_ data: Data) -> (String, String)? {
        guard data.count >= 12 else { return nil }
        let b = [UInt8](data.prefix(12))
        // RIFF....WAVE
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x41 && b[10] == 0x56 && b[11] == 0x45 {
            return ("wav", "audio/wav")
        }
        // fLaC
        if b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43 {
            return ("flac", "audio/flac")
        }
        // OggS
        if b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53 {
            return ("ogg", "audio/ogg")
        }
        // FORM....AIFF/AIFC
        if b[0] == 0x46 && b[1] == 0x4F && b[2] == 0x52 && b[3] == 0x4D &&
           b[8] == 0x41 && b[9] == 0x49 && b[10] == 0x46 {
            return ("aiff", "audio/aiff")
        }
        // ID3 or MPEG sync frame (MP3 / ADTS AAC)
        if (b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) ||
           (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) {
            return ("mp3", "audio/mpeg")
        }
        // ISO BMFF `ftyp` — verify brand is audio/M4A/MP4 (exclude HEIC/AVIF/QuickTime video!)
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 {
            let brand = String(bytes: b[8..<12], encoding: .ascii)?.lowercased() ?? ""
            let excludedBrands: Set<String> = ["heic", "heix", "hevc", "hevx", "avif", "avis", "mif1", "msf1", "jp2 ", "qt  "]
            let audioBrands: Set<String> = ["m4a ", "m4b ", "m4p ", "mp41", "mp42", "isom", "dash", "aac ", "f4a ", "3gp4", "3gp5"]
            if !excludedBrands.contains(brand) && audioBrands.contains(brand) {
                return ("m4a", "audio/mp4")
            }
        }
        return nil
    }

    private static func extForAudioMime(_ mime: String) -> String? {
        let m = mime.lowercased()
        if m.contains("wav") { return "wav" }
        if m.contains("mpeg") || m.contains("mp3") { return "mp3" }
        if m.contains("flac") { return "flac" }
        if m.contains("ogg") { return "ogg" }
        if m.contains("opus") { return "opus" }
        if m.contains("mp4") || m.contains("m4a") { return "m4a" }
        if m.contains("aac") { return "aac" }
        if m.contains("aiff") { return "aiff" }
        return nil
    }

    private nonisolated static func encodeAudioFile(_ url: URL, mode: MCPAudioDeliveryMode) throws -> String {
        switch mode {
        case .filePath, .scenarioUpload:
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw MCPTransportError(message: "Audio file could not be read: \(url.lastPathComponent)", isAuthRequired: false)
            }
            return url.path
        case .base64Wav:
            let data = try Data(contentsOf: url)
            return data.base64EncodedString()
        case .dataUriWav, .dataUriMp3:
            let data = try Data(contentsOf: url)
            let b64 = data.base64EncodedString()
            let detectedMime = sniffAudioFormat(data)?.1 ?? {
                switch url.pathExtension.lowercased() {
                case "mp3": return "audio/mpeg"
                case "flac": return "audio/flac"
                case "ogg": return "audio/ogg"
                case "opus": return "audio/opus"
                case "m4a": return "audio/mp4"
                case "aiff", "aif": return "audio/aiff"
                default: return mode == .dataUriMp3 ? "audio/mpeg" : "audio/wav"
                }
            }()
            return "data:\(detectedMime);base64,\(b64)"
        }
    }

    private static func formatServerInfo(_ initRes: [String: Any]) -> String {
        if let info = initRes["serverInfo"] as? [String: Any] {
            let name = (info["name"] as? String) ?? "MCP Server"
            let ver = (info["version"] as? String) ?? ""
            return ver.isEmpty ? name : "\(name) v\(ver)"
        }
        return "Connected MCP"
    }

    private static func parseToolsList(_ result: [String: Any]) -> [MCPToolSpec] {
        guard let arr = result["tools"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            let title = item["title"] as? String
            let desc = (item["description"] as? String) ?? ""
            let schemaObj = item["inputSchema"] ?? ["type": "object", "properties": [:]]
            let schemaJson: String = {
                guard let d = try? JSONSerialization.data(withJSONObject: schemaObj),
                      let s = String(data: d, encoding: .utf8) else {
                    return "{\"type\":\"object\",\"properties\":{}}"
                }
                return s
            }()
            return MCPToolSpec(name: name, title: title, description: desc, inputSchemaJson: schemaJson)
        }
    }

    private static func extractPlainText(from result: [String: Any]) -> String {
        if let content = result["content"] as? [[String: Any]] {
            let parts = content.compactMap { block -> String? in
                if (block["type"] as? String) == "text" { return block["text"] as? String }
                return nil
            }
            if !parts.isEmpty { return parts.joined(separator: "\n") }
        }
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted]),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return ""
    }

    private static func parseEmbeddedJsonObject(_ text: String) -> [String: Any]? {
        if let d = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            return obj
        }
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end {
            let slice = String(text[start...end])
            if let d = slice.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                return obj
            }
        }
        return nil
    }
}
