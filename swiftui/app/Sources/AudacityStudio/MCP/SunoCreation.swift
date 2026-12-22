import Foundation

extension MCPServerConfig {
    var isSuno: Bool {
        AudioMCPCatalog.providers.contains { $0.id == "suno" && $0.matches(self) }
    }

    var offersSunoStems: Bool {
        isSuno && Set(cachedTools.map(\.name)).isSuperset(of: ["audio-stems-create", "audio-stems-retrieve", "audio-download"])
    }

    var offersSunoCreation: Bool {
        isSuno && cachedTools.contains { $0.name == "audio-create" }
    }

    var preferredTool: MCPToolSpec? {
        if offersSunoCreation { return cachedTools.first { $0.name == "audio-create" } }
        for group in MCPToolGroup.allCases {
            if let action = actions.first(where: { $0.group == group }) { return action }
        }
        return nil
    }
}

enum SunoKind: String, CaseIterable {
    case song = "Song"
    case instrumental = "Instrumental"
    case sound = "Sound effect"
    case loop = "Loop"

    var isShort: Bool { self == .sound || self == .loop }
    var tool: String { isShort ? "sounds-create" : "audio-create" }
    var action: String {
        switch self {
        case .song: "Create song"
        case .instrumental: "Create instrumental"
        case .sound: "Create sound"
        case .loop: "Create loop"
        }
    }
}

struct SunoDraft: Equatable {
    var prompt = ""
    var customLyrics = false
    var lyrics = ""
    var style = ""
    var title = ""
    var duration: Int?
    var tempo: Int?

    func problem(for kind: SunoKind) -> String? {
        let custom = kind == .song && customLyrics
        let words = (custom ? lyrics : prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return custom ? "Enter your lyrics to start." : "Describe the sound to start." }
        let limit = custom ? 5000 : (kind.isShort ? 500 : 3000)
        if words.count > limit { return "Shorten \(custom ? "your lyrics" : "the description") to \(limit) characters." }
        if custom && style.count > 1000 { return "Shorten the style to 1,000 characters." }
        if title.count > 256 { return "Shorten the title to 256 characters." }
        if !kind.isShort, let duration, !(15...360).contains(duration) { return "Choose a length from 15 to 360 seconds." }
        if kind == .loop, let tempo, !(1...300).contains(tempo) { return "Choose a tempo from 1 to 300 BPM." }
        return nil
    }

    /// The two song modes are mutually exclusive. Never submit hidden form fields.
    func arguments(for kind: SunoKind, requestID: String) -> [String: Any]? {
        guard problem(for: kind) == nil else { return nil }
        var args: [String: Any] = ["idempotency_key": requestID]
        func include(_ key: String, _ value: String) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { args[key] = text }
        }
        include("title", title)
        if kind == .song && customLyrics {
            include("lyrics", lyrics)
            include("style", style)
        } else {
            include("description", prompt)
        }
        if kind.isShort {
            if kind == .loop {
                args["loop"] = true
                if let tempo { args["tempo"] = tempo }
            }
        } else {
            if kind == .instrumental { args["instrumental"] = true }
            if let duration { args["duration"] = duration }
        }
        return args
    }
}

/// Values used to render Suno's structured responses and equivalent JSON text blocks.
struct SunoClip: Identifiable, Equatable {
    let id: String
    var title = ""
    var status = ""
    var url: URL?
    var notice: String?
    var failure: String?

    var playerURL: URL? {
        guard let url, url.scheme == "https", ["suno.com", "www.suno.com"].contains(url.host?.lowercased()),
              UUID(uuidString: id) != nil, url.path == "/song/\(id)" else { return nil }
        return URL(string: "https://suno.com/embed/\(id)")
    }

    var isReady: Bool { status == "streaming" || status == "complete" || (url != nil && status.isEmpty) }
    var pending: Bool { !isReady && failure == nil }

    static func payload(_ result: [String: Any]) -> [String: Any] {
        if let object = result["structuredContent"] as? [String: Any], !object.isEmpty { return object }
        for block in result["content"] as? [[String: Any]] ?? [] {
            if let text = block["text"] as? String,
               let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                return object
            }
        }
        return result
    }

    static func errorMessage(_ result: [String: Any]) -> String? {
        let response = payload(result)
        let reason = response["reason"] as? String ?? response["code"] as? String
        switch reason {
        case "quota_exhausted", "insufficient_credits": return "There aren’t enough Suno credits for this request. Check your balance in Suno."
        case "feature_not_on_plan", "plan_required": return "This feature isn’t included in your Suno plan."
        case "rate_limited": return "Suno is busy. Wait a moment before trying again."
        case "daily_limit_exceeded": return "You’ve reached today’s Suno limit."
        default: break
        }
        if let message = response["error"] as? String, !message.isEmpty { return message }
        guard result["isError"] as? Bool == true else { return nil }
        let content = result["content"] as? [[String: Any]]
        let text = response["message"] as? String ?? content?.first?["text"] as? String
        if let text, !text.isEmpty, !text.hasPrefix("{") { return String(text.prefix(300)) }
        return "Suno couldn’t complete this request. Check your library before creating another version."
    }

    static func parse(_ result: [String: Any]) -> [SunoClip] {
        let response = payload(result)
        let versions = (response["clips"] ?? response["items"] ?? response["songs"]) as? [[String: Any]] ?? []
        if versions.isEmpty, let ids = response["clip_ids"] as? [String], !ids.isEmpty {
            return ids.filter { !$0.isEmpty }.map { SunoClip(id: $0) }
        }
        let items = versions.isEmpty ? [response] : versions
        return items.compactMap { item in
            guard let id = (item["id"] ?? item["clip_id"]) as? String, !id.isEmpty else { return nil }
            let status = item["status"] as? String ?? ""
            var link: URL?
            if let text = item["song_url"] as? String, let url = URL(string: text),
               url.scheme == "https", let host = url.host?.lowercased(),
               host == "suno.com" || host.hasSuffix(".suno.com") {
                link = url
            }
            let failure = item["error"] as? String ?? (status == "error" ? "Suno could not finish this version." : nil)
            return SunoClip(id: id, title: item["title"] as? String ?? "", status: status,
                            url: link, notice: item["moderation_warning"] as? String, failure: failure)
        }
    }
}

/// Each explicit creation gets one ID. Looking up a pending version never
/// re-submits the paid creation request.
enum SunoRequest: Equatable {
    case create(SunoKind, SunoDraft, UUID)
    case library
    case toolResult(String, title: String)

    static func forTool(_ tool: MCPToolSpec) -> Self? {
        switch tool.name {
        case "audio-create", "audio-covers-create", "audio-extensions-create", "audio-edit",
             "audio-full-song", "audio-mashups-create", "audio-retrieve", "audio-wait",
             "library-list", "library-search", "library-liked", "albums-list-clips",
             "playlists-list-clips", "sounds-create", "speech-create":
            return .toolResult(tool.name, title: tool.actionTitle)
        default: return nil
        }
    }
    case check([SunoClip])
    case download(SunoClip, confirmed: Bool)

    var tool: String {
        switch self {
        case .create(let kind, _, _): kind.tool
        case .toolResult(let name, _): name
        case .library: "library-list"
        case .check: "audio-wait"
        case .download: "audio-download"
        }
    }

    var name: String {
        switch self {
        case .create(let kind, _, _): kind.rawValue
        case .toolResult(_, let title): title
        case .library: "Recent songs"
        case .check: "Check progress"
        case .download: "Download"
        }
    }

    var arguments: [String: Any]? {
        switch self {
        case .create(let kind, let draft, let id):
            return draft.arguments(for: kind, requestID: id.uuidString)
        case .toolResult: return nil // Arguments come from the shared tool form.
        case .library: return ["limit": 12]
        case .check(let clips):
            let ids = clips.filter(\.pending).map(\.id)
            return ids.isEmpty ? nil : ["ids": Array(ids.prefix(12)), "until": "playable"]
        case .download(let clip, let confirmed):
            var args: [String: Any] = ["id": clip.id, "format": "mp3"]
            if confirmed { args["confirm"] = true }
            return args
        }
    }
}

extension SunoClip {
    static func merging(_ previous: [SunoClip], with updates: [SunoClip]) -> [SunoClip] {
        if previous.isEmpty { return updates }
        return previous.map { clip in
            updates.first(where: { $0.id == clip.id }) ?? clip
        }
    }
}
