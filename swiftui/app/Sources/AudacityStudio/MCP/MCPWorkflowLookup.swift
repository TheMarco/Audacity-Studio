import Foundation

struct MCPWorkflowChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let detail: String
    let version: String?
}

enum MCPWorkflowLookup {
    static let queryKeys = ["search", "query", "q", "text", "task", "searchterm", "keyword", "keywords"]
    static let modelKeys = ["model", "modelid", "endpointid", "endpoint", "version", "modelversion", "modelname"]

    static func projectValues(_ values: [String: String]) -> [String: String] {
        values.filter { ($0.key == "team_id" || $0.key == "project_id") && !$0.value.isEmpty }
    }

    static func arguments(_ tool: MCPToolSpec, values: [String: String]) throws -> [String: Any] {
        var args: [String: Any] = [:]
        for field in MCPAudioIntelligence.parseFields(for: tool) {
            if let raw = values[field.name]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                if field.name == "public", field.kind == .boolean, tool.workflowKey == "search", let flag = Bool(raw) {
                    args[field.name] = flag
                    continue
                }
                guard field.kind == .text || field.kind == .prompt else {
                    throw MCPActionError("Open All tools to set \(field.title).")
                }
                args[field.name] = raw
            } else if field.workflowKey == "target", tool.workflowKey == "search",
                      (field.kind == .text || field.enumValues.contains { $0 as? String == "models" }) {
                args[field.name] = "models"
            } else if field.required, let value = field.defaultValue, !(value is NSNull) {
                args[field.name] = value
            }
            if let issue = field.validationError(value: args[field.name]) {
                throw MCPActionError("\(issue) Open All tools for the complete form.")
            }
        }
        return args
    }

    static func readableText(_ result: [String: Any]) -> String {
        let blocks = result["content"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        if !text.isEmpty { return text }
        let object = SunoClip.payload(result)
        if let prices = object["prices"] as? [[String: Any]] {
            let lines = prices.compactMap { row -> String? in
                guard let amount = row["unit_price"] as? NSNumber, let unit = row["unit"] as? String else { return nil }
                return "\(amount.stringValue) \(row["currency"] as? String ?? "") per \(unit)"
            }
            if !lines.isEmpty { return lines.joined(separator: "\n") }
        }
        guard !object.isEmpty, let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func choices(_ result: [String: Any], voices: Bool) -> [MCPWorkflowChoice] {
        let container = SunoClip.payload(result)
        let keys = voices ? ["voices", "results", "items", "data"] : ["models", "results", "items", "data", "endpoints", "predictions", "candidates", "hits"]
        func rows(_ value: Any?, depth: Int) -> [[String: Any]] {
            guard depth < 4 else { return [] }
            if let items = value as? [[String: Any]] { return items }
            if let dict = value as? [String: Any] {
                for key in keys where dict[key] != nil {
                    let items = rows(dict[key], depth: depth + 1)
                    if !items.isEmpty { return items }
                }
            }
            return []
        }
        var candidates = rows(container, depth: 0)
        if candidates.isEmpty {
            for block in result["content"] as? [[String: Any]] ?? [] {
                guard let text = block["text"] as? String,
                      let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { continue }
                candidates += rows(value, depth: 0)
            }
        }
        if candidates.isEmpty { candidates = [container] }
        var seen = Set<String>()
        return candidates.compactMap { row in
            func first(_ fields: [String]) -> String? {
                fields.compactMap { row[$0] as? String }.first { !$0.isEmpty }
            }
            let metadata = row["metadata"] as? [String: Any]
            let ownerAndName = (row["owner"] as? String).flatMap { owner in
                (row["name"] as? String).map { "\(owner)/\($0)" }
            }
            let id = voices ? first(["voice_id", "voiceId", "id"])
                : (first(["endpoint_id", "endpointId", "model_id", "modelId"]) ?? ownerAndName ?? first(["id", "slug"]))
            guard let id, seen.insert(id).inserted else { return nil }
            let name = first(["title", "display_name", "name"]) ?? metadata?["display_name"] as? String ?? id
            let detail = first(["description", "shortDescription", "category", "language"]) ?? metadata?["description"] as? String ?? ""
            let version = (row["latest_version"] as? [String: Any])?["id"] as? String ?? first(["version_id", "version"])
            return MCPWorkflowChoice(id: id, name: name, detail: detail, version: version)
        }
    }
}
