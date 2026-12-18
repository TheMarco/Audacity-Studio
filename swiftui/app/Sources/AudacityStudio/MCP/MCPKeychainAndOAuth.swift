import Foundation
import Security
import CryptoKit
import Network
import AppKit

// ============================================================================
// macOS Keychain Secret Vault + RFC 9728/8414/7591 OAuth 2.1 + PKCE Engine
// ============================================================================

enum MCPKeychainVault {
    private static let serviceName = "org.audacityteam.audacity-studio.mcp"

    enum ReadResult {
        case found(String)
        case notFound
        case error(OSStatus)
    }

    @discardableResult
    static func write(account: String, secret: String) -> Bool {
        guard let data = secret.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var attrs = query
            attrs[kSecValueData as String] = data
            attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func readStatus(account: String) -> ReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess, let data = out as? Data, let str = String(data: data, encoding: .utf8) else {
            return .error(status)
        }
        return .found(str)
    }

    static func read(account: String) -> String? {
        if case .found(let s) = readStatus(account: account) { return s }
        return nil
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    private struct StoredServerSecrets: Codable {
        var headers: [String: String] = [:]
        var env: [String: String] = [:]
        var oauth: MCPOAuthState? = nil
    }

    /// Strips sensitive headers, env vars, and OAuth tokens into macOS Keychain,
    /// returning a redacted copy safe to persist in `mcp-servers.json`.
    static func stripSecretsIntoKeychain(for config: MCPServerConfig) -> MCPServerConfig {
        var redacted = config
        var secrets = StoredServerSecrets()
        var hasPlaintextSecret = false

        let readRes = readStatus(account: "server:\(config.id)")
        let existing: StoredServerSecrets = {
            if case .found(let raw) = readRes,
               let data = raw.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(StoredServerSecrets.self, from: data) {
                return decoded
            }
            return StoredServerSecrets()
        }()

        for (k, v) in config.headers where MCPAudioIntelligence.isSensitiveKey(k) {
            if v == kMCPKeychainSentinel {
                if let prev = existing.headers[k] { secrets.headers[k] = prev }
            } else if !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                secrets.headers[k] = v
                redacted.headers[k] = kMCPKeychainSentinel
                hasPlaintextSecret = true
            }
        }
        for (k, v) in config.env where MCPAudioIntelligence.isSensitiveKey(k) {
            if v == kMCPKeychainSentinel {
                if let prev = existing.env[k] { secrets.env[k] = prev }
            } else if !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                secrets.env[k] = v
                redacted.env[k] = kMCPKeychainSentinel
                hasPlaintextSecret = true
            }
        }
        if var oa = config.oauth {
            var secretOa = oa
            if oa.accessToken == kMCPKeychainSentinel { secretOa.accessToken = existing.oauth?.accessToken }
            else if oa.accessToken?.isEmpty == false { hasPlaintextSecret = true }

            if oa.refreshToken == kMCPKeychainSentinel { secretOa.refreshToken = existing.oauth?.refreshToken }
            else if oa.refreshToken?.isEmpty == false { hasPlaintextSecret = true }

            if oa.clientSecret == kMCPKeychainSentinel { secretOa.clientSecret = existing.oauth?.clientSecret }
            else if oa.clientSecret?.isEmpty == false { hasPlaintextSecret = true }

            secrets.oauth = secretOa

            if oa.accessToken?.isEmpty == false { oa.accessToken = kMCPKeychainSentinel }
            if oa.refreshToken?.isEmpty == false { oa.refreshToken = kMCPKeychainSentinel }
            if oa.clientSecret?.isEmpty == false { oa.clientSecret = kMCPKeychainSentinel }
            redacted.oauth = oa
        }

        // If Keychain read errored transiently and we aren't writing new plaintext, DO NOT wipe existing vault!
        if case .error = readRes, !hasPlaintextSecret {
            return redacted
        }

        // Only write to Keychain when there is new plaintext OR when keys were removed/updated
        let hasAnySecrets = !secrets.headers.isEmpty || !secrets.env.isEmpty || secrets.oauth != nil
        if hasPlaintextSecret || (hasAnySecrets && existing.headers != secrets.headers) || (existing.env != secrets.env) || (existing.oauth != secrets.oauth) {
            if let data = try? JSONEncoder().encode(secrets),
               let json = String(data: data, encoding: .utf8) {
                let wrote = write(account: "server:\(config.id)", secret: json)
                if !wrote && hasPlaintextSecret {
                    // Never destroy plaintext secrets into unrecoverable sentinels if Keychain write failed
                    return config
                }
            }
        }
        return redacted
    }

    static func hydrateSecretsFromKeychain(for config: MCPServerConfig) -> MCPServerConfig {
        guard let raw = read(account: "server:\(config.id)"),
              let data = raw.data(using: .utf8),
              let secrets = try? JSONDecoder().decode(StoredServerSecrets.self, from: data) else {
            return config
        }
        var hydrated = config
        for (k, v) in hydrated.headers where v == kMCPKeychainSentinel {
            if let real = secrets.headers[k] { hydrated.headers[k] = real }
        }
        for (k, v) in hydrated.env where v == kMCPKeychainSentinel {
            if let real = secrets.env[k] { hydrated.env[k] = real }
        }
        if var oa = hydrated.oauth, let sOa = secrets.oauth {
            if oa.accessToken == kMCPKeychainSentinel { oa.accessToken = sOa.accessToken }
            if oa.refreshToken == kMCPKeychainSentinel { oa.refreshToken = sOa.refreshToken }
            if oa.clientSecret == kMCPKeychainSentinel { oa.clientSecret = sOa.clientSecret }
            hydrated.oauth = oa
        }
        return hydrated
    }

    static func deleteSecrets(for serverId: String) {
        delete(account: "server:\(serverId)")
    }
}

// ============================================================================
// OAuth 2.1 + PKCE Authorization Flow (ElevenLabs, fal.ai, Scenario, Replicate)
// ============================================================================

enum MCPOAuthError: LocalizedError {
    case invalidUrl
    case discoveryFailed(String)
    case callbackFailed(String)
    case tokenExchangeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidUrl: return "Invalid MCP server URL."
        case .discoveryFailed(let m): return "OAuth discovery failed: \(m)"
        case .callbackFailed(let m): return "OAuth sign-in failed: \(m)"
        case .tokenExchangeFailed(let m): return "OAuth token exchange failed: \(m)"
        }
    }
}

enum MCPOAuthEngine {
    struct AuthMetadata {
        let authorizationEndpoint: String
        let tokenEndpoint: String
        let registrationEndpoint: String?
        let resourceScopes: [String]
        let scopesSupported: [String]
    }

    private static func base64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBase64Url(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64Url(Data(bytes))
    }

    /// Discovers OAuth 2.1 endpoints via RFC 9728 Protected Resource Metadata + RFC 8414 Auth Server Metadata.
    static func discoverMetadata(mcpUrlString: String) async throws -> AuthMetadata {
        guard let url = URL(string: mcpUrlString),
              let scheme = url.scheme,
              let host = url.host else {
            throw MCPOAuthError.invalidUrl
        }
        let portPart = url.port.map { ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(portPart)"
        let pathSuffix = url.path.isEmpty || url.path == "/" ? "" : url.path

        var authServerOrigins: [String] = []
        var prmScopes: [String] = []

        // 1. Try RFC 9728 Protected Resource Metadata (path-qualified and root)
        let prmCandidates = [
            "\(origin)/.well-known/oauth-protected-resource\(pathSuffix)",
            "\(origin)/.well-known/oauth-protected-resource"
        ]
        for cand in prmCandidates {
            if let u = URL(string: cand),
               let (data, resp) = try? await URLSession.shared.data(from: u),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let servers = obj["authorization_servers"] as? [String] {
                authServerOrigins.append(contentsOf: servers)
                if let rs = obj["scopes_supported"] as? [String] {
                    prmScopes = rs
                }
                break
            }
        }
        if authServerOrigins.isEmpty {
            authServerOrigins.append(origin)
        }

        // 2. Try RFC 8414 (path-aware & root) / OpenID Connect discovery on each candidate auth server
        for srv in authServerOrigins {
            var metaCandidates: [String] = []
            if let srvUrl = URL(string: srv), let sScheme = srvUrl.scheme, let sHost = srvUrl.host {
                let sPort = srvUrl.port.map { ":\($0)" } ?? ""
                let sOrigin = "\(sScheme)://\(sHost)\(sPort)"
                let sPath = srvUrl.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !sPath.isEmpty {
                    metaCandidates.append("\(sOrigin)/.well-known/oauth-authorization-server/\(sPath)")
                    metaCandidates.append("\(sOrigin)/.well-known/openid-configuration/\(sPath)")
                    metaCandidates.append("\(sOrigin)/\(sPath)/.well-known/openid-configuration")
                }
                metaCandidates.append("\(sOrigin)/.well-known/oauth-authorization-server")
                metaCandidates.append("\(sOrigin)/.well-known/openid-configuration")
            } else {
                let trimmed = srv.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                metaCandidates = [
                    "\(trimmed)/.well-known/oauth-authorization-server",
                    "\(trimmed)/.well-known/openid-configuration"
                ]
            }
            for cand in metaCandidates {
                if let u = URL(string: cand),
                   let (data, resp) = try? await URLSession.shared.data(from: u),
                   let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let authEp = obj["authorization_endpoint"] as? String,
                   let tokEp = obj["token_endpoint"] as? String {
                    let regEp = obj["registration_endpoint"] as? String
                    let scopes = obj["scopes_supported"] as? [String] ?? []
                    return AuthMetadata(
                        authorizationEndpoint: authEp,
                        tokenEndpoint: tokEp,
                        registrationEndpoint: regEp,
                        resourceScopes: prmScopes,
                        scopesSupported: scopes
                    )
                }
            }
        }

        throw MCPOAuthError.discoveryFailed("Server does not advertise OAuth 2.1 metadata. Paste an API key in Headers instead.")
    }

    /// Runs interactive browser OAuth 2.1 + PKCE sign-in with an ephemeral `127.0.0.1` callback listener.
    static func performBrowserSignIn(serverName: String, mcpUrlString: String) async throws -> MCPOAuthState {
        let meta = try await discoverMetadata(mcpUrlString: mcpUrlString)
        let verifier = randomBase64Url(byteCount: 32)
        let challenge = base64Url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomBase64Url(byteCount: 16)

        let callback = try await LoopbackOAuthCallbackServer.start(expectedState: state)
        defer { callback.stop() }
        let redirectUri = "http://127.0.0.1:\(callback.port)/callback"

        // Dynamic Client Registration (RFC 7591) if advertised
        var clientId = "audacity-studio-macos"
        var clientSecret: String? = nil
        if let regEp = meta.registrationEndpoint, let regUrl = URL(string: regEp) {
            var req = URLRequest(url: regUrl)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = [
                "client_name": "Audacity Studio (macOS)",
                "redirect_uris": [redirectUri],
                "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"],
                "token_endpoint_auth_method": "none"
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let cid = obj["client_id"] as? String, !cid.isEmpty {
                clientId = cid
                clientSecret = obj["client_secret"] as? String
            } else {
                throw MCPOAuthError.discoveryFailed("Dynamic client registration failed for \(serverName). Use an API key instead.")
            }
        }

        guard var comps = URLComponents(string: meta.authorizationEndpoint) else {
            throw MCPOAuthError.discoveryFailed("Invalid authorization endpoint URL")
        }
        var items = comps.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectUri),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ])
        if !meta.resourceScopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: meta.resourceScopes.joined(separator: " ")))
        }
        comps.queryItems = items

        guard let authUrl = comps.url else {
            throw MCPOAuthError.discoveryFailed("Failed to assemble OAuth authorization URL")
        }

        // Open default system browser on MainActor
        _ = await MainActor.run {
            NSWorkspace.shared.open(authUrl)
        }

        // Wait up to 3 minutes for the loopback OAuth callback (cancellable!)
        let result = try await withTaskCancellationHandler {
            try await callback.waitForCallback(timeoutSeconds: 180)
        } onCancel: {
            callback.cancel()
        }
        if let err = result.error {
            throw MCPOAuthError.callbackFailed(err)
        }
        guard let code = result.code, !code.isEmpty else {
            throw MCPOAuthError.callbackFailed("Missing authorization code from \(serverName)")
        }

        // Exchange authorization code for access_token
        return try await exchangeCode(
            tokenEndpoint: meta.tokenEndpoint,
            code: code,
            redirectUri: redirectUri,
            clientId: clientId,
            clientSecret: clientSecret,
            codeVerifier: verifier
        )
    }

    static func refreshIfNeeded(_ oauth: MCPOAuthState) async -> MCPOAuthState {
        guard oauth.isExpired,
              let refresh = oauth.refreshToken, !refresh.isEmpty,
              let tokEp = oauth.tokenEndpoint, let url = URL(string: tokEp) else {
            return oauth
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var params = [
            "grant_type=refresh_token",
            "refresh_token=\(formEncode(refresh))"
        ]
        if let cid = oauth.clientId, !cid.isEmpty {
            params.append("client_id=\(formEncode(cid))")
        }
        if let cs = oauth.clientSecret, !cs.isEmpty {
            params.append("client_secret=\(formEncode(cs))")
        }
        req.httpBody = params.joined(separator: "&").data(using: .utf8)

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = obj["access_token"] as? String, !newAccess.isEmpty else {
            return oauth
        }
        var updated = oauth
        updated.accessToken = newAccess
        if let nr = obj["refresh_token"] as? String, !nr.isEmpty { updated.refreshToken = nr }
        if let exp = (obj["expires_in"] as? NSNumber)?.int64Value {
            updated.expiresAtMs = Int64(Date().timeIntervalSince1970 * 1000.0) + exp * 1000
        }
        return updated
    }

    private static func exchangeCode(
        tokenEndpoint: String,
        code: String,
        redirectUri: String,
        clientId: String,
        clientSecret: String?,
        codeVerifier: String
    ) async throws -> MCPOAuthState {
        guard let url = URL(string: tokenEndpoint) else {
            throw MCPOAuthError.tokenExchangeFailed("Invalid token endpoint URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        var params = [
            "grant_type=authorization_code",
            "code=\(formEncode(code))",
            "redirect_uri=\(formEncode(redirectUri))",
            "client_id=\(formEncode(clientId))",
            "code_verifier=\(formEncode(codeVerifier))"
        ]
        if let cs = clientSecret, !cs.isEmpty {
            params.append("client_secret=\(formEncode(cs))")
        }
        req.httpBody = params.joined(separator: "&").data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw MCPOAuthError.tokenExchangeFailed(body.prefix(240).description)
        }
        let expMs: Int64? = (obj["expires_in"] as? NSNumber).map {
            Int64(Date().timeIntervalSince1970 * 1000.0) + $0.int64Value * 1000
        }
        return MCPOAuthState(
            accessToken: accessToken,
            refreshToken: obj["refresh_token"] as? String,
            expiresAtMs: expMs,
            tokenEndpoint: tokenEndpoint,
            clientId: clientId,
            clientSecret: clientSecret,
            scope: obj["scope"] as? String
        )
    }

    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Ephemeral loopback HTTP server on `127.0.0.1` capturing a single OAuth 2.1 redirect callback.
private final class LoopbackOAuthCallbackServer: @unchecked Sendable {
    struct CallbackResult {
        var code: String?
        var error: String?
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "audacity.mcp.oauth.callback")
    private var continuation: CheckedContinuation<CallbackResult, Error>?
    private let expectedState: String
    private var completed = false
    private(set) var port: UInt16 = 0

    private init(listener: NWListener, expectedState: String) {
        self.listener = listener
        self.expectedState = expectedState
    }

    static func start(expectedState: String) async throws -> LoopbackOAuthCallbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let server = LoopbackOAuthCallbackServer(listener: listener, expectedState: expectedState)

        final class SettleFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryClaim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let settled = SettleFlag()

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    guard settled.tryClaim() else { return }
                    let p = listener?.port?.rawValue ?? 0
                    if p > 0 {
                        cont.resume(returning: p)
                    } else {
                        cont.resume(throwing: MCPOAuthError.callbackFailed("Could not bind local OAuth callback port"))
                    }
                case .failed(let e):
                    guard settled.tryClaim() else { return }
                    cont.resume(throwing: e)
                case .cancelled:
                    guard settled.tryClaim() else { return }
                    cont.resume(throwing: MCPOAuthError.callbackFailed("OAuth callback listener cancelled"))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak server] conn in
                server?.handleConnection(conn)
            }
            listener.start(queue: server.queue)
            server.queue.asyncAfter(deadline: .now() + 5) {
                guard settled.tryClaim() else { return }
                listener.cancel()
                cont.resume(throwing: MCPOAuthError.callbackFailed("Timed out binding local OAuth callback port"))
            }
        }
        server.port = boundPort
        return server
    }

    func waitForCallback(timeoutSeconds: TimeInterval) async throws -> CallbackResult {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: MCPOAuthError.callbackFailed("OAuth callback server deallocated"))
                    return
                }
                if self.completed {
                    cont.resume(throwing: MCPOAuthError.callbackFailed("OAuth callback already cancelled"))
                    return
                }
                self.continuation = cont
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                    guard let self, !self.completed else { return }
                    self.completed = true
                    self.continuation?.resume(throwing: MCPOAuthError.callbackFailed("Timed out waiting for browser sign-in"))
                    self.continuation = nil
                }
            }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.completed {
                self.completed = true
                self.continuation?.resume(throwing: CancellationError())
                self.continuation = nil
            }
            self.listener.cancel()
        }
    }

    func stop() {
        listener.cancel()
    }

    private func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHeaders(conn: conn, buffer: Data())
    }

    private func receiveHeaders(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let d = data { acc.append(d) }
            let headerEnd = Data("\r\n\r\n".utf8)
            if acc.range(of: headerEnd) != nil || isComplete || error != nil || acc.count >= 32768 {
                self.processCallbackRequest(conn: conn, data: acc)
            } else {
                self.receiveHeaders(conn: conn, buffer: acc)
            }
        }
    }

    private func processCallbackRequest(conn: NWConnection, data: Data) {
        let raw = String(data: data, encoding: .utf8) ?? ""
        let firstLine = raw.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let target = parts.count >= 2 ? String(parts[1]) : "/"
        let comps = URLComponents(string: "http://127.0.0.1\(target)")
        let path = comps?.path ?? "/"

        // Ignore browser auxiliary requests like /favicon.ico without terminating the flow!
        if path != "/callback" && path != "/" {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let q = comps?.queryItems ?? []
        let code = q.first(where: { $0.name == "code" })?.value
        let state = q.first(where: { $0.name == "state" })?.value
        let err = q.first(where: { $0.name == "error_description" })?.value
            ?? q.first(where: { $0.name == "error" })?.value

        let ok = (err == nil && code != nil && state == self.expectedState)
        let safeMsg = ok
            ? "You can close this browser tab and return to Audacity Studio."
            : htmlEscape(err ?? "State mismatch or missing code.")
        let html = """
        <!doctype html><html><body style="font-family:-apple-system,sans-serif;background:#151619;color:#eef;display:flex;align-items:center;justify-content:center;height:100vh;margin:0">
        <div style="text-align:center;padding:32px;border-radius:14px;background:#1d1e22;border:1px solid rgba(255,255,255,0.1)">
        <h2 style="margin:0 0 8px 0">\(ok ? "Connected to Audacity Studio" : "Sign-in Failed")</h2>
        <p style="color:#9aa;margin:0">\(safeMsg)</p>
        </div></body></html>
        """
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })

        if !self.completed && (code != nil || err != nil) {
            self.completed = true
            if state != self.expectedState && err == nil {
                self.continuation?.resume(returning: CallbackResult(code: nil, error: "OAuth state mismatch"))
            } else {
                self.continuation?.resume(returning: CallbackResult(code: code, error: err))
            }
            self.continuation = nil
        }
    }
}
