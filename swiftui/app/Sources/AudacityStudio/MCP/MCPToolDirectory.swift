import Foundation

struct MCPActionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The handshake determines which lists are legal. Each list has its own
/// cursor space, even when two lists return the same opaque cursor.
struct MCPToolPages {
    private enum List: String {
        case tools, prompts, resources, resourceTemplates
        var method: String { self == .resourceTemplates ? "resources/templates/list" : "\(rawValue)/list" }
        var key: String {
            switch self {
            case .tools, .prompts: "name"
            case .resources: "uri"
            case .resourceTemplates: "uriTemplate"
            }
        }
    }

    private var lists: [List] = [.tools]
    private var seen = Set<String>()
    private var names = Set<String>()
    private var results: [String: [[String: Any]]] = [:]
    private(set) var id = 2
    var items: [[String: Any]] { results["tools"] ?? [] }

    mutating func begin(_ handshake: [String: Any]) throws -> [String: Any] {
        if let error = handshake["error"] as? [String: Any] {
            throw MCPActionError(error["message"] as? String ?? "The provider couldn’t start.")
        }
        guard let result = handshake["result"] as? [String: Any] else {
            throw MCPActionError("The provider didn’t finish connecting.")
        }
        let caps = result["capabilities"] as? [String: Any] ?? [:]
        lists = []
        if caps["tools"] != nil { lists.append(.tools) }
        if caps["prompts"] != nil { lists.append(.prompts) }
        if caps["resources"] != nil { lists += [.resources, .resourceTemplates] }
        // Some older tool servers omit capabilities entirely.
        if lists.isEmpty { lists = [.tools] }
        return request(lists[0])
    }

    private func request(_ list: List, cursor: String? = nil) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": list.method,
         "params": cursor.map { ["cursor": $0] } ?? [:]]
    }

    mutating func consume(_ reply: [String: Any]) throws -> [String: Any]? {
        guard let list = lists.first else { throw MCPActionError("Unexpected extra catalog page.") }
        if let error = reply["error"] as? [String: Any] {
            // A provider may implement resources/list without URI templates.
            guard list == .resourceTemplates && error["code"] as? Int == -32601 else {
                throw MCPActionError(error["message"] as? String ?? "Couldn’t load \(list.rawValue).")
            }
        } else {
            guard let result = reply["result"] as? [String: Any],
                  let rows = result[list.rawValue] as? [[String: Any]] else {
                throw MCPActionError("The provider didn’t return its \(list.rawValue) list.")
            }
            for row in rows {
                if let name = row[list.key] as? String, !name.isEmpty, names.insert(name).inserted {
                    results[list.rawValue, default: []].append(row)
                }
            }
            if let cursor = result["nextCursor"] as? String, !cursor.isEmpty {
                guard seen.insert(cursor).inserted else {
                    throw MCPActionError("The provider repeated a page of \(list.rawValue). Try refreshing the connection.")
                }
                id += 1
                return request(list, cursor: cursor)
            }
        }
        lists.removeFirst()
        names.removeAll()
        seen.removeAll()
        id += 1
        return lists.first.map { request($0) }
    }

    var combined: [String: Any] { ["id": 2, "result": results] }
}

enum MCPToolGroup: String, CaseIterable {
    case create = "Create"
    case edit = "Edit & mix"
    case analyze = "Analyze & transcribe"
    case library = "Library & files"
    case prompts = "Prompts"
    case resources = "Resources"
    case browse = "Explore"
    case account = "Account & utilities"

    var symbol: String {
        switch self {
        case .create: "plus.circle"
        case .edit: "slider.horizontal.3"
        case .analyze: "waveform.path.ecg"
        case .library: "music.note.list"
        case .prompts: "text.bubble"
        case .resources: "books.vertical"
        case .browse: "square.grid.2x2"
        case .account: "gearshape"
        }
    }
}

extension MCPToolSpec {
    var actionTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return MCPAudioIntelligence.prettifyFieldName(name.replacingOccurrences(of: ".", with: " "))
    }

    var group: MCPToolGroup {
        if let source { return source == .prompt ? .prompts : .resources }
        let words = Set((name + " " + (title ?? "")).lowercased().split { !$0.isLetter }.map(String.init))
        if !words.isDisjoint(with: ["account", "usage", "balance", "costs", "credits", "billing", "quota", "settings"]) { return .account }
        if !words.isDisjoint(with: ["stems", "separate", "isolate", "isolation", "mix", "master", "enhance", "denoise", "trim", "remix", "replace", "extend", "extensions", "edit", "convert", "dub"]) { return .edit }
        if !words.isDisjoint(with: ["transcript", "transcribe", "transcription", "analysis", "analyze", "alignment", "detect", "identify", "listen", "stt"]) { return .analyze }
        if !words.isDisjoint(with: ["library", "upload", "uploads", "download", "export", "album", "albums", "playlist", "playlists", "files", "workspace", "workspaces", "history"]) { return .library }
        if !words.isDisjoint(with: ["create", "make", "generate", "compose", "tts", "speak", "synthesize", "synthesis", "clone"]) { return .create }
        if MCPAudioIntelligence.classifyTool(self) == .meta { return .account }
        return .browse
    }

    var guidance: String {
        let lines = description.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let body = lines.drop(while: { $0.caseInsensitiveCompare(actionTitle) == .orderedSame }).joined(separator: " ")
        guard let range = body.range(of: ". ") else { return body }
        return String(body[...range.lowerBound])
    }

    func matches(_ query: String) -> Bool {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        if terms.isEmpty { return true }
        let text = "\(actionTitle) \(name) \(group.rawValue) \(description)".lowercased()
        return terms.allSatisfy { text.contains($0) }
    }
}


/// Give the next tool a reference picker instead of requiring the user to copy IDs from JSON.
struct MCPResultReference: Equatable, Identifiable {
    let id: String
    let title: String
    let url: URL?

    static func parse(_ result: [String: Any]) -> [MCPResultReference] {
        let body = SunoClip.payload(result)
        var rows = [body]
        for key in body.keys.sorted() {
            if let children = body[key] as? [[String: Any]] { rows.append(contentsOf: children) }
        }
        var seen = Set<String>()
        return rows.compactMap { row in
            let label = ["title", "name", "display_name", "label"].compactMap { row[$0] as? String }.first
            let id = ["id", "clip_id", "audio_id", "voice_id", "model_id", "project_id", "job_id"]
                .compactMap { row[$0] as? String }.first
            let url = ["song_url", "web_url", "url", "uri"].compactMap { row[$0] as? String }
                .compactMap(URL.init(string:)).first { $0.scheme == "https" && $0.host != nil }
            guard let value = id ?? url?.absoluteString, !value.isEmpty, seen.insert(value).inserted else { return nil }
            let title = label?.isEmpty == false ? label! : url?.host ?? value
            return MCPResultReference(id: value, title: title, url: url)
        }
    }
}

extension MCPParsedField {
    var canPickReference: Bool {
        guard kind == .text || kind == .stringList else { return false }
        let key = name.lowercased()
        return key == "id" || key == "ids" || key.hasSuffix("_id") || key.hasSuffix("_ids")
    }

    func listValue(_ raw: String) -> [String] {
        raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var objectFields: [MCPParsedField] {
        guard kind == .jsonRaw else { return [] }
        let item = isArray ? (schema["items"] as? [String: Any] ?? [:]) : schema
        return MCPAudioIntelligence.parseFields(in: item)
    }

    var isArray: Bool { schema["type"] as? String == "array" }

    func typedObject(_ value: Any) -> Any {
        let children = objectFields
        guard !children.isEmpty else { return value }
        func convert(_ dict: [String: Any]) -> [String: Any] {
            var result = dict
            for child in children {
                guard let raw = dict[child.name] as? String else { continue }
                switch child.kind {
                case .number(_, _, let integer):
                    if integer, let n = Int(raw) { result[child.name] = n }
                    else if !integer, let n = Double(raw), n.isFinite { result[child.name] = n }
                case .boolean:
                    if let b = Bool(raw) { result[child.name] = b }
                case .enumChoice:
                    if let v = child.enumValues.first(where: { "\($0)" == raw }) { result[child.name] = v }
                case .stringList:
                    result[child.name] = child.listValue(raw.replacingOccurrences(of: ",", with: "\n"))
                case .jsonRaw:
                    if let nested = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) {
                        result[child.name] = child.typedObject(nested)
                    }
                default: break
                }
            }
            return result
        }
        if let rows = value as? [[String: Any]] { return rows.map(convert) }
        if let row = value as? [String: Any] { return convert(row) }
        return value
    }

    func validationError(value: Any?) -> String? {
        guard let value else { return required ? "Add a value for \(title)." : nil }
        if case let .number(minimum, maximum, integer) = kind {
            guard let n = value as? NSNumber else { return "Enter a number for \(title)." }
            let v = n.doubleValue
            if !v.isFinite || (integer && v != v.rounded()) { return "Enter a valid number for \(title)." }
            if let minimum, v < minimum { return "\(title) must be at least \(minimum.formatted())." }
            if let maximum, v > maximum { return "\(title) must be at most \(maximum.formatted())." }
        }
        if kind == .jsonRaw && value is String { return "Check the JSON for \(title)." }
        if let text = value as? String {
            if let max = schema["maxLength"] as? Int, text.count > max { return "\(title) allows up to \(max) characters." }
            if let min = schema["minLength"] as? Int, text.count < min { return "\(title) needs at least \(min) characters." }
        }
        if isArray {
            guard let items = value as? [Any] else { return "\(title) needs a list of items." }
            if let max = schema["maxItems"] as? Int, items.count > max { return "\(title) allows up to \(max) items." }
            if let min = schema["minItems"] as? Int, items.count < min { return "\(title) needs at least \(min) items." }
        }
        let fields = objectFields
        if !fields.isEmpty {
            let rows = isArray ? value as? [[String: Any]] : (value as? [String: Any]).map { [$0] }
            guard let rows else { return "Check the format of \(title)." }
            for (index, row) in rows.enumerated() {
                for field in fields {
                    if let issue = field.validationError(value: row[field.name]) {
                        let prefix = isArray ? "\(title) \(index + 1)" : title
                        return "\(prefix) · \(issue)"
                    }
                }
            }
        }
        return nil
    }
}

extension MCPServerConfig {
    func matchingActions(_ query: String) -> [MCPToolSpec] {
        let provider = name.lowercased()
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).filter { !provider.contains($0) }
        let remaining = words.joined(separator: " ")
        var direct: [MCPToolSpec] = [], other: [MCPToolSpec] = []
        for action in actions {
            let heading = (action.actionTitle + " " + action.name).lowercased()
            if words.allSatisfy({ heading.contains($0) }) { direct.append(action) }
            else if action.matches(remaining) { other.append(action) }
        }
        return direct + other
    }
}
