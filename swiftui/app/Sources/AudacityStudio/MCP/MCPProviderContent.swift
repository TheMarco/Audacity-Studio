import Foundation
import UniformTypeIdentifiers

enum MCPActionSource: String, Codable {
    case prompt, resource, template
}

extension MCPToolSpec {
    var buttonTitle: String {
        switch source {
        case .prompt: "Preview prompt"
        case .resource, .template: "Open resource"
        case nil: actionTitle
        }
    }

    static func providerContent(_ directory: [String: Any]) -> [MCPToolSpec] {
        let prompts = directory["prompts"] as? [[String: Any]] ?? []
        let resources = directory["resources"] as? [[String: Any]] ?? []
        let templates = directory["resourceTemplates"] as? [[String: Any]] ?? []
        return prompts.compactMap { entry($0, source: .prompt) }
            + resources.compactMap { entry($0, source: .resource) }
            + templates.compactMap { entry($0, source: .template) }
    }

    static func entry(_ row: [String: Any], source: MCPActionSource) -> MCPToolSpec? {
        let key = source == .prompt ? "name" : source == .template ? "uriTemplate" : "uri"
        guard let name = row[key] as? String, !name.isEmpty else { return nil }
        var properties: [String: [String: Any]] = [:]
        var required: [String] = []
        var hint = (row["description"] ?? row["mimeType"]) as? String ?? ""
        switch source {
        case .prompt:
            for argument in row["arguments"] as? [[String: Any]] ?? [] {
                guard let id = argument["name"] as? String else { continue }
                var field: [String: Any] = ["type": "string"]
                field["description"] = argument["description"] as? String
                field["title"] = argument["title"] as? String
                properties[id] = field
                if argument["required"] as? Bool == true { required.append(id) }
            }
        case .resource: break
        case .template:
            do {
                for id in try MCPResourceTemplate(name).variables { properties[id] = ["type": "string"] }
                if hint.isEmpty { hint = "Fill in the values for the resource you want to open." }
            } catch {
                // Keep the provider entry usable even when its template is nonstandard.
                hint = "Enter the complete address of this resource."
                properties["uri"] = ["type": "string", "title": "Resource address"]
                required = ["uri"]
            }
        }
        let schema: [String: Any] = ["type": "object", "properties": properties, "required": required]
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else { return nil }
        let title = row["title"] as? String ?? (source == .prompt ? nil : row["name"] as? String)
        return MCPToolSpec(name: name, title: title, description: hint,
                           inputSchemaJson: String(decoding: data, as: UTF8.self), source: source)
    }

    func completionRequest(field: String, values: [String: String]) -> [String: Any]? {
        let reference: [String: String]
        switch source {
        case .prompt: reference = ["type": "ref/prompt", "name": name]
        case .template: reference = ["type": "ref/resource", "uri": name]
        default: return nil
        }
        let fields = Set(MCPAudioIntelligence.parseFields(for: self).map(\.name))
        guard fields.contains(field) else { return nil }
        let context = values.filter { fields.contains($0.key) && $0.key != field && !$0.value.isEmpty }
        var params: [String: Any] = ["ref": reference, "argument": ["name": field, "value": values[field] ?? ""]]
        if !context.isEmpty { params["context"] = ["arguments": context] }
        return ["jsonrpc": "2.0", "id": 2, "method": "completion/complete", "params": params]
    }

    func request(arguments: [String: Any]) throws -> [String: Any] {
        let method: String
        let params: [String: Any]
        switch source {
        case .prompt:
            guard let values = arguments as? [String: String] else {
                throw MCPActionError("Prompt arguments must be text.")
            }
            method = "prompts/get"
            params = ["name": name, "arguments": values]
        case .resource:
            method = "resources/read"
            params = ["uri": name]
        case .template:
            guard let values = arguments as? [String: String] else {
                throw MCPActionError("Resource fields must be text.")
            }
            let uri: String
            if let template = try? MCPResourceTemplate(name) {
                uri = try template.expand(values)
            } else if let address = values["uri"], !address.isEmpty {
                uri = address
            } else {
                throw MCPActionError("Enter the resource address.")
            }
            method = "resources/read"
            params = ["uri": uri]
        case nil:
            method = "tools/call"
            params = ["name": name, "arguments": arguments]
        }
        return ["jsonrpc": "2.0", "id": 2, "method": method, "params": params]
    }
}

struct MCPResultFile: Identifiable, Equatable {
    let url: URL
    let name: String
    let mimeType: String
    var id: URL { url }
    var isImage: Bool { mimeType.hasPrefix("image/") }
}

/// Convert the three server result shapes to common content blocks. Reading
/// links remains explicit and scoped to the originating provider.
struct MCPProviderOutput {
    var result: [String: Any]
    var links: [MCPToolSpec] = []
    var files: [MCPResultFile] = []

    init(_ raw: [String: Any], directory: URL) throws {
        result = raw
        var blocks = raw["content"] as? [[String: Any]] ?? []
        for item in raw["contents"] as? [[String: Any]] ?? [] {
            blocks.append(["type": "resource", "resource": item])
        }
        let messages = raw["messages"] as? [[String: Any]] ?? []
        for message in messages {
            guard var block = message["content"] as? [String: Any] else { continue }
            if messages.count > 1, let text = block["text"] as? String, let role = message["role"] as? String {
                block["text"] = "\(role.capitalized)\n\(text)"
            }
            blocks.append(block)
        }
        guard !blocks.isEmpty else { return }
        result.removeValue(forKey: "contents")
        result.removeValue(forKey: "messages")
        var content: [[String: Any]] = []
        var seen = Set<String>()
        for block in blocks {
            let type = block["type"] as? String
            let item = block["resource"] as? [String: Any] ?? block
            if type == "resource_link" || (type == "resource" && item["text"] == nil && item["blob"] == nil) {
                if let link = MCPToolSpec.entry(item, source: .resource), seen.insert(link.id).inserted { links.append(link) }
            } else if type == "resource", let text = item["text"] as? String {
                content.append(["type": "text", "text": text])
            } else if type == "image" || type == "resource", let encoded = (item["blob"] ?? item["data"]) as? String {
                var mime = (item["mimeType"] as? String ?? "application/octet-stream").lowercased()
                // Resource MIME types are optional. Decode only the first 12 bytes
                // here so large clips are decoded in full just once, on import.
                if type == "resource", !mime.hasPrefix("audio/"),
                   let header = Data(base64Encoded: String(encoded.prefix(16))),
                   let detected = MCPClientManager.sniffAudioFormat(header) {
                    mime = detected.1
                }
                let filename = (item["uri"] as? String).flatMap { URL(string: $0)?.lastPathComponent }
                if mime.hasPrefix("audio/") {
                    var audio: [String: Any] = ["type": "audio", "mimeType": mime, "data": encoded]
                    audio["title"] = item["title"] ?? item["name"] ?? filename
                    content.append(audio)
                    continue
                }
                guard let data = Data(base64Encoded: encoded), !data.isEmpty else {
                    content.append(["type": "text", "text": "Couldn’t read the file returned by this provider."])
                    continue
                }
                let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "bin"
                let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
                try data.write(to: url, options: .atomic)
                let name = filename.flatMap { $0.isEmpty ? nil : $0 } ?? "Result \(files.count + 1).\(ext)"
                files.append(MCPResultFile(url: url, name: name, mimeType: mime))
            } else {
                content.append(block)
            }
        }
        result["content"] = content
    }
}

extension MCPAudioFieldBinding {
    // Existing files keep their encoding. WAV/MP3 export options apply only to timeline audio.
    func deliveryChoices(for server: MCPServerConfig) -> [MCPAudioDeliveryMode] {
        MCPAudioDeliveryMode.allCases.filter { mode in
            if mode == .scenarioUpload { return server.providerHint == "scenario" }
            if source == .file && (mode == .dataUriMp3 || mode == .dataUriWav) {
                return mode == (delivery == .dataUriMp3 ? .dataUriMp3 : .dataUriWav)
            }
            return true
        }
    }

    func deliveryLabel(_ mode: MCPAudioDeliveryMode) -> String {
        guard source == .file else { return mode.label }
        switch mode {
        case .filePath: return "Local file path"
        case .base64Wav: return "Raw Base64"
        case .dataUriWav, .dataUriMp3: return "Data URI"
        case .scenarioUpload: return mode.label
        }
    }
}

extension MCPParsedField {
    /// Explicit encoding hints take precedence over the transport defaults.
    func audioDelivery(for server: MCPServerConfig, fileType: String? = nil) -> MCPAudioDeliveryMode {
        let encoding = (schema["contentEncoding"] as? String)?.lowercased()
        let format = (schema["format"] as? String)?.lowercased()
        let mediaType = (schema["contentMediaType"] as? String)?.lowercased() ?? fileType
        let uri: MCPAudioDeliveryMode = mediaType == "audio/mpeg" || mediaType == "audio/mp3" ? .dataUriMp3 : .dataUriWav
        if encoding == "base64" || format == "byte" { return .base64Wav }
        let hint = description.lowercased()
        if hint.contains("data uri") || hint.contains("data url") { return uri }
        if name.lowercased().hasSuffix("_base64") || hint.contains("raw base64") { return .base64Wav }
        if server.transport == .stdio { return .filePath }
        return server.providerHint == "scenario" ? .scenarioUpload : uri
    }
}

struct MCPDestination: Identifiable {
    let server: MCPServerConfig
    let tool: MCPToolSpec
    let field: MCPParsedField
    var id: [String] { [server.id, tool.id, field.name] }

    static func choices(_ servers: [MCPServerConfig], audio: Bool) -> [Self] {
        servers.filter { $0.enabled && $0.isConnected }.flatMap { server in
            server.cachedTools.flatMap { tool in
                MCPAudioIntelligence.parseFields(for: tool).compactMap { field in
                    guard audio ? field.kind == .audioInput : field.kind == .prompt else { return nil }
                    return Self(server: server, tool: tool, field: field)
                }
            }
        }
    }
}
