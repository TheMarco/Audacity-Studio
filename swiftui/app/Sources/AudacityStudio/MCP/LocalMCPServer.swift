import Foundation
import Network
import Security
import CAudacityEngine
#if canImport(NeuralHub)
import NeuralHub
#endif

// ============================================================================
// Audacity Studio Local MCP Server (Agent Hub)
// Streamable HTTP JSON-RPC 2.0 on 127.0.0.1:<port>/mcp with Keychain Bearer Auth
// Exposes 22 live Audio Studio tools, 4 MCP resources, and 4 studio prompts
// ============================================================================

struct LocalMCPActivityItem: Identifiable {
    let id = UUID()
    let timestamp: Date
    let method: String
    let detail: String
    let ok: Bool
}

struct LocalMCPToolDoc: Identifiable {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    var id: String { name }
}

@Observable
@MainActor
final class LocalMCPServerManager {
    var isRunning: Bool = false
    var port: UInt16 = 47421
    var authToken: String = ""
    var requireBearerAuth: Bool = true
    var autoStartOnLaunch: Bool = false
    var requestCount: Int = 0
    var lastError: String? = nil
    var recentActivity: [LocalMCPActivityItem] = []

    var endpointURL: String { "http://127.0.0.1:\(port)/mcp" }

    @ObservationIgnored private var listener: NWListener? = nil
    @ObservationIgnored private let netQueue = DispatchQueue(label: "audacity.local.mcp.server", qos: .userInitiated)
    @ObservationIgnored private weak var store: StudioStore? = nil

    private static let tokenKeychainAccount = "local-mcp-server-bearer-token"
    private static let prefPortKey = "AudacityStudio.localMcpPort"
    private static let prefAutoStartKey = "AudacityStudio.localMcpAutoStart"
    private static let prefRequireAuthKey = "AudacityStudio.localMcpRequireAuth"

    init() {
        let d = UserDefaults.standard
        let savedPort = d.integer(forKey: Self.prefPortKey)
        if savedPort >= 1024 && savedPort <= 65535 {
            port = UInt16(savedPort)
        }
        autoStartOnLaunch = d.bool(forKey: Self.prefAutoStartKey)
        if d.object(forKey: Self.prefRequireAuthKey) != nil {
            requireBearerAuth = d.bool(forKey: Self.prefRequireAuthKey)
        }
    }

    func attach(store: StudioStore) {
        self.store = store
        if autoStartOnLaunch && !isRunning {
            start()
        }
    }

    func setAutoStart(_ enabled: Bool) {
        autoStartOnLaunch = enabled
        UserDefaults.standard.set(enabled, forKey: Self.prefAutoStartKey)
    }

    func setRequireAuth(_ required: Bool) {
        requireBearerAuth = required
        if listener != nil { prepareTokenIfNeeded() }
        UserDefaults.standard.set(required, forKey: Self.prefRequireAuthKey)
    }

    func setPort(_ newPort: UInt16) {
        let clamped = max(UInt16(1024), newPort)
        port = clamped
        UserDefaults.standard.set(Int(clamped), forKey: Self.prefPortKey)
        if isRunning {
            stop()
            start()
        }
    }

    // Opening an audio project should never need a Keychain for an unused
    // server. Prepare it only on start or an explicit connection action.
    func prepareTokenIfNeeded() {
        guard requireBearerAuth, authToken.isEmpty else { return }
        switch MCPKeychainVault.readStatus(account: Self.tokenKeychainAccount) {
        case .found(let existing) where existing.hasPrefix("as_") && existing.count >= 24:
            authToken = existing
        case .notFound, .found:
            rotateToken()
        case .error(let status):
            // Never overwrite/rotate the Keychain item on transient Keychain read errors (e.g. locked keychain).
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            authToken = "as_" + bytes.map { String(format: "%02x", $0) }.joined()
            lastError = "Keychain unavailable (OSStatus \(status)); using temporary session token."
        }
    }

    func rotateToken() {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let fresh = "as_\(hex)"
        authToken = fresh
        _ = MCPKeychainVault.write(account: Self.tokenKeychainAccount, secret: fresh)
    }

    func clearActivity() {
        recentActivity.removeAll()
    }

    func start() {
        guard !isRunning else { return }
        lastError = nil
        prepareTokenIfNeeded()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                lastError = "Invalid port \(port)"
                return
            }
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            let nw = try NWListener(using: params)
            listener = nw
            nw.stateUpdateHandler = { [weak self, weak nw] state in
                Task { @MainActor [weak self] in
                    guard let self, let nw, self.listener === nw else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.lastError = nil
                        self.writeConnectionMetaFile()
                    case .waiting(let err):
                        self.isRunning = false
                        self.lastError = "Port \(self.port) unavailable (\(err.localizedDescription)). Choose another port."
                        nw.cancel()
                        self.listener = nil
                        self.writeConnectionMetaFile()
                    case .failed(let err):
                        self.isRunning = false
                        self.lastError = "Listener failed: \(err.localizedDescription)"
                        self.listener = nil
                        self.writeConnectionMetaFile()
                    case .cancelled:
                        self.isRunning = false
                        self.listener = nil
                    default:
                        break
                    }
                }
            }
            nw.newConnectionHandler = { [weak self] conn in
                self?.acceptConnection(conn)
            }
            nw.start(queue: netQueue)
        } catch {
            lastError = "Could not bind 127.0.0.1:\(port): \(error.localizedDescription)"
            isRunning = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        writeConnectionMetaFile()
    }

    private func writeConnectionMetaFile() {
        let meta: [String: Any] = [
            "running": isRunning,
            "endpoint": endpointURL,
            "port": Int(port),
            "authRequired": requireBearerAuth,
            "protocol": "streamable-http",
            "version": StudioVersion.current
        ]
        let url = StudioStore.appSupportDir.appendingPathComponent("agent-mcp-connection.json")
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Config Snippets for External AI Clients (Claude Code / Cursor / Antigravity)

    func claudeCursorConfigJson(masked: Bool = false) -> String {
        let tok = masked ? "as_••••••••••••••••••••••••••••" : authToken
        if requireBearerAuth {
            return """
            {
              "mcpServers": {
                "audacity-studio": {
                  "type": "http",
                  "url": "\(endpointURL)",
                  "headers": {
                    "Authorization": "Bearer \(tok)"
                  }
                }
              }
            }
            """
        }
        return """
        {
          "mcpServers": {
            "audacity-studio": {
              "type": "http",
              "url": "\(endpointURL)"
            }
          }
        }
        """
    }

    func antigravityConfigJson(masked: Bool = false) -> String {
        let tok = masked ? "as_••••••••••••••••••••••••••••" : authToken
        if requireBearerAuth {
            return """
            {
              "mcpServers": {
                "audacity-studio": {
                  "serverUrl": "\(endpointURL)",
                  "headers": {
                    "Authorization": "Bearer \(tok)"
                  }
                }
              }
            }
            """
        }
        return """
        {
          "mcpServers": {
            "audacity-studio": {
              "serverUrl": "\(endpointURL)"
            }
          }
        }
        """
    }

    // MARK: - Loopback HTTP/1.1 Request Framing (Chunked, 100-Continue, Large Payloads, Idle Timeout)

    private final class HTTPConnState: @unchecked Sendable {
        var buffer = Data()
        var sentContinue = false
        var finished = false
    }

    nonisolated private func acceptConnection(_ conn: NWConnection) {
        let state = HTTPConnState()
        conn.start(queue: netQueue)
        // Guard against slowloris / leaked idle sockets
        netQueue.asyncAfter(deadline: .now() + 15) {
            if !state.finished {
                state.finished = true
                conn.cancel()
            }
        }
        receiveHTTP(conn: conn, state: state)
    }

    nonisolated private static let requestLimit = 64 * 1024 * 1024

    nonisolated static func decodeChunkedBody(_ raw: Data) -> (complete: Bool, decoded: Data, malformed: Bool) {
        var out = Data()
        var cursor = raw.startIndex
        let crlf = Data([0x0D, 0x0A])
        while true {
            guard let lineEnd = raw.range(of: crlf, in: cursor..<raw.endIndex) else {
                return (false, out, false)
            }
            let sizeLine = String(data: raw[cursor..<lineEnd.lowerBound], encoding: .ascii) ?? ""
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexPart.isEmpty, let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return (false, Data(), true)
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                // Consume optional trailer lines ending with empty \r\n (or immediate \r\n)
                if raw[cursor...].starts(with: crlf) {
                    return (true, out, false)
                }
                if raw.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A]), in: cursor..<raw.endIndex) != nil {
                    return (true, out, false)
                }
                return (false, out, false)
            }
            guard chunkSize <= requestLimit - out.count else { return (false, Data(), true) }
            guard raw.endIndex - cursor >= chunkSize + 2 else {
                return (false, out, false)
            }
            out.append(raw[cursor..<(cursor + chunkSize)])
            guard raw[cursor + chunkSize] == 0x0D && raw[cursor + chunkSize + 1] == 0x0A else {
                return (false, Data(), true)
            }
            cursor += chunkSize + 2
        }
    }

    nonisolated private func receiveHTTP(conn: NWConnection, state: HTTPConnState) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self, !state.finished else { conn.cancel(); return }
            if let data, !data.isEmpty { state.buffer.append(data) }
            if state.buffer.count > Self.requestLimit {
                state.finished = true
                self.sendHTTP(conn: conn, status: "413 Payload Too Large", body: Data("{\"error\":\"Payload too large\"}".utf8))
                return
            }

            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let hdrRange = state.buffer.range(of: sep) {
                let hdrData = state.buffer.subdata(in: 0..<hdrRange.lowerBound)
                let bodyStart = hdrRange.upperBound
                let hdrStr = String(data: hdrData, encoding: .utf8) ?? ""
                let lines = hdrStr.components(separatedBy: "\r\n")
                let reqLine = lines.first?.components(separatedBy: " ") ?? []
                let method = reqLine.first ?? "GET"
                let rawTarget = reqLine.count >= 2 ? reqLine[1] : "/"
                let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                // Honor HTTP/1.1 Expect: 100-continue immediately so clients don't stall 1s!
                if !state.sentContinue, let expect = headers["expect"]?.lowercased(), expect.contains("100-continue") {
                    state.sentContinue = true
                    conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }

                let isChunked = (headers["transfer-encoding"]?.lowercased().contains("chunked") == true)
                var readyBody: Data? = nil

                if isChunked {
                    let bodySlice = state.buffer.subdata(in: bodyStart..<state.buffer.count)
                    let chunkRes = Self.decodeChunkedBody(bodySlice)
                    if chunkRes.malformed {
                        state.finished = true
                        self.sendHTTP(conn: conn, status: "400 Bad Request", body: Data("{\"error\":\"Malformed chunked encoding\"}".utf8))
                        return
                    }
                    if chunkRes.complete {
                        readyBody = chunkRes.decoded
                    }
                } else {
                    var contentLen = 0
                    if let clStr = headers["content-length"] {
                        guard let parsed = Int(clStr), (0...Self.requestLimit).contains(parsed) else {
                            state.finished = true
                            self.sendHTTP(conn: conn, status: "400 Bad Request", body: Data("{\"error\":\"Invalid Content-Length\"}".utf8))
                            return
                        }
                        contentLen = parsed
                    }
                    let haveBody = state.buffer.count - bodyStart
                    if haveBody >= contentLen {
                        readyBody = contentLen > 0 ? state.buffer.subdata(in: bodyStart..<(bodyStart + contentLen)) : Data()
                    }
                }

                if let bodyData = readyBody {
                    state.finished = true
                    Task { @MainActor [weak self] in
                        guard let self else { conn.cancel(); return }
                        let (status, respBytes, extraHeaders) = await self.handleHTTPRequest(method: method, path: path, headers: headers, body: bodyData)
                        self.sendHTTP(conn: conn, status: status, body: respBytes, extraHeaders: extraHeaders)
                    }
                    return
                }
            }

            if isComplete || error != nil {
                state.finished = true
                conn.cancel()
            } else {
                self.receiveHTTP(conn: conn, state: state)
            }
        }
    }

    nonisolated private func sendHTTP(conn: NWConnection, status: String, body: Data, extraHeaders: [String: String] = [:]) {
        var hdrLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "MCP-Protocol-Version: 2025-03-26",
            "Cache-Control: no-store",
            "Connection: close"
        ]
        for (k, v) in extraHeaders {
            hdrLines.append("\(k): \(v)")
        }
        var out = Data((hdrLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ba = Array(a.utf8), bb = Array(b.utf8)
        guard ba.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ba.count { diff |= (ba[i] ^ bb[i]) }
        return diff == 0
    }

    func handleHTTPRequest(method: String, path: String, headers: [String: String], body: Data) async -> (String, Data, [String: String]) {
        if let origin = headers["origin"], origin != "http://127.0.0.1:\(port)" {
            return ("403 Forbidden", Data(), [:])
        }
        if method == "OPTIONS" {
            return ("204 No Content", Data(), [
                "Access-Control-Allow-Origin": "http://127.0.0.1:\(port)",
                "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
                "Access-Control-Allow-Headers": "Content-Type, Authorization, Accept, MCP-Protocol-Version, Mcp-Session-Id"
            ])
        }
        if method == "GET" && (path == "/health" || path == "/") {
            let info: [String: Any] = ["ok": true, "service": "audacity-studio-mcp", "version": StudioVersion.current, "endpoint": endpointURL]
            let d = (try? JSONSerialization.data(withJSONObject: info)) ?? Data()
            return ("200 OK", d, [:])
        }
        if method == "GET" && path == "/mcp" {
            // Streamable HTTP spec: 405 Method Not Allowed when server does not provide a standalone SSE stream
            return ("405 Method Not Allowed", Data("{\"error\":\"Standalone SSE GET not enabled; use POST /mcp\"}".utf8), ["Allow": "POST, DELETE, OPTIONS"])
        }
        guard (method == "POST" || method == "DELETE") && (path == "/mcp" || path == "/") else {
            return ("404 Not Found", Data("{\"error\":\"Use POST /mcp\"}".utf8), [:])
        }

        // Strict Bearer token check (constant-time)
        if requireBearerAuth {
            let authHdr = headers["authorization"] ?? ""
            let expected = "Bearer \(authToken)"
            if !Self.constantTimeEqual(authHdr, expected) {
                logActivity(method: "AUTH", detail: "Rejected unauthorized request", ok: false)
                return ("401 Unauthorized", Data("{\"error\":\"Missing or invalid Bearer token\"}".utf8), [:])
            }
        }

        if method == "DELETE" {
            return ("204 No Content", Data(), [:])
        }

        guard let parsedJson = try? JSONSerialization.jsonObject(with: body) else {
            return ("400 Bad Request", Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}".utf8), [:])
        }

        // Support JSON-RPC 2.0 batch arrays
        if let batch = parsedJson as? [[String: Any]] {
            guard !batch.isEmpty else {
                return ("400 Bad Request", Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Empty batch\"}}".utf8), [:])
            }
            var responses: [[String: Any]] = []
            for item in batch {
                guard let m = item["method"] as? String else {
                    responses.append(rpcErr(id: item["id"], code: -32600, message: "Invalid Request"))
                    continue
                }
                requestCount += 1
                if m.hasPrefix("notifications/") && item["id"] == nil {
                    continue
                }
                let p = (item["params"] as? [String: Any]) ?? [:]
                responses.append(await dispatchRPC(id: item["id"], method: m, params: p))
            }
            if responses.isEmpty {
                return ("202 Accepted", Data(), [:])
            }
            let bytes = (try? JSONSerialization.data(withJSONObject: responses)) ?? Data()
            return ("200 OK", bytes, [:])
        }

        guard let rpc = parsedJson as? [String: Any],
              let rpcMethod = rpc["method"] as? String else {
            return ("400 Bad Request", Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}".utf8), [:])
        }

        requestCount += 1
        let rpcId = rpc["id"]
        let params = (rpc["params"] as? [String: Any]) ?? [:]

        // JSON-RPC notifications have no `id`
        if rpcMethod.hasPrefix("notifications/") && rpcId == nil {
            return ("202 Accepted", Data(), [:])
        }

        let responseObj = await dispatchRPC(id: rpcId, method: rpcMethod, params: params)
        let bytes = (try? JSONSerialization.data(withJSONObject: responseObj)) ?? Data()
        return ("200 OK", bytes, [:])
    }

    private func logActivity(method: String, detail: String, ok: Bool) {
        recentActivity.insert(LocalMCPActivityItem(timestamp: Date(), method: method, detail: detail, ok: ok), at: 0)
        if recentActivity.count > 60 { recentActivity = Array(recentActivity.prefix(60)) }
    }

    // MARK: - MCP JSON-RPC 2.0 Dispatcher

    private func rpcOk(id: Any?, result: Any) -> [String: Any] {
        var obj: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { obj["id"] = id } else { obj["id"] = NSNull() }
        return obj
    }

    private func rpcErr(id: Any?, code: Int, message: String) -> [String: Any] {
        var obj: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        if let id { obj["id"] = id } else { obj["id"] = NSNull() }
        return obj
    }

    private func dispatchRPC(id: Any?, method: String, params: [String: Any]) async -> [String: Any] {
        switch method {
        case "initialize":
            logActivity(method: "initialize", detail: "Client handshake completed", ok: true)
            return rpcOk(id: id, result: [
                "protocolVersion": "2025-03-26",
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false],
                    "prompts": ["listChanged": false]
                ],
                "serverInfo": ["name": "audacity-studio", "version": StudioVersion.current]
            ])

        case "ping":
            return rpcOk(id: id, result: [:])

        case "tools/list":
            var toolList: [[String: Any]] = Self.toolCatalog.map { t in
                ["name": t.name, "description": t.description, "inputSchema": t.inputSchema]
            }
            if requireBearerAuth { toolList.append(contentsOf: Self.hubToolList()) }
            return rpcOk(id: id, result: ["tools": toolList])

        case "tools/call":
            guard let name = params["name"] as? String else {
                return rpcErr(id: id, code: -32602, message: "Missing tool name")
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let (ok, text) = await executeToolAsync(name: name, args: args)
            logActivity(method: name, detail: String(text.prefix(110)), ok: ok)
            return rpcOk(id: id, result: [
                "content": [["type": "text", "text": text]],
                "isError": !ok
            ])

        case "resources/list":
            return rpcOk(id: id, result: ["resources": Self.resourceCatalog])

        case "resources/read":
            guard let uri = params["uri"] as? String else {
                return rpcErr(id: id, code: -32602, message: "Missing resource uri")
            }
            guard let text = readResource(uri: uri) else {
                return rpcErr(id: id, code: -32002, message: "Resource not found: \(uri)")
            }
            return rpcOk(id: id, result: [
                "contents": [["uri": uri, "mimeType": "application/json", "text": text]]
            ])

        case "prompts/list":
            return rpcOk(id: id, result: ["prompts": Self.promptCatalog])

        case "prompts/get":
            guard let name = params["name"] as? String else {
                return rpcErr(id: id, code: -32602, message: "Missing prompt name")
            }
            guard let promptText = renderPrompt(name: name) else {
                return rpcErr(id: id, code: -32602, message: "Unknown prompt: \(name)")
            }
            return rpcOk(id: id, result: [
                "description": name,
                "messages": [["role": "user", "content": ["type": "text", "text": promptText]]]
            ])

        default:
            return rpcErr(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - 22 Live Audio Studio Tools (Executed Synchronously on @MainActor!)

    func executeTool(name: String, args: [String: Any]) -> (Bool, String) {
        guard let store else { return (false, "Audacity Studio session is not ready.") }

        // Validate before narrowing bridge arguments or dispatching any edit.
        for key in ["fftSize", "startThreshold", "stopThreshold", "channels", "cents", "curve",
                    "slotIndex", "fromIndex", "toIndex", "stateIndex", "steps"] where args[key] != nil && !(args[key] is NSNull) {
            if key == "steps" && name == "audacity_batch_execute" { continue }
            guard let value = args[key] as? NSNumber, Int32(exactly: value) != nil else {
                return (false, "Expected a 32-bit integer for \(key).")
            }
        }
        for key in ["trackId", "targetTrackId", "clipId", "destTrackId", "labelTrackId", "labelId"] where args[key] != nil && !(args[key] is NSNull) {
            guard let value = args[key] as? NSNumber, Int64(exactly: value) != nil else {
                return (false, "Expected a 64-bit integer for \(key).")
            }
        }
        func dbl(_ k: String, _ def: Double = 0.0) -> Double { (args[k] as? NSNumber)?.doubleValue ?? def }
        func i64(_ k: String, _ def: Int64 = -1) -> Int64 { (args[k] as? NSNumber)?.int64Value ?? def }
        func intVal(_ k: String, _ def: Int = 0) -> Int { (args[k] as? NSNumber)?.intValue ?? def }
        func str(_ k: String, _ def: String = "") -> String { (args[k] as? String) ?? def }
        func boolVal(_ k: String, _ def: Bool = false) -> Bool { (args[k] as? Bool) ?? def }

        func jsonString(_ obj: Any) -> String {
            guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let s = String(data: d, encoding: .utf8) else { return "{}" }
            return s
        }

        func lastEngineErr(_ fallback: String) -> String {
            let e = String(cString: au_engine_last_error())
            return e.isEmpty ? fallback : e
        }

        switch name {
        case "audacity_project_state":
            var snap = AUTransportSnapshot()
            guard au_transport_poll_fast(&snap) else { return (false, lastEngineErr("Failed to read transport")) }
            guard let raw = au_state_snapshot_json() else { return (false, "Failed to read snapshot") }
            let s = String(cString: raw)
            au_engine_free_string(raw)
            if let data = s.data(using: .utf8),
               var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                var loud = AULoudnessSnapshot()
                _ = au_loudness_poll_fast(&loud)
                var transport: [String: Any] = [
                    "playing": snap.playing,
                    "paused": snap.paused,
                    "recording": snap.recording,
                    "recordingPending": snap.recording_pending,
                    "recordingInterrupted": snap.recording_interrupted,
                    "recoveryFailed": snap.recovery_failed,
                    "monitoring": snap.monitoring,
                    "loopEnabled": snap.loop_enabled,
                    "loopStart": snap.loop_start,
                    "loopEnd": snap.loop_end,
                    "playhead": snap.playhead,
                    "playbackSpeed": snap.speed,
                    "masterGainDb": Double(au_master_get_gain_db()),
                    "lufsMomentary": Double(loud.momentary_lufs),
                    "lufsShortTerm": Double(loud.short_term_lufs),
                    "lufsIntegrated": Double(loud.integrated_lufs),
                    "loudnessIncomplete": loud.incomplete,
                    "truePeakMaxDbtp": Double(loud.true_peak_max)
                ]
                let firstDropout = au_transport_first_dropout()
                if firstDropout >= 0 { transport["firstDropout"] = firstDropout }
                obj["transport"] = transport
                return (true, jsonString(obj))
            }
            return (true, s)

        case "audacity_new_project":
            let sr = dbl("sampleRate", 48000.0)
            guard (8000...384000).contains(sr) else {
                return (false, "Sample rate must be between 8000 and 384000 Hz.")
            }
            guard store.refreshSnapshot(), !store.telemetry.hasRecordingTake && !store.snapshot.dirty else {
                return (false, "Finish recording and save or discard the current project in Audacity Studio first.")
            }
            let ok = au_project_new(sr)
            if ok {
                store.resetWorkspaceUIState()
                store.refreshSnapshot(invalidateWaveforms: true)
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: name, detail: "New project @ \(Int(sr)) Hz")
            }
            return (ok, ok ? "{\"ok\":true,\"sampleRate\":\(sr)}" : lastEngineErr("Failed to create project"))

        case "audacity_analyze_loudness":
            let t0 = dbl("t0", 0.0)
            let t1 = dbl("t1", 0.0)
            let selOnly = boolVal("selectedTracksOnly", false)
            guard let raw = au_analyze_loudness_json(t0, t1, selOnly) else { return (false, "Loudness analysis failed") }
            let s = String(cString: raw)
            au_engine_free_string(raw)
            return (true, s)

        case "audacity_normalize_loudness":
            let target = dbl("targetLufs", -14.0)
            let maxTp = dbl("maxTruePeakDbtp", -1.0)
            let t0 = dbl("t0", 0.0)
            let t1 = dbl("t1", 0.0)
            let selOnly = boolVal("selectedTracksOnly", false)
            let ok = au_loudness_normalize_target(t0, t1, target, maxTp, selOnly)
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: name,
                                       detail: String(format: "Normalized to %.1f LUFS (%.1f dBTP)", target, maxTp))
                if let raw = au_analyze_loudness_json(t0, t1, selOnly) {
                    let afterJson = String(cString: raw)
                    au_engine_free_string(raw)
                    return (true, afterJson)
                }
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Loudness normalization failed"))

        case "audacity_analyze_spectrum":
            let t0 = dbl("t0", store.snapshot.selection.t0)
            let t1 = dbl("t1", store.snapshot.selection.t1)
            let fftSize = intVal("fftSize", 2048)
            guard let raw = au_analyze_spectrum_json(t0, t1, Int32(fftSize), 3) else { return (false, "Spectrum analysis failed") }
            let s = String(cString: raw)
            au_engine_free_string(raw)
            return (true, s)

        case "audacity_analyze_contrast":
            let fg0 = dbl("fgStart"), fg1 = dbl("fgEnd"), bg0 = dbl("bgStart"), bg1 = dbl("bgEnd")
            guard let raw = au_analyze_contrast_json(fg0, fg1, bg0, bg1) else { return (false, "Contrast failed") }
            let s = String(cString: raw)
            au_engine_free_string(raw)
            return (true, s)

        case "audacity_find_clipping":
            let t0 = dbl("t0", 0.0), t1 = dbl("t1", 0.0)
            let startTh = intVal("startThreshold", 3), stopTh = intVal("stopThreshold", 3)
            let found = au_analyze_find_clipping(t0, t1, Int32(startTh), Int32(stopTh))
            store.refreshSnapshot()
            return (true, "{\"clippedRegionsFound\":\(found)}")

        case "audacity_add_track":
            let kind = str("kind", "wave").lowercased()
            let title = str("name", kind == "label" ? "Markers" : "Audio Track")
            if kind == "label" {
                let id = title.withCString { au_track_add_label($0) }
                store.refreshSnapshot()
                return (id >= 0, id >= 0 ? "{\"ok\":true,\"trackId\":\(id),\"kind\":\"label\"}" : lastEngineErr("Failed to add label track"))
            } else {
                let ch = max(1, min(2, intVal("channels", 2)))
                let sr = dbl("sampleRate", store.snapshot.sampleRate)
                let id = title.withCString { au_track_add_wave($0, Int32(ch), sr) }
                store.refreshSnapshot()
                if id >= 0 { store.selectOnlyWaveTrack(id) }
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: name, detail: "Added \(ch)ch track '\(title)'", trackName: title)
                return (id >= 0, id >= 0 ? "{\"ok\":true,\"trackId\":\(id),\"channels\":\(ch)}" : lastEngineErr("Failed to add wave track"))
            }

        case "audacity_edit_track":
            let tid = i64("trackId", store.selectedTrack?.id ?? -1)
            let op = str("operation").lowercased()
            var ok = false
            switch op {
            case "rename": ok = str("name").withCString { au_track_rename(tid, $0) }
            case "gain": ok = au_track_set_gain_db(tid, Float(dbl("gainDb", 0)))
            case "pan": ok = au_track_set_pan(tid, Float(dbl("pan", 0)))
            case "mute": ok = au_track_set_mute(tid, boolVal("value", true))
            case "solo": ok = au_track_set_solo(tid, boolVal("value", true))
            case "select":
                ok = store.setTrackSelected(tid, selected: boolVal("value", true))
            case "delete": ok = au_track_delete(tid)
            case "duplicate": ok = au_track_duplicate(tid) >= 0
            case "mix_to_mono": ok = au_track_mix_to_mono(tid)
            case "split_stereo": ok = au_track_split_stereo(tid)
            case "swap_channels": ok = au_track_swap_channels(tid)
            case "mix_and_render": ok = au_track_mix_and_render(boolVal("replaceOriginals", false), boolVal("selectedOnly", false)) >= 0
            case "master_gain": ok = au_master_set_gain_db(Float(dbl("gainDb", 0)))
            default: return (false, "Unknown track operation '\(op)'")
            }
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "track.\(op)", detail: "trackId=\(tid)")
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Track operation '\(op)' failed"))

        case "audacity_import_audio":
            let targetTrack = i64("targetTrackId", -1)
            let insertTime = dbl("insertTime", 0.0)
            let trackName = str("trackName", "")
            var filePath = str("path")
            var tempUrl: URL? = nil

            if filePath.isEmpty, var b64 = args["base64Audio"] as? String {
                if let comma = b64.firstIndex(of: ","), b64[..<comma].lowercased().contains("base64") {
                    b64 = String(b64[b64.index(after: comma)...])
                }
                guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !data.isEmpty else {
                    return (false, "Invalid base64Audio payload")
                }
                let rawExt = str("extension", "wav").lowercased()
                let safeExt = String(rawExt.filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
                let ext = safeExt.isEmpty ? "wav" : safeExt
                let u = FileManager.default.temporaryDirectory.appendingPathComponent("mcp_imp_\(UUID().uuidString.prefix(8)).\(ext)")
                try? data.write(to: u, options: .atomic)
                filePath = u.path
                tempUrl = u
            }
            guard !filePath.isEmpty else { return (false, "Provide either 'path' or 'base64Audio'") }
            let beforeIds = Set(store.snapshot.tracks.map(\.id))
            let ok = filePath.withCString { au_import_file($0, targetTrack, insertTime) }
            if let tempUrl { try? FileManager.default.removeItem(at: tempUrl) }
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                if !trackName.isEmpty, let newTr = store.snapshot.tracks.first(where: { !beforeIds.contains($0.id) && $0.isWave }) {
                    store.renameTrack(newTr.id, name: trackName)
                }
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: name,
                                       detail: "Imported \(URL(fileURLWithPath: filePath).lastPathComponent) @ \(String(format: "%.2fs", insertTime))",
                                       trackName: trackName.isEmpty ? nil : trackName)
            }
            return (ok, ok ? "{\"ok\":true,\"insertTime\":\(insertTime)}" : lastEngineErr("Import failed"))

        case "audacity_set_selection":
            let t0 = dbl("t0", 0.0), t1 = dbl("t1", t0)
            let f0 = dbl("f0", -1.0), f1 = dbl("f1", -1.0)
            let ok = au_selection_set(t0, t1, f0, f1)
            if boolVal("seek", true) { _ = au_transport_seek(min(t0, t1)) }
            store.refreshSnapshot()
            return (ok, ok ? "{\"ok\":true,\"t0\":\(t0),\"t1\":\(t1)}" : lastEngineErr("Selection update failed"))

        case "audacity_edit_range":
            let op = str("operation").lowercased()
            let t0 = dbl("t0", store.snapshot.selection.t0)
            let t1 = dbl("t1", store.snapshot.selection.t1)
            var ok = false
            switch op {
            case "delete", "ripple_delete": ok = au_edit_delete(t0, t1, true)
            case "split_delete": ok = au_edit_delete(t0, t1, false)
            case "cut": ok = au_edit_cut(t0, t1, boolVal("splitCut", false))
            case "copy": ok = au_edit_copy(t0, t1)
            case "paste": ok = au_edit_paste_replacing(t0, t1)
            case "silence": ok = au_edit_silence(t0, t1)
            case "trim": ok = au_edit_trim_to_selection(t0, t1)
            case "insert_silence": ok = au_edit_insert_silence(t0, dbl("duration", 1.0))
            default: return (false, "Unknown range edit operation '\(op)'")
            }
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "edit.\(op)",
                                       detail: String(format: "[%.2fs .. %.2fs]", t0, t1))
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Range edit '\(op)' failed"))

        case "audacity_edit_clip":
            let tid = i64("trackId", store.selectedTrack?.id ?? -1)
            let cid = i64("clipId", store.selectedClip?.id ?? -1)
            let op = str("operation").lowercased()
            var ok = false
            switch op {
            case "move": ok = au_clip_move(tid, cid, dbl("newStart"), i64("destTrackId", tid))
            case "trim_left": ok = au_clip_trim_left(tid, cid, dbl("time"))
            case "trim_right": ok = au_clip_trim_right(tid, cid, dbl("time"))
            case "slip": ok = au_clip_slip(tid, cid, dbl("deltaSec"))
            case "split": ok = au_clip_split_at(tid, dbl("time"))
            case "split_all": ok = au_clip_split_all_tracks_at(dbl("time"))
            case "join": ok = au_clip_join(tid, dbl("t0"), dbl("t1"))
            case "delete": ok = au_clip_delete(tid, cid, boolVal("ripple", false))
            case "duplicate": ok = au_clip_duplicate(tid, cid, dbl("destTime", -1.0)) >= 0
            case "gain": ok = au_clip_set_gain_db(tid, cid, Float(dbl("gainDb", 0)))
            case "stretch": ok = au_clip_set_stretch_ratio(tid, cid, dbl("ratio", 1.0))
            case "pitch": ok = au_clip_set_pitch_cents(tid, cid, Int32(intVal("cents", 0)))
            case "fade_in": ok = au_clip_apply_fade_in(tid, cid, dbl("duration", 0.5), Int32(intVal("curve", 1)))
            case "fade_out": ok = au_clip_apply_fade_out(tid, cid, dbl("duration", 0.5), Int32(intVal("curve", 1)))
            case "crossfade": ok = au_clip_crossfade(tid, dbl("t0"), dbl("t1"), boolVal("equalPower", true))
            default: return (false, "Unknown clip operation '\(op)'")
            }
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "clip.\(op)", detail: "track=\(tid), clip=\(cid)")
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Clip operation '\(op)' failed"))

        case "audacity_manage_markers":
            let op = str("operation", "add").lowercased()
            let lblTrackId = i64("labelTrackId", store.snapshot.tracks.first(where: { $0.isLabel })?.id ?? -1)
            if op == "add" {
                let t0 = dbl("t0", store.telemetry.playhead), t1 = dbl("t1", t0)
                let title = str("title", "Marker")
                let id = title.withCString { au_label_add(lblTrackId, t0, t1, $0) }
                store.refreshSnapshot()
                return (id >= 0, id >= 0 ? "{\"ok\":true,\"labelId\":\(id)}" : lastEngineErr("Failed to add marker"))
            } else if op == "update" {
                let lid = i64("labelId")
                let existing = store.snapshot.tracks
                    .first(where: { $0.id == lblTrackId })?
                    .labels?.first(where: { $0.id == lid })
                let newT0 = (args["t0"] as? NSNumber)?.doubleValue ?? existing?.t0 ?? 0.0
                let newT1 = (args["t1"] as? NSNumber)?.doubleValue ?? existing?.t1 ?? newT0
                let newTitle = (args["title"] as? String) ?? existing?.title ?? ""
                let ok = newTitle.withCString { au_label_update(lblTrackId, lid, newT0, newT1, $0) }
                store.refreshSnapshot()
                return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Failed to update marker"))
            } else if op == "delete" {
                let ok = au_label_delete(lblTrackId, i64("labelId"))
                store.refreshSnapshot()
                return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Failed to delete marker"))
            }
            return (false, "Unknown marker operation '\(op)'")

        case "audacity_list_effects":
            let q = str("query").lowercased()
            let includeParamsFor = str("describePluginId")
            if !includeParamsFor.isEmpty {
                let raw = includeParamsFor.withCString { au_effect_get_params_json($0) }
                if let raw {
                    let s = String(cString: raw)
                    au_engine_free_string(raw)
                    return (true, s)
                }
                return (false, lastEngineErr("Plugin not found: \(includeParamsFor)"))
            }
            let filtered = store.effects.filter {
                q.isEmpty || $0.name.lowercased().contains(q) || $0.id.lowercased().contains(q) || $0.family.lowercased().contains(q)
            }.map { ["id": $0.id, "name": $0.name, "family": $0.family, "effectType": $0.effectType, "realtime": $0.realtime] }
            return (true, jsonString(["count": filtered.count, "effects": filtered]))

        case "audacity_apply_effect":
            let pid = str("pluginId")
            guard !pid.isEmpty else { return (false, "Missing pluginId") }
            let t0 = dbl("t0", store.snapshot.selection.hasTimeRange ? store.snapshot.selection.t0 : 0.0)
            let t1 = dbl("t1", store.snapshot.selection.hasTimeRange ? store.snapshot.selection.t1 : 0.0)
            let f0 = dbl("f0", -1.0), f1 = dbl("f1", -1.0)
            let trackId = i64("trackId", -1)
            let paramsJson: String? = {
                if let pObj = args["params"] as? [String: Any],
                   let d = try? JSONSerialization.data(withJSONObject: pObj) {
                    return String(data: d, encoding: .utf8)
                }
                return args["paramsJson"] as? String
            }()
            let ok: Bool = pid.withCString { pPtr in
                if let pj = paramsJson {
                    return pj.withCString { jPtr in
                        trackId >= 0
                            ? au_effect_apply_targeted(pPtr, trackId, t0, t1, f0, f1, jPtr)
                            : au_effect_apply(pPtr, t0, t1, f0, f1, jPtr)
                    }
                } else {
                    return trackId >= 0
                        ? au_effect_apply_targeted(pPtr, trackId, t0, t1, f0, f1, nil)
                        : au_effect_apply(pPtr, t0, t1, f0, f1, nil)
                }
            }
            if ok {
                store.refreshSnapshot(invalidateWaveforms: true)
                let msg = String(cString: au_effect_last_message())
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "effect.\(pid)",
                                       detail: paramsJson ?? "default params")
                return (true, jsonString(["ok": true, "pluginId": pid, "message": msg]))
            }
            return (false, lastEngineErr("Effect '\(pid)' failed"))

        case "audacity_realtime_fx":
            let op = str("operation").lowercased()
            let tid = i64("trackId", -1) // -1 targets Master Bus
            var ok = false
            var addedSlot: Int64? = nil
            switch op {
            case "add":
                let slot = str("pluginId").withCString { au_rtfx_add(tid, $0) }
                ok = slot >= 0
                if ok { addedSlot = slot }
            case "remove":
                ok = au_rtfx_remove(tid, Int32(intVal("slotIndex")))
            case "move":
                ok = au_rtfx_move(tid, Int32(intVal("fromIndex")), Int32(intVal("toIndex")))
            case "toggle_slot":
                ok = au_rtfx_set_slot_active(tid, Int32(intVal("slotIndex")), boolVal("active", true))
            case "toggle_rack":
                ok = au_rtfx_set_rack_active(tid, boolVal("active", true))
            case "set_params":
                let slot = Int32(intVal("slotIndex"))
                let pj = (args["params"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                ok = pj.withCString { au_rtfx_set_params_json(tid, slot, $0) }
                if ok { _ = au_rtfx_flush_params(tid, slot) }
            default:
                return (false, "Unknown realtime FX operation '\(op)'")
            }
            if ok {
                store.refreshSnapshot()
                store.rackParamsGeneration &+= 1
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "rtfx.\(op)", detail: "trackId=\(tid)")
            }
            if ok, let slot = addedSlot {
                return (true, jsonString(["ok": true, "slotIndex": Int(slot)]))
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Realtime FX operation failed"))

        case "audacity_noise_reduction":
            let mode = str("mode", "apply").lowercased()
            let t0 = dbl("t0", 0.0), t1 = dbl("t1", 0.5)
            if mode == "capture_profile" {
                let ok = au_noise_reduction_capture_profile(t0, t1)
                if ok { store.refreshSnapshot() }
                return (ok, ok ? "{\"ok\":true,\"hasProfile\":true}" : lastEngineErr("Capture noise profile failed"))
            } else {
                let ok = au_effect_apply("builtin:Noise Reduction", t0, t1, -1.0, -1.0, nil)
                if ok {
                    store.refreshSnapshot(invalidateWaveforms: true)
                    store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "noise_reduction", detail: String(format: "[%.2fs..%.2fs]", t0, t1))
                }
                return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Apply noise reduction failed (capture profile first)"))
            }

        case "audacity_run_nyquist":
            let code = str("code")
            guard !code.isEmpty else { return (false, "Missing Nyquist Lisp code") }
            let t0 = dbl("t0", store.snapshot.selection.t0)
            let t1 = dbl("t1", store.snapshot.selection.t1)
            guard let raw = code.withCString({ au_nyquist_run_prompt($0, t0, t1, -1.0, -1.0) }) else {
                return (false, "Nyquist execution failed")
            }
            let s = String(cString: raw)
            au_engine_free_string(raw)
            var nyquistOk = true
            if let d = s.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let okFlag = obj["ok"] as? Bool {
                nyquistOk = okFlag
            }
            store.refreshSnapshot(invalidateWaveforms: true)
            if nyquistOk {
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "nyquist", detail: String(code.prefix(100)))
            }
            return (nyquistOk, s)

        case "audacity_transport":
            let op = str("operation").lowercased()
            var ok = false
            switch op {
            case "play": ok = au_transport_play(dbl("t0", store.telemetry.playhead), dbl("t1", 0.0), boolVal("loop", false))
            case "pause": ok = au_transport_pause(boolVal("paused", true))
            case "stop": ok = au_transport_stop()
            case "seek": ok = au_transport_seek(dbl("time", 0.0))
            case "speed": ok = au_transport_set_speed(dbl("speed", 1.0))
            case "loop": ok = au_transport_set_loop(boolVal("enabled", true), dbl("t0", 0.0), dbl("t1", 1.0))
            default: return (false, "Unknown transport operation '\(op)'")
            }
            if ok {
                store.refreshSnapshot()
            }
            return (ok, ok ? "{\"ok\":true}" : lastEngineErr("Transport '\(op)' failed"))

        case "audacity_undo_redo":
            let op = str("operation", "undo").lowercased()
            let steps = max(1, min(20, intVal("steps", 1)))
            var count = 0
            if op == "jump" {
                let ok = au_history_jump_to(Int32(intVal("stateIndex", 0)))
                store.refreshSnapshot(invalidateWaveforms: true)
                return (ok, ok ? "{\"ok\":true}" : lastEngineErr("History jump failed"))
            }
            for _ in 0..<steps {
                let ok = (op == "redo") ? au_history_redo() : au_history_undo()
                if !ok { break }
                count += 1
            }
            store.refreshSnapshot(invalidateWaveforms: true)
            return (count > 0, "{\"ok\":\(count > 0),\"stepsApplied\":\(count)}")

        case "audacity_export_audio":
            let mode = str("mode", "full_mix").lowercased()
            let format = str("format", "WAV")
            let path = str("path")
            guard !path.isEmpty else { return (false, "Missing export 'path' (file or directory)") }
            let sr = dbl("sampleRate", store.snapshot.sampleRate)
            let ch = max(1, min(2, intVal("channels", 2)))
            var ok = false
            switch mode {
            case "by_tracks":
                ok = path.withCString { p in format.withCString { f in au_export_multiple_by_tracks(p, f, sr, nil) } }
            case "by_labels":
                ok = path.withCString { p in format.withCString { f in au_export_multiple_by_labels_ex(p, f, sr, Int32(ch), nil) } }
            case "selection", "full_mix":
                let output = URL(fileURLWithPath: path)
                let files = FileManager.default
                guard !files.fileExists(atPath: output.path) else {
                    return (false, "Export destination already exists. Choose a new filename.")
                }
                // Render alongside the destination and publish without replacing a file
                // that another job may have created while the render was in progress.
                let staging = output.deletingLastPathComponent().appendingPathComponent(".studio-\(UUID().uuidString)")
                do { try files.createDirectory(at: staging, withIntermediateDirectories: false) }
                catch { return (false, error.localizedDescription) }
                defer { try? files.removeItem(at: staging) }
                let rendered = staging.appendingPathComponent(output.lastPathComponent)
                let t0 = dbl("t0", store.snapshot.selection.t0), t1 = dbl("t1", store.snapshot.selection.t1)
                ok = rendered.path.withCString { p in format.withCString { f in au_export_audio_ex(p, f, sr, Int32(ch), mode == "selection", boolVal("selectedTracksOnly", false), t0, t1, nil) } }
                if ok {
                    do { try files.moveItem(at: rendered, to: output) }
                    catch { return (false, error.localizedDescription) }
                }
            default:
                return (false, "Unknown export mode.")
            }
            if ok {
                store.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: "export.\(mode)", detail: "\(format) -> \(path)")
            }
            return (ok, ok ? jsonString(["ok": true, "path": path]) : lastEngineErr("Export failed"))

        case "audacity_batch_execute":
            guard let steps = args["steps"] as? [[String: Any]], !steps.isEmpty else {
                return (false, "Missing non-empty 'steps' array")
            }
            guard steps.count <= 64 else {
                return (false, "Batch exceeds maximum of 64 steps")
            }
            var results: [[String: Any]] = []
            for (idx, step) in steps.enumerated() {
                guard let tool = step["tool"] as? String else {
                    return (false, "Step \(idx) missing 'tool'")
                }
                if tool == "audacity_batch_execute" {
                    return (false, "Nested audacity_batch_execute is not allowed (step \(idx))")
                }
                let sArgs = (step["arguments"] as? [String: Any]) ?? [:]
                let (ok, out) = executeTool(name: tool, args: sArgs)
                results.append(["step": idx, "tool": tool, "ok": ok, "output": out])
                if !ok && boolVal("stopOnError", true) {
                    return (false, jsonString(["ok": false, "failedStep": idx, "results": results]))
                }
            }
            return (true, jsonString(["ok": true, "stepsCompleted": results.count, "results": results]))

        default:
            return (false, "Unknown tool '\(name)'")
        }
    }

    // MARK: - Neural Hub Tools (Async Dispatch, Authenticated Mode Only)

    /// Async entry point for tools/call. Legacy tools stay synchronous;
    /// Hub tools await the SDK via StudioStore. No SDK => no Hub tools.
    func executeToolAsync(name: String, args: [String: Any]) async -> (Bool, String) {
        #if canImport(NeuralHub)
        if StudioStore.hubAgentToolNames.contains(name) {
            guard requireBearerAuth else {
                return (false, "Hub tools require the local server's authenticated mode.")
            }
            guard let store else { return (false, "Audacity Studio session is not ready.") }
            let connection = authToken
            return await store.hubAgentCall(name: name, arguments: args) {
                self.isRunning && self.requireBearerAuth && !connection.isEmpty && self.authToken == connection
            }
        }
        if name == "audacity_batch_execute",
           let steps = args["steps"] as? [[String: Any]],
           steps.contains(where: { StudioStore.hubAgentToolNames.contains($0["tool"] as? String ?? "") }) {
            return await executeBatchAsync(args: args)
        }
        #endif
        return executeTool(name: name, args: args)
    }

    #if canImport(NeuralHub)
    /// Async batch preserves the sync limits/format while allowing Hub steps.
    private func executeBatchAsync(args: [String: Any]) async -> (Bool, String) {
        func json(_ obj: Any) -> String {
            guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let s = String(data: d, encoding: .utf8) else { return "{}" }
            return s
        }
        guard let steps = args["steps"] as? [[String: Any]], !steps.isEmpty else {
            return (false, "Missing non-empty 'steps' array")
        }
        guard steps.count <= 64 else {
            return (false, "Batch exceeds maximum of 64 steps")
        }
        let stopOnError = (args["stopOnError"] as? Bool) ?? true
        let connection = authToken
        var results: [[String: Any]] = []
        for (idx, step) in steps.enumerated() {
            guard isRunning, requireBearerAuth, !connection.isEmpty, authToken == connection else {
                return (false, "Agent access ended.")
            }
            guard let tool = step["tool"] as? String else {
                return (false, "Step \(idx) missing 'tool'")
            }
            if tool == "audacity_batch_execute" {
                return (false, "Nested audacity_batch_execute is not allowed (step \(idx))")
            }
            let sArgs = (step["arguments"] as? [String: Any]) ?? [:]
            let (ok, out) = await executeToolAsync(name: tool, args: sArgs)
            results.append(["step": idx, "tool": tool, "ok": ok, "output": out])
            if !ok && stopOnError {
                return (false, json(["ok": false, "failedStep": idx, "results": results]))
            }
        }
        return (true, json(["ok": true, "stepsCompleted": results.count, "results": results]))
    }
    #endif

    static func hubToolList() -> [[String: Any]] {
        #if canImport(NeuralHub)
        return hubToolDocs.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema] }
        #else
        return []
        #endif
    }

    #if canImport(NeuralHub)
    /// Shared Hub tools surfaced from the SDK's own registry, limited to known names.
    static var hubToolDocs: [LocalMCPToolDoc] {
        NeuralHub.agentTools.compactMap { entry in
            guard let name = entry["name"] as? String,
                  StudioStore.hubAgentToolNames.contains(name),
                  let description = entry["description"] as? String,
                  let inputSchema = entry["inputSchema"] as? [String: Any] else { return nil }
            return LocalMCPToolDoc(name: name, description: description, inputSchema: inputSchema)
        }
    }
    #endif

    // MARK: - MCP Resources & Built-in Workflow Prompts

    private func readResource(uri: String) -> String? {
        switch uri {
        case "audacity://project/state.json":
            return executeTool(name: "audacity_project_state", args: [:]).1
        case "audacity://project/loudness.json":
            return executeTool(name: "audacity_analyze_loudness", args: [:]).1
        case "audacity://effects/catalog.json":
            return executeTool(name: "audacity_list_effects", args: [:]).1
        case "audacity://provenance.json":
            let log = store?.provenanceLog ?? []
            if let d = try? JSONEncoder().encode(log), let s = String(data: d, encoding: .utf8) { return s }
            return "[]"
        default:
            return nil
        }
    }

    private func renderPrompt(name: String) -> String? {
        switch name {
        case "master_for_streaming":
            return "Inspect audacity_project_state and audacity_analyze_loudness. Check for clipping with audacity_find_clipping. Apply tasteful mastering EQ/limiting if needed, run audacity_normalize_loudness with targetLufs=-14.0 and maxTruePeakDbtp=-1.0, and re-verify compliance."
        case "clean_podcast_voice":
            return "Inspect audacity_project_state. Capture a noise profile from a quiet 0.5s room-tone segment using audacity_noise_reduction(mode='capture_profile'), apply noise reduction across the voice track, apply gentle high-pass EQ + compression, and normalize to -16.0 LUFS / -1.0 dBTP for Apple Podcasts."
        case "prepare_stems_export":
            return "Inspect audacity_project_state, verify all tracks have clean descriptive names and no clipping, check loudness, and export individual stems via audacity_export_audio(mode='by_tracks', format='WAV')."
        case "generate_and_layer_sfx":
            return "Inspect audacity_project_state and existing markers to identify transition timestamps. Generate matching SFX or ambience with your audio-generation MCP, import each clip via audacity_import_audio at the exact marker timestamps, apply smooth fade_in/fade_out via audacity_edit_clip, and check overall loudness."
        default:
            return nil
        }
    }

    // MARK: - Static Tool / Resource / Prompt Catalogs

    static let resourceCatalog: [[String: Any]] = [
        ["uri": "audacity://project/state.json", "name": "Live Project State", "description": "Full JSON snapshot of tracks, clips, envelopes, markers, racks, selection & undo history", "mimeType": "application/json"],
        ["uri": "audacity://project/loudness.json", "name": "Broadcast Loudness Report", "description": "ITU-R BS.1770-4 Integrated/Short-Term/Momentary LUFS, LRA & 4x True Peak dBTP", "mimeType": "application/json"],
        ["uri": "audacity://effects/catalog.json", "name": "Effects & Plugins Inventory", "description": "All registered built-in, Nyquist, AudioUnit, and VST3 effects", "mimeType": "application/json"],
        ["uri": "audacity://provenance.json", "name": "AI & Agent Provenance Ledger", "description": "Audit trail of AI-generated clips and external agent edits", "mimeType": "application/json"]
    ]

    static let promptCatalog: [[String: Any]] = [
        ["name": "master_for_streaming", "description": "Analyze, check clipping, and master mix to -14 LUFS / -1 dBTP for Spotify & YouTube"],
        ["name": "clean_podcast_voice", "description": "Capture noise profile, reduce background noise, polish voice, and normalize to -16 LUFS"],
        ["name": "prepare_stems_export", "description": "Verify track levels/names and export multi-track WAV stems"],
        ["name": "generate_and_layer_sfx", "description": "Inspect markers, layer generated audio at exact cues, and add smooth fades"]
    ]

    static let toolCatalog: [LocalMCPToolDoc] = [
        LocalMCPToolDoc(name: "audacity_project_state", description: "Read full live session JSON: sample rate, tempo, duration, selection, tracks, clips, markers, FX racks, and undo history.", inputSchema: ["type": "object", "properties": [:]]),
        LocalMCPToolDoc(name: "audacity_new_project", description: "Create a clean new Audacity Studio project at the specified sample rate.", inputSchema: ["type": "object", "properties": ["sampleRate": ["type": "number", "default": 48000]]]),
        LocalMCPToolDoc(name: "audacity_analyze_loudness", description: "Compute ITU-R BS.1770-4 Integrated LUFS, Short-Term/Momentary Max, LRA, 4x True Peak (dBTP), and Spotify/Apple/EBU/ATSC compliance.", inputSchema: ["type": "object", "properties": ["t0": ["type": "number"], "t1": ["type": "number"], "selectedTracksOnly": ["type": "boolean"]]]),
        LocalMCPToolDoc(name: "audacity_normalize_loudness", description: "Normalize mix or selection to an exact target LUFS with True Peak ceiling enforcement (e.g. -14 LUFS / -1 dBTP) and return verified after-metrics.", inputSchema: ["type": "object", "properties": ["targetLufs": ["type": "number", "default": -14.0], "maxTruePeakDbtp": ["type": "number", "default": -1.0], "t0": ["type": "number"], "t1": ["type": "number"], "selectedTracksOnly": ["type": "boolean"]], "required": ["targetLufs"]]),
        LocalMCPToolDoc(name: "audacity_analyze_spectrum", description: "Compute stereo FFT frequency spectrum (Hz + dB array) over [t0, t1].", inputSchema: ["type": "object", "properties": ["t0": ["type": "number"], "t1": ["type": "number"], "fftSize": ["type": "integer", "default": 2048]]]),
        LocalMCPToolDoc(name: "audacity_analyze_contrast", description: "Measure WCAG foreground vs. background RMS dB contrast.", inputSchema: ["type": "object", "properties": ["fgStart": ["type": "number"], "fgEnd": ["type": "number"], "bgStart": ["type": "number"], "bgEnd": ["type": "number"]], "required": ["fgStart", "fgEnd", "bgStart", "bgEnd"]]),
        LocalMCPToolDoc(name: "audacity_find_clipping", description: "Scan tracks for digital clipping runs and add markers onto a Clipping label track.", inputSchema: ["type": "object", "properties": ["t0": ["type": "number"], "t1": ["type": "number"], "startThreshold": ["type": "integer"], "stopThreshold": ["type": "integer"]]]),
        LocalMCPToolDoc(name: "audacity_add_track", description: "Add a mono/stereo wave track or a label/marker track.", inputSchema: ["type": "object", "properties": ["kind": ["type": "string", "enum": ["wave", "label"]], "name": ["type": "string"], "channels": ["type": "integer", "default": 2], "sampleRate": ["type": "number"]]]),
        LocalMCPToolDoc(name: "audacity_edit_track", description: "Modify track properties or structure: rename, gain, pan, mute, solo, select, delete, duplicate, mix_to_mono, split_stereo, swap_channels, mix_and_render, master_gain.", inputSchema: ["type": "object", "properties": ["trackId": ["type": "integer"], "operation": ["type": "string"], "name": ["type": "string"], "gainDb": ["type": "number"], "pan": ["type": "number"], "value": ["type": "boolean"], "replaceOriginals": ["type": "boolean"], "selectedOnly": ["type": "boolean"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_import_audio", description: "Import a local audio file path OR base64-encoded WAV/MP3/FLAC payload onto a track at insertTime.", inputSchema: ["type": "object", "properties": ["path": ["type": "string"], "base64Audio": ["type": "string"], "extension": ["type": "string"], "targetTrackId": ["type": "integer"], "insertTime": ["type": "number"], "trackName": ["type": "string"]]]),
        LocalMCPToolDoc(name: "audacity_set_selection", description: "Set timeline time range [t0, t1], optional spectral frequency bounds [f0, f1], and seek playhead.", inputSchema: ["type": "object", "properties": ["t0": ["type": "number"], "t1": ["type": "number"], "f0": ["type": "number"], "f1": ["type": "number"], "seek": ["type": "boolean"]], "required": ["t0", "t1"]]),
        LocalMCPToolDoc(name: "audacity_edit_range", description: "Edit audio range: delete (ripple), split_delete, cut, copy, paste, silence, trim, insert_silence.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string"], "t0": ["type": "number"], "t1": ["type": "number"], "duration": ["type": "number"], "splitCut": ["type": "boolean"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_edit_clip", description: "Edit multitrack clip: move, trim_left, trim_right, slip, split, split_all, join, delete, duplicate, gain, stretch, pitch, fade_in, fade_out, crossfade.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string"], "trackId": ["type": "integer"], "clipId": ["type": "integer"], "destTrackId": ["type": "integer"], "time": ["type": "number"], "newStart": ["type": "number"], "destTime": ["type": "number"], "deltaSec": ["type": "number"], "duration": ["type": "number"], "curve": ["type": "integer"], "equalPower": ["type": "boolean"], "ripple": ["type": "boolean"], "gainDb": ["type": "number"], "ratio": ["type": "number"], "cents": ["type": "integer"], "t0": ["type": "number"], "t1": ["type": "number"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_manage_markers", description: "Add, update, or delete timeline markers/regions on a Label Track.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string", "enum": ["add", "update", "delete"]], "labelTrackId": ["type": "integer"], "labelId": ["type": "integer"], "t0": ["type": "number"], "t1": ["type": "number"], "title": ["type": "string"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_list_effects", description: "Search all 93+ built-in, Nyquist, AudioUnit, and VST3 effects, or inspect parameter schema via describePluginId.", inputSchema: ["type": "object", "properties": ["query": ["type": "string"], "describePluginId": ["type": "string"]]]),
        LocalMCPToolDoc(name: "audacity_apply_effect", description: "Run any Audacity built-in, Nyquist, AU, or VST3 effect/generator/analyzer with JSON parameters.", inputSchema: ["type": "object", "properties": ["pluginId": ["type": "string"], "trackId": ["type": "integer"], "t0": ["type": "number"], "t1": ["type": "number"], "f0": ["type": "number"], "f1": ["type": "number"], "params": ["type": "object"]], "required": ["pluginId"]]),
        LocalMCPToolDoc(name: "audacity_realtime_fx", description: "Manage non-destructive Realtime FX Rack inserts on a track or Master Bus (trackId=-1): add, remove, move, toggle_slot, toggle_rack, set_params.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string"], "trackId": ["type": "integer"], "pluginId": ["type": "string"], "slotIndex": ["type": "integer"], "fromIndex": ["type": "integer"], "toIndex": ["type": "integer"], "active": ["type": "boolean"], "params": ["type": "object"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_noise_reduction", description: "Two-step restoration: capture_profile from quiet noise print [t0, t1], or apply noise reduction.", inputSchema: ["type": "object", "properties": ["mode": ["type": "string", "enum": ["capture_profile", "apply"]], "t0": ["type": "number"], "t1": ["type": "number"]], "required": ["mode"]]),
        LocalMCPToolDoc(name: "audacity_run_nyquist", description: "Execute arbitrary Nyquist Lisp DSP code on the selected audio range and return output/result.", inputSchema: ["type": "object", "properties": ["code": ["type": "string"], "t0": ["type": "number"], "t1": ["type": "number"]], "required": ["code"]]),
        LocalMCPToolDoc(name: "audacity_transport", description: "Control playback transport: play, pause, stop, seek, speed, loop.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string"], "t0": ["type": "number"], "t1": ["type": "number"], "time": ["type": "number"], "speed": ["type": "number"], "loop": ["type": "boolean"], "enabled": ["type": "boolean"], "paused": ["type": "boolean"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_undo_redo", description: "Undo/redo 1–20 steps or jump to an exact 0-based history index with live UI sync.", inputSchema: ["type": "object", "properties": ["operation": ["type": "string", "enum": ["undo", "redo", "jump"]], "steps": ["type": "integer"], "stateIndex": ["type": "integer"]], "required": ["operation"]]),
        LocalMCPToolDoc(name: "audacity_export_audio", description: "Export full mix, selection, per-track stems (by_tracks), or label regions (by_labels) in WAV/FLAC/MP3/OGG/Opus/AIFF/M4A.", inputSchema: ["type": "object", "properties": ["mode": ["type": "string", "enum": ["full_mix", "selection", "by_tracks", "by_labels"]], "format": ["type": "string", "default": "WAV"], "path": ["type": "string"], "sampleRate": ["type": "number"], "channels": ["type": "integer"], "t0": ["type": "number"], "t1": ["type": "number"], "selectedTracksOnly": ["type": "boolean"]], "required": ["path"]]),
        LocalMCPToolDoc(name: "audacity_batch_execute", description: "Execute multiple Audacity Studio MCP tool steps sequentially in one round-trip.", inputSchema: ["type": "object", "properties": ["steps": ["type": "array"], "stopOnError": ["type": "boolean", "default": true]], "required": ["steps"]])
    ]
}
