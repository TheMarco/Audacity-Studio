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

    static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// A single Studio client owns the cache. Never put hydrated credentials in
/// observable server state, on disk, or in job results.
@MainActor
final class MCPServerVault {
    enum Failure: LocalizedError {
        case unavailable, missing, save
        var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t access the saved sign-in. Try again when Keychain access is available."
            case .missing: "The saved sign-in is missing. Reconnect the provider in Connect."
            case .save: "Couldn’t update Keychain. Your connection changes weren’t saved."
            }
        }
    }

    private struct StoredServerSecrets: Codable, Equatable {
        var headers: [String: String] = [:]
        var env: [String: String] = [:]
        var oauth: MCPOAuthState?

        init(_ config: MCPServerConfig) {
            headers = config.headers.filter { MCPAudioIntelligence.isSensitiveKey($0.key) && !$0.value.isEmpty }
            env = config.env.filter { MCPAudioIntelligence.isSensitiveKey($0.key) && !$0.value.isEmpty }
            if [config.oauth?.accessToken, config.oauth?.refreshToken, config.oauth?.clientSecret]
                .contains(where: { $0?.isEmpty == false }) { oauth = config.oauth }
        }

        var hasReferences: Bool {
            headers.values.contains(kMCPKeychainSentinel) || env.values.contains(kMCPKeychainSentinel)
                || oauth?.accessToken == kMCPKeychainSentinel || oauth?.refreshToken == kMCPKeychainSentinel
                || oauth?.clientSecret == kMCPKeychainSentinel
        }
    }

    private let read: (String) -> MCPKeychainVault.ReadResult
    private let write: (String, String) -> Bool
    private let delete: (String) -> Bool
    private var session: [String: StoredServerSecrets] = [:]

    init(read: @escaping (String) -> MCPKeychainVault.ReadResult = MCPKeychainVault.readStatus,
         write: @escaping (String, String) -> Bool = MCPKeychainVault.write,
         delete: @escaping (String) -> Bool = MCPKeychainVault.delete) {
        self.read = read
        self.write = write
        self.delete = delete
    }

    func clear() { session.removeAll() }

    func remove(_ id: String) throws {
        guard delete("server:\(id)") else { throw Failure.save }
        session[id] = nil
    }

    func hydrated(_ config: MCPServerConfig) throws -> MCPServerConfig {
        let refs = StoredServerSecrets(config)
        guard refs.hasReferences else { return config }
        let saved: StoredServerSecrets
        if let cached = session[config.id] {
            saved = cached
        } else {
            switch read("server:\(config.id)") {
            case .found(let raw):
                guard let decoded = try? JSONDecoder().decode(StoredServerSecrets.self, from: Data(raw.utf8))
                else { throw Failure.missing }
                saved = decoded
            case .notFound: throw Failure.missing
            case .error: throw Failure.unavailable
            }
        }

        func resolve(_ value: String?) throws -> String {
            guard let value, !value.isEmpty, value != kMCPKeychainSentinel else { throw Failure.missing }
            return value
        }
        var result = config
        for (k, v) in refs.headers where v == kMCPKeychainSentinel { result.headers[k] = try resolve(saved.headers[k]) }
        for (k, v) in refs.env where v == kMCPKeychainSentinel { result.env[k] = try resolve(saved.env[k]) }
        if var oa = result.oauth {
            if oa.accessToken == kMCPKeychainSentinel { oa.accessToken = try resolve(saved.oauth?.accessToken) }
            if oa.refreshToken == kMCPKeychainSentinel { oa.refreshToken = try resolve(saved.oauth?.refreshToken) }
            if oa.clientSecret == kMCPKeychainSentinel { oa.clientSecret = try resolve(saved.oauth?.clientSecret) }
            result.oauth = oa
        }
        session[config.id] = saved
        return result
    }

    func redacted(_ config: MCPServerConfig, replacing previous: MCPServerConfig?) throws -> MCPServerConfig {
        let refs = StoredServerSecrets(config)
        let old = previous.map(StoredServerSecrets.init)
        if refs.headers.isEmpty && refs.env.isEmpty && refs.oauth == nil {
            if old?.hasReferences == true || session[config.id] != nil { try remove(config.id) }
            return config
        }
        var result = config
        for k in refs.headers.keys { result.headers[k] = kMCPKeychainSentinel }
        for k in refs.env.keys { result.env[k] = kMCPKeychainSentinel }
        if result.oauth?.accessToken?.isEmpty == false { result.oauth?.accessToken = kMCPKeychainSentinel }
        if result.oauth?.refreshToken?.isEmpty == false { result.oauth?.refreshToken = kMCPKeychainSentinel }
        if result.oauth?.clientSecret?.isEmpty == false { result.oauth?.clientSecret = kMCPKeychainSentinel }

        // Renames, connection status and tool discovery leave credentials alone.
        if refs == old && refs == StoredServerSecrets(result) { return result }
        let secrets = try StoredServerSecrets(hydrated(config))
        if session[config.id] != secrets {
            let data = try JSONEncoder().encode(secrets)
            guard write("server:\(config.id)", String(decoding: data, as: UTF8.self)) else { throw Failure.save }
            session[config.id] = secrets
        }
        return result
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
        let supportsClientMetadata: Bool
        let resource: String?
        let resourceScopes: [String]
        let scopesSupported: [String]

        // Prefer each server's existing registration flow. CIMD-only servers
        // fetch Studio's public client identity and require its exact redirect.
        var usesHostedClient: Bool { registrationEndpoint == nil && supportsClientMetadata }

        func requestedScopes(for server: String) -> [String] {
            guard URL(string: server)?.host?.lowercased().hasSuffix(".elevenlabs.io") == true else {
                return resourceScopes
            }
            // The combined ElevenLabs endpoint also advertises permissions
            // for managing workspace members, webhooks and agents.
            let creative: Set<String> = ["text_to_speech", "speech_history_read", "flows",
                                         "voice_generation", "image_video_generation", "user_read",
                                         "pronunciation_dictionaries_read"]
            return resourceScopes.filter(creative.contains)
        }
    }

    static let clientDocument = "https://cdn.jsdelivr.net/gh/TheMarco/Audacity-Studio@main/swiftui/oauth/client.json"
    static let clientPort: UInt16 = 49627

    static func redirectURL(port: UInt16) -> String { "http://127.0.0.1:\(port)/callback" }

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
        var resource: String?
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
                // Bind sign-in and token requests to the advertised MCP resource.
                if let advertised = obj["resource"] as? String,
                   advertised == mcpUrlString || advertised + "/" == mcpUrlString {
                    resource = advertised
                }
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
                        registrationEndpoint: regEp?.isEmpty == false ? regEp : nil,
                        supportsClientMetadata: obj["client_id_metadata_document_supported"] as? Bool == true,
                        resource: resource,
                        resourceScopes: prmScopes,
                        scopesSupported: scopes
                    )
                }
            }
        }

        throw MCPOAuthError.discoveryFailed("Couldn’t load sign-in details. Check the server URL and try again.")
    }

    /// Uses a registered loopback callback for CIMD and a fresh port for dynamic registration.
    static func performBrowserSignIn(serverName: String, mcpUrlString: String) async throws -> MCPOAuthState {
        let meta = try await discoverMetadata(mcpUrlString: mcpUrlString)
        let verifier = randomBase64Url(byteCount: 32)
        let challenge = base64Url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomBase64Url(byteCount: 16)

        guard meta.usesHostedClient || meta.registrationEndpoint != nil else {
            throw MCPOAuthError.discoveryFailed("\(serverName) requires a registered client. Check its setup guide for other ways to connect.")
        }
        let callback = try await LoopbackOAuthCallbackServer.start(
            expectedState: state, port: meta.usesHostedClient ? clientPort : nil)
        defer { callback.stop() }
        let redirectUri = redirectURL(port: callback.port)

        // Dynamic Client Registration (RFC 7591) if advertised
        let clientId: String
        var clientSecret: String? = nil
        if meta.usesHostedClient {
            clientId = clientDocument
        } else {
            guard let regEp = meta.registrationEndpoint, let regUrl = URL(string: regEp) else {
                throw MCPOAuthError.discoveryFailed("Invalid registration URL for \(serverName).")
            }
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
                throw MCPOAuthError.discoveryFailed("Dynamic client registration failed for \(serverName). Check the provider’s connection instructions.")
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
        if let resource = meta.resource {
            items.append(URLQueryItem(name: "resource", value: resource))
        }
        let scopes = meta.requestedScopes(for: mcpUrlString)
        if !scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " ")))
        }
        comps.queryItems = items

        guard let authUrl = comps.url else {
            throw MCPOAuthError.discoveryFailed("Failed to assemble OAuth authorization URL")
        }

        // Open default system browser on MainActor
        let opened = await MainActor.run { NSWorkspace.shared.open(authUrl) }
        guard opened else { throw MCPOAuthError.callbackFailed("Couldn’t open the browser.") }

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
            codeVerifier: verifier,
            resource: meta.resource
        )
    }

    static func expirationMilliseconds(_ raw: Any?, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int64? {
        let value: String
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.stringValue
        } else if let text = raw as? String {
            value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }
        guard let seconds = Int64(value) ?? Double(value).flatMap({ Int64(exactly: $0.rounded(.down)) }),
              seconds >= 0 else { return nil }
        let (duration, tooLong) = seconds.multipliedReportingOverflow(by: 1000)
        let (expiry, tooLate) = now.addingReportingOverflow(duration)
        return tooLong || tooLate ? nil : expiry
    }

    // Optional timing metadata must never invalidate a successful token rotation.
    static func tokenState(_ response: [String: Any], updating previous: MCPOAuthState,
                           now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> MCPOAuthState? {
        guard let access = response["access_token"] as? String, !access.isEmpty else { return nil }
        var state = previous
        state.accessToken = access
        if let refresh = response["refresh_token"] as? String, !refresh.isEmpty { state.refreshToken = refresh }
        // When omitted, start the prior duration again from this response, never the old deadline.
        let lifetime: Any? = response["expires_in"] ?? previous.lifetimeSeconds
        state.expiresAtMs = expirationMilliseconds(lifetime, now: now)
        state.lifetimeSeconds = state.expiresAtMs.flatMap { $0 > now ? ($0 - now) / 1000 : nil }
        return state
    }

    static func refresh(_ oauth: MCPOAuthState) async -> MCPOAuthState {
        guard let refresh = oauth.refreshToken, !refresh.isEmpty,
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
        if let resource = oauth.resource {
            params.append("resource=\(formEncode(resource))")
        }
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
              let updated = tokenState(obj, updating: oauth) else {
            return oauth
        }
        return updated
    }

    private static func exchangeCode(
        tokenEndpoint: String,
        code: String,
        redirectUri: String,
        clientId: String,
        clientSecret: String?,
        codeVerifier: String,
        resource: String?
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
        if let resource {
            params.append("resource=\(formEncode(resource))")
        }
        if let cs = clientSecret, !cs.isEmpty {
            params.append("client_secret=\(formEncode(cs))")
        }
        req.httpBody = params.joined(separator: "&").data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let initial = MCPOAuthState(tokenEndpoint: tokenEndpoint, clientId: clientId,
                                    clientSecret: clientSecret, resource: resource)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var state = tokenState(obj, updating: initial) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw MCPOAuthError.tokenExchangeFailed(body.prefix(240).description)
        }
        state.scope = obj["scope"] as? String
        return state
    }

    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Loopback HTTP server on `127.0.0.1` capturing a single OAuth 2.1 redirect callback.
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

    static func start(expectedState: String, port: UInt16?) async throws -> LoopbackOAuthCallbackServer {
        let params = NWParameters.tcp
        let localPort = port.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: localPort)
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
