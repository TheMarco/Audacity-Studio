import Foundation

/// Keep only identifiers needed for a later status lookup, never the input
/// payload. A status check must not be able to resubmit the generation.
struct MCPModelJob: Equatable {
    let id: String
    let model: String?
    let status: String
    let serverURL: String
    let serverCommand: String
    let serverArgs: [String]
    private let followUp: [String: String]

    init?(server: MCPServerConfig, tool: String, arguments: [String: Any], result: [String: Any]) {
        guard let task = server.guidedWorkflows.first(where: { $0.tool.name == tool }) else { return nil }
        serverURL = server.url
        serverCommand = server.command
        serverArgs = server.args
        let payload = SunoClip.payload(result)
        if server.workflowProvider == "elevenlabs", tool.hasPrefix("creative_") {
            guard payload["all_completed"] as? Bool != true, payload["has_failures"] as? Bool != true,
                  arguments["estimate_only"] as? Bool != true,
                  let flow = (payload["flow_id"] ?? arguments["flow_id"]) as? String, !flow.isEmpty else { return nil }
            let sessions = payload["session_ids"] as? [String] ??
                (payload["session_id"] as? String).map { [$0] } ?? arguments["session_ids"] as? [String] ?? []
            guard !sessions.isEmpty, sessions.allSatisfy({ !$0.isEmpty }) else { return nil }
            id = flow
            model = nil
            status = "processing"
            followUp = ["flow_id": flow, "session_ids": sessions.joined(separator: "\n")]
            return
        }
        guard [.runModel, .workflow, .status].contains(task.kind) else { return nil }
        var context: [String: String] = [:]
        if server.needsScenarioProject {
            for key in ["team_id", "project_id"] { context[key] = arguments[key] as? String }
        }
        followUp = context
        let body = payload["prediction"] as? [String: Any] ?? payload["job"] as? [String: Any] ?? payload
        let idKeys = ["request_id", "requestId", "prediction_id", "predictionId", "job_id", "jobId", "id"]
        let modelKeys = ["endpoint_id", "endpointId", "model_id", "modelId", "model"]
        func value(in object: [String: Any], keys: [String]) -> String? {
            keys.compactMap { object[$0] as? String }.first { !$0.isEmpty }
        }
        guard let identifier = value(in: body, keys: idKeys) ?? (task.kind == .status ? value(in: arguments, keys: idKeys) : nil)
        else { return nil }
        let state = (value(in: body, keys: ["status", "state"]) ?? "").lowercased()
        guard !["failed", "failure", "error", "canceled", "cancelled"].contains(state) else { return nil }
        if ["success", "succeeded", "complete", "completed", "done"].contains(state) {
            guard task.tool.workflowKey != "getjobresult", server.cachedTools.contains(where: { $0.workflowKey == "getjobresult" }) else { return nil }
        }
        id = identifier
        model = value(in: body, keys: modelKeys) ?? value(in: arguments, keys: modelKeys)
        status = state
    }

    static func lookupArguments(_ tool: MCPToolSpec, job: String, original: [String: Any]) -> [String: Any]? {
        let properties = tool.parsedSchema()["properties"] as? [String: Any] ?? [:]
        let wait = tool.name == "jobs_wait"
        let keys = wait ? ["job_ids", "jobIds"] : ["job_id", "jobId"]
        guard let key = keys.first(where: { properties[$0] != nil }) else { return nil }
        var args: [String: Any] = [:]
        if wait { args[key] = [job] } else { args[key] = job }
        for name in ["team_id", "project_id"] where properties[name] != nil {
            if let value = original[name] as? String, !value.isEmpty { args[name] = value }
        }
        return args
    }

    func next(on server: MCPServerConfig) -> (task: MCPGuidedWorkflow, values: [String: String])? {
        guard server.enabled, server.url == serverURL, server.command == serverCommand, server.args == serverArgs else { return nil }
        let finished = ["success", "succeeded", "complete", "completed", "done"].contains(status)
        let actions = server.guidedWorkflows.filter { $0.kind == .status }
        if followUp["flow_id"] != nil {
            guard let step = actions.first(where: { $0.tool.name == "creative_get_flow_run_status" }) else { return nil }
            return (step, followUp)
        }
        guard let step = actions.first(where: { ($0.tool.workflowKey == "getjobresult") == finished }) ?? actions.first,
              let field = step.fields.first(where: { $0.kind == .text && ["requestid", "predictionid", "jobid", "id"].contains($0.workflowKey) })
        else { return nil }
        var values = followUp
        values[field.name] = id
        if let model, let key = step.modelField { values[key.name] = model }
        return (step, values)
    }
}
