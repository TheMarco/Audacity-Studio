import Foundation

// ============================================================================
// Universal Audio MCP Data Models & Curated Audio Provider Marketplace
// Mirrors NeuralChroma's MCP Studio architecture, tailored for Audio & DAW workflows
// ============================================================================

let kMCPKeychainSentinel = "__KEYCHAIN__"

enum MCPTransportKind: String, Codable, CaseIterable, Identifiable {
    case http = "http"
    case stdio = "stdio"
    var id: String { rawValue }
    var label: String { self == .http ? "Streamable HTTP / SSE" : "Local Command (stdio)" }
}

struct MCPOAuthState: Codable, Equatable {
    var accessToken: String? = nil
    var refreshToken: String? = nil
    var expiresAtMs: Int64? = nil
    var tokenEndpoint: String? = nil
    var clientId: String? = nil
    var clientSecret: String? = nil
    var scope: String? = nil

    var isSignedIn: Bool {
        guard let tok = accessToken, !tok.isEmpty else { return false }
        return true
    }

    var isExpired: Bool {
        guard let exp = expiresAtMs else { return false }
        return Int64(Date().timeIntervalSince1970 * 1000.0) >= exp - 30_000
    }
}

struct MCPToolSpec: Codable, Identifiable, Equatable {
    var name: String
    var title: String? = nil
    var description: String = ""
    var inputSchemaJson: String = "{\"type\":\"object\",\"properties\":{}}"

    var id: String { name }
    var displayName: String { (title?.isEmpty == false ? title! : name) }

    func parsedSchema() -> [String: Any] {
        guard let data = inputSchemaJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [:]]
        }
        return obj
    }
}

struct MCPServerConfig: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var providerHint: String = "custom"
    var transport: MCPTransportKind = .http
    var enabled: Bool = true
    var url: String = ""
    var headers: [String: String] = [:]
    var command: String = ""
    var args: [String] = []
    var env: [String: String] = [:]
    var oauth: MCPOAuthState? = nil
    var timeoutSeconds: Int = 180
    var cachedTools: [MCPToolSpec] = []
    var lastConnectedMs: Int64? = nil
    var lastServerInfo: String? = nil
    var lastError: String? = nil

    static func sanitizedId(from raw: String) -> String {
        let cleaned = raw.lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "-"
        }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "mcp-\(Int(Date().timeIntervalSince1970))" : s
    }

    var isConnected: Bool {
        lastConnectedMs != nil && (lastError == nil || lastError?.isEmpty == true)
    }
}

// ============================================================================
// Audio Input Injection & Output Asset Models
// ============================================================================

enum MCPAudioSourceKind: String, CaseIterable, Identifiable {
    case none         = "none"
    case fullMix      = "full_mix"
    case activeTrack  = "active_track"
    case selection    = "selection"
    case selectedClip = "selected_clip"
    case file         = "file"
    case manual       = "manual"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none:         return "None (Skip)"
        case .fullMix:      return "Full Mix"
        case .activeTrack:  return "Active Track"
        case .selection:    return "Time Selection"
        case .selectedClip: return "Selected Clip"
        case .file:         return "File…"
        case .manual:       return "URL / Manual"
        }
    }

    var icon: String {
        switch self {
        case .none:         return "minus.circle"
        case .fullMix:      return "waveform.path"
        case .activeTrack:  return "music.note.list"
        case .selection:    return "selection.pin.in.out"
        case .selectedClip: return "scissors"
        case .file:         return "doc.badge.plus"
        case .manual:       return "link"
        }
    }
}

enum MCPAudioDeliveryMode: String, CaseIterable, Identifiable {
    case filePath       = "file_path"
    case dataUriWav     = "data_uri_wav"
    case dataUriMp3     = "data_uri_mp3"
    case base64Wav      = "base64_wav"
    case scenarioUpload = "scenario_upload"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .filePath:       return "Local File Path (WAV)"
        case .dataUriWav:     return "Data URI (WAV)"
        case .dataUriMp3:     return "Data URI (MP3)"
        case .base64Wav:      return "Raw Base64 (WAV)"
        case .scenarioUpload: return "Upload Asset (Scenario)"
        }
    }
}

struct MCPAudioFieldBinding: Equatable {
    var source: MCPAudioSourceKind = .fullMix
    var delivery: MCPAudioDeliveryMode = .dataUriWav
    var customFilePath: String = ""
    var manualValue: String = ""
}

struct MCPOutputAudioAsset: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var index: Int
    var localPath: String
    var filename: String
    var mimeType: String
    var bytes: Int
    var durationSec: Double? = nil
    var sourceUrl: String? = nil
}

enum MCPRunStatus: String, Codable {
    case running
    case completed
    case failed
    case cancelled
}

struct MCPRunJob: Identifiable, Equatable {
    var id: String = UUID().uuidString
    var serverId: String
    var serverName: String
    var toolName: String
    var promptSummary: String
    var startedAt: Date = Date()
    var finishedAt: Date? = nil
    var status: MCPRunStatus = .running
    var progressMessage: String = "Sending request…"
    var textOutput: String = ""
    var audioAssets: [MCPOutputAudioAsset] = []
    var error: String? = nil
}

struct MCPDiscoveredLocalServer: Identifiable, Equatable {
    var id: String { "\(sourceApp)::\(config.id)" }
    var sourceApp: String
    var sourcePath: String
    var config: MCPServerConfig
}

// ============================================================================
// Curated Audio MCP Marketplace Catalog
// ============================================================================

enum AudioMCPCategory: String, CaseIterable, Identifiable {
    case all        = "All Providers"
    case voiceTts   = "Voice & TTS"
    case musicSfx   = "Music & SFX"
    case multimodal = "Multi-Model Hubs"
    case local      = "Free / Local"

    var id: String { rawValue }
}

struct AudioMCPMarketplaceProvider: Identifiable {
    let id: String
    let name: String
    let providerHint: String
    let tagline: String
    let description: String
    let category: AudioMCPCategory
    let capabilities: [String]
    let pricingSummary: String
    let transport: MCPTransportKind
    let url: String
    let command: String
    let args: [String]
    let supportsOAuth: Bool
    let keysUrl: String
    let headerKey: String
    let headerPrefix: String
    let placeholderKey: String
    let monogram: String
    let accentHex: UInt32
}

enum AudioMCPCatalog {
    static let providers: [AudioMCPMarketplaceProvider] = [
        AudioMCPMarketplaceProvider(
            id: "elevenlabs",
            name: "ElevenLabs",
            providerHint: "elevenlabs",
            tagline: "Studio TTS, Sound Effects, Music, Audio Isolation & Scribe",
            description: "Official hosted ElevenLabs MCP server with one-click OAuth 2.1 sign-in. Generate expressive voices, custom sound effects, full music tracks, voice isolation, dubbing, and Scribe transcriptions directly onto your timeline.",
            category: .voiceTts,
            capabilities: ["Text-to-Speech", "Sound Effects", "Music Gen", "Audio Isolation", "OAuth 2.1"],
            pricingSummary: "Free tier + Credits · Official Hosted MCP",
            transport: .http,
            url: "https://api.elevenlabs.io/v1/mcp",
            command: "",
            args: [],
            supportsOAuth: true,
            keysUrl: "https://elevenlabs.io/app/settings/api-keys",
            headerKey: "xi-api-key",
            headerPrefix: "",
            placeholderKey: "sk_...",
            monogram: "XI",
            accentHex: 0x3B82F6
        ),
        AudioMCPMarketplaceProvider(
            id: "fal",
            name: "fal.ai",
            providerHint: "fal",
            tagline: "Stable Audio, MMAudio, Chatterbox TTS, Demucs & 600+ Models",
            description: "Official fal.ai MCP Relay with Streamable HTTP & OAuth 2.1. Run Stable Audio 2, MMAudio Foley, Kokoro/Chatterbox TTS, Demucs stem splitting, and open-weights music generators at serverless speed.",
            category: .musicSfx,
            capabilities: ["Music Gen", "Foley SFX", "TTS", "Stem Separation", "OAuth 2.1"],
            pricingSummary: "Pay-per-run · ~$0.01–$0.05 / clip",
            transport: .http,
            url: "https://mcp.fal.ai/mcp-relay",
            command: "",
            args: [],
            supportsOAuth: true,
            keysUrl: "https://fal.ai/dashboard/keys",
            headerKey: "Authorization",
            headerPrefix: "Key ",
            placeholderKey: "fal_...",
            monogram: "f",
            accentHex: 0x06B6D4
        ),
        AudioMCPMarketplaceProvider(
            id: "scenario",
            name: "Scenario",
            providerHint: "scenario",
            tagline: "MiniMax Music/Speech, SFX, Custom Workflows & Asset Uploads",
            description: "Connect to Scenario's hosted MCP for game & media audio pipelines—MiniMax speech/music models, sound effect generators, automated job polling, and audio asset uploads.",
            category: .multimodal,
            capabilities: ["Guided Models", "Music & SFX", "Job Polling", "Asset Upload", "OAuth 2.1"],
            pricingSummary: "Credits · Official Hosted MCP",
            transport: .http,
            url: "https://mcp.scenario.com/mcp",
            command: "",
            args: [],
            supportsOAuth: true,
            keysUrl: "https://app.scenario.com/settings/api-keys",
            headerKey: "Authorization",
            headerPrefix: "Bearer ",
            placeholderKey: "api_...",
            monogram: "S",
            accentHex: 0x6366F1
        ),
        AudioMCPMarketplaceProvider(
            id: "replicate",
            name: "Replicate",
            providerHint: "replicate",
            tagline: "Open-Weights MusicGen, Demucs, Stable Audio Open & Whisper",
            description: "Official Replicate MCP endpoint connecting open-source audio models including Meta MusicGen, Demucs stem separators, Bark, Stable Audio Open, and Whisper transcription.",
            category: .multimodal,
            capabilities: ["MusicGen", "Demucs", "Stable Audio", "Open Weights", "OAuth 2.1"],
            pricingSummary: "Pay-per-second · ~$0.01–$0.05 / run",
            transport: .http,
            url: "https://mcp.replicate.com/sse",
            command: "",
            args: [],
            supportsOAuth: true,
            keysUrl: "https://replicate.com/account/api-tokens",
            headerKey: "Authorization",
            headerPrefix: "Bearer ",
            placeholderKey: "r8_...",
            monogram: "R",
            accentHex: 0x10B981
        ),
        AudioMCPMarketplaceProvider(
            id: "mcp-tts-local",
            name: "Local TTS MCP (stdio)",
            providerHint: "mcp-tts",
            tagline: "Zero-cost macOS Voices, OpenAI TTS & Gemini TTS via npx",
            description: "Runs a lightweight local stdio MCP server (`mcp-tts`) for rapid offline macOS speech synthesis, voiceover scratch tracks, or BYOK OpenAI/Gemini TTS directly to disk.",
            category: .local,
            capabilities: ["Free Local", "macOS Say", "BYOK TTS", "stdio"],
            pricingSummary: "Free / Local stdio",
            transport: .stdio,
            url: "",
            command: "npx",
            args: ["-y", "mcp-tts"],
            supportsOAuth: false,
            keysUrl: "https://github.com/blacktop/mcp-tts",
            headerKey: "",
            headerPrefix: "",
            placeholderKey: "",
            monogram: "T",
            accentHex: 0xF59E0B
        ),
    ]
}

// ============================================================================
// Smart JSON Schema Field & Tool Intelligence (Audio-Aware!)
// ============================================================================

enum MCPFieldKind: Equatable {
    case prompt
    case audioInput
    case enumChoice([String])
    case number(min: Double?, max: Double?, isInteger: Bool)
    case boolean
    case jsonRaw
    case text
}

struct MCPParsedField: Identifiable {
    let name: String
    let title: String
    let description: String
    let required: Bool
    let kind: MCPFieldKind
    let defaultValue: Any?
    var id: String { name }
}

enum MCPToolTier: Int {
    case audioCreative = 0
    case browse = 1
    case meta = 2
}

enum MCPAudioIntelligence {
    static func classifyTool(_ tool: MCPToolSpec) -> MCPToolTier {
        let n = tool.name.lowercased()
        let d = tool.description.lowercased()
        if n.contains("tools_search") || n.contains("tools_list") || n.contains("tool_execute")
            || n.hasPrefix("diagnostics") || n.hasPrefix("feedback") || n == "usage"
            || n.hasPrefix("memory_") || n.hasPrefix("skill_") || n.hasPrefix("teams_")
            || n.hasPrefix("projects_") {
            return .meta
        }
        let audioKeywords = [
            "audio", "music", "sound", "sfx", "speech", "tts", "voice", "speak", "say",
            "sing", "song", "stem", "demucs", "dub", "isolate", "transcrib", "scribe",
            "whisper", "foley", "melody", "beat", "narrat", "podcast", "dialog",
            "generate", "create_", "model_run", "workflow_run", "synthesize", "clone"
        ]
        if audioKeywords.contains(where: { n.contains($0) || d.contains($0) }) {
            return .audioCreative
        }
        return .browse
    }

    static func sortTools(_ tools: [MCPToolSpec]) -> (primary: [MCPToolSpec], meta: [MCPToolSpec]) {
        var creative: [MCPToolSpec] = []
        var browse: [MCPToolSpec] = []
        var meta: [MCPToolSpec] = []
        for t in tools {
            switch classifyTool(t) {
            case .audioCreative: creative.append(t)
            case .browse: browse.append(t)
            case .meta: meta.append(t)
            }
        }
        return (creative + browse, meta)
    }

    static func parseFields(for tool: MCPToolSpec) -> [MCPParsedField] {
        let schema = tool.parsedSchema()
        let props = schema["properties"] as? [String: [String: Any]] ?? [:]
        let reqList = Set(schema["required"] as? [String] ?? [])

        var fields: [MCPParsedField] = []
        for (key, def) in props {
            let title = (def["title"] as? String) ?? prettifyFieldName(key)
            let desc = (def["description"] as? String) ?? ""
            let isReq = reqList.contains(key)
            let kind = classifyField(name: key, schema: def, desc: desc)
            fields.append(MCPParsedField(
                name: key,
                title: title,
                description: desc,
                required: isReq,
                kind: kind,
                defaultValue: def["default"]
            ))
        }

        // Priority order: prompts -> audio inputs -> required -> alphabetical
        fields.sort { a, b in
            func rank(_ f: MCPParsedField) -> Int {
                switch f.kind {
                case .prompt: return 0
                case .audioInput: return 1
                default: return f.required ? 2 : 3
                }
            }
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            if a.required != b.required { return a.required }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return fields
    }

    static func classifyField(name: String, schema: [String: Any], desc: String) -> MCPFieldKind {
        let low = name.lowercased()
        let lowDesc = desc.lowercased()

        // Unwrap anyOf / oneOf nullable union schemas while preserving inner enum/min/max/type
        let effective: [String: Any] = {
            if schema["type"] != nil || schema["enum"] != nil { return schema }
            for unionKey in ["anyOf", "oneOf"] {
                if let subs = schema[unionKey] as? [[String: Any]] {
                    if let nonNull = subs.first(where: {
                        let t = ($0["type"] as? String)?.lowercased()
                        return t != "null" && (t != nil || $0["enum"] != nil)
                    }) {
                        var merged = schema
                        for (k, v) in nonNull { merged[k] = v }
                        return merged
                    }
                }
            }
            return schema
        }()

        let typeStr: String = {
            if let t = effective["type"] as? String { return t.lowercased() }
            if let arr = effective["type"] as? [String] {
                return arr.first(where: { $0.lowercased() != "null" })?.lowercased() ?? "string"
            }
            return "string"
        }()

        if let rawEnum = effective["enum"] as? [Any], !rawEnum.isEmpty {
            let strs = rawEnum.map { "\($0)" }
            return .enumChoice(strs)
        }
        if typeStr == "boolean" { return .boolean }
        if typeStr == "integer" || typeStr == "number" {
            let minV = (effective["minimum"] as? NSNumber)?.doubleValue
            let maxV = (effective["maximum"] as? NSNumber)?.doubleValue
            return .number(min: minV, max: maxV, isInteger: typeStr == "integer")
        }
        if typeStr == "object" || typeStr == "array" {
            return .jsonRaw
        }

        // Check prompt / script / lyrics / text-to-speak fields FIRST so `system_prompt`,
        // `audio_prompt`, `music_prompt`, etc. are never misclassified as binary audio inputs!
        let tokens = Set(low.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init))
        let promptHints = ["prompt", "text", "lyrics", "script", "description", "caption", "dialogue", "query", "input_text"]
        if promptHints.contains(where: { low == $0 || low.hasSuffix("_\($0)") || tokens.contains("prompt") }) {
            return .prompt
        }

        // Exclude non-input metadata / output / format / model fields from audio injection
        let excludedAudioTokens: Set<String> = [
            "output", "format", "codec", "quality", "duration", "rate", "channels",
            "bitrate", "waveform", "model", "style", "preset", "genre", "mood", "bpm", "tempo", "dir", "directory", "folder"
        ]
        let isExcluded = !tokens.isDisjoint(with: excludedAudioTokens) || low.hasPrefix("output_") || low.hasSuffix("_format")

        // Detect audio input parameters with token-boundary precision
        let exactOrSuffixAudioNames = [
            "audio", "audio_file", "audio_url", "audio_uri", "audio_path", "audio_base64", "audio_data",
            "audio_input", "input_audio", "source_audio", "reference_audio", "ref_audio",
            "sound_file", "input_file", "file_path", "media_url", "media_file", "track_file",
            "voice_sample", "voice_audio", "recording", "stem_file", "stem_audio", "wav_file", "mp3_file"
        ]
        let isAudioNameMatch = exactOrSuffixAudioNames.contains(where: { low == $0 || low.hasSuffix("_\($0)") })
        let isAudioDesc = (lowDesc.contains("audio file") || lowDesc.contains("path to audio")
                           || lowDesc.contains("path to an audio") || lowDesc.contains("input audio")
                           || lowDesc.contains("reference audio") || lowDesc.contains("audio url")
                           || lowDesc.contains("base64 audio") || lowDesc.contains("data uri"))
        if !isExcluded && (isAudioNameMatch || isAudioDesc) {
            return .audioInput
        }

        return .text
    }

    static func prettifyFieldName(_ key: String) -> String {
        key.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    static func isSensitiveKey(_ key: String) -> Bool {
        let low = key.lowercased()
        let nonSecretKeys: Set<String> = ["keyboard_layout", "hotkey", "primary_key", "sort_key", "musical_key", "key_signature"]
        if nonSecretKeys.contains(low) || low.contains("keyboard") { return false }
        return low.contains("authorization") || low.contains("api-key") || low.contains("api_key")
            || low.contains("apikey") || low.contains("token") || low.contains("secret")
            || low.contains("password") || low.contains("passwd") || low.contains("xi-api-key")
            || low.contains("cookie") || low.contains("credential") || low.contains("private_key")
            || low.contains("access_key") || low.contains("auth_key")
            || low == "key" || low.hasSuffix("_api_key") || low.hasSuffix("-api-key")
    }
}
