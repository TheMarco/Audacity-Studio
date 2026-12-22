import Foundation

/// Keep model inputs scoped to the exact tool and model the user inspected.
/// An old model's schema must never change a different tool's request.
struct MCPModelSetup {
    let serverID: String
    let original: MCPToolSpec
    let modelKey: String
    let model: String
    let form: MCPToolSpec

    init(serverID: String, workflow: MCPGuidedWorkflow, model: String, result: [String: Any]) throws {
        guard let target = workflow.inputField, let key = workflow.lookupKey,
              let input = Self.inputSchema(from: result) else {
            throw MCPActionError("No editable model controls were returned. Use the input editor or All tools.")
        }
        var schema = workflow.tool.parsedSchema()
        var properties = schema["properties"] as? [String: [String: Any]] ?? [:]
        properties[target.name] = input
        schema["properties"] = properties
        var spec = workflow.tool
        spec.inputSchemaJson = String(decoding: try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]), as: UTF8.self)
        self.serverID = serverID
        original = workflow.tool
        modelKey = key.name
        self.model = model
        form = spec
    }

    func applies(server: MCPServerConfig, tool: MCPToolSpec, values: [String: String]) -> Bool {
        serverID == server.id && original == tool && model == values[modelKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func inputSchema(from result: [String: Any]) -> [String: Any]? {
        typealias Object = [String: Any]
        let root = SunoClip.payload(result)
        func resolve(_ value: Object, depth: Int) -> Object? {
            guard depth < 6 else { return nil }
            // Read only the declared input schema, never the output schema.
            for key in ["input_schema", "inputSchema", "input", "Input", "schema", "openapi_schema",
                        "components", "schemas", "latest_version", "model", "data"] {
                if let dict = value[key] as? Object, let nested = resolve(dict, depth: depth + 1) { return nested }
            }
            if let props = value["properties"] as? [String: Object], !props.isEmpty {
                return ["type": "object", "properties": props, "required": value["required"] as? [String] ?? []]
            }
            if let rows = value["parameters"] as? [Object] ?? value["inputs"] as? [Object] {
                var props: [String: Object] = [:]
                var required: [String] = []
                for row in rows {
                    guard let name = row["name"] as? String ?? row["key"] as? String, !name.isEmpty else { continue }
                    var field = row
                    if row["array"] as? Bool == true { field = ["type": "array", "items": row] }
                    props[name] = field
                    if row["required"] as? Bool == true { required.append(name) }
                }
                if !props.isEmpty { return ["type": "object", "properties": props, "required": required] }
            }
            return nil
        }
        return resolve(root, depth: 0)
    }
}

extension MCPGuidedWorkflow {
    var lookupKey: MCPParsedField? {
        if kind == .workflow { return fields.first { ["workflowid", "workflow"].contains($0.workflowKey) && $0.kind == .text } }
        return kind == .runModel ? modelField : nil
    }

    var queryField: MCPParsedField? {
        fields.first { MCPWorkflowLookup.queryKeys.contains($0.workflowKey) && ($0.kind == .text || $0.kind == .prompt) }
    }

    var supportsInlineSearch: Bool {
        guard kind == .findModel, queryField != nil else { return false }
        return fields.allSatisfy {
            !$0.required || $0.defaultValue != nil || queryField?.id == $0.id || $0.workflowKey == "target"
        }
    }

    func modelValues(_ choice: MCPWorkflowChoice) -> [String: String]? {
        guard let field = modelField else { return nil }
        switch field.workflowKey {
        case "version", "modelversion":
            guard let version = choice.version, !version.isEmpty else { return nil }
            return [field.name: version]
        default:
            if let owner = fields.first(where: { $0.workflowKey == "owner" }) {
                let parts = choice.id.split(separator: "/", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return [owner.name: String(parts[0]), field.name: String(parts[1])]
            }
            return [field.name: choice.id]
        }
    }
}

extension MCPServerConfig {
    func schemaTool(for kind: MCPWorkflowKind) -> MCPToolSpec? {
        let keys = kind == .workflow ? ["workflowschemaget", "getworkflowschema"] :
            ["getmodelschema", "modelschemaget", "getmodel", "modelsget", "getmodels"]
        return keys.compactMap { key in cachedTools.first { $0.workflowKey == key } }.first
    }

    var pricingTool: MCPToolSpec? { cachedTools.first { $0.workflowKey == "getpricing" } }
}
