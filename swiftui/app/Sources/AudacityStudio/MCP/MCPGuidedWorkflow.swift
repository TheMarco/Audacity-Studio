import Foundation

enum MCPWorkflowKind: Int, CaseIterable {
    case speech, effects, music, transcribe, isolate, dub, findModel, runModel, workflow, status
}

extension MCPToolSpec {
    // Match complete action names only. A tool such as delete_voice or
    // cancel_prediction must never become a shortcut to another task.
    var workflowKey: String {
        var key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        for prefix in ["elevenlabs", "elevencreative", "replicate", "scenario", "falai"] where key.hasPrefix(prefix) {
            key.removeFirst(prefix.count)
            break
        }
        switch key {
        case "creativegeneratespeech": return "generatespeech"
        case "creativelistvoices": return "listvoices"
        case "creativetranscribeaudio": return "transcribeaudio"
        default: return key
        }
    }
}

struct MCPGuidedWorkflow: Identifiable {
    let kind: MCPWorkflowKind
    let tool: MCPToolSpec
    var id: String { tool.id }

    var title: String {
        switch kind {
        case .speech:
            switch tool.workflowKey {
            case "saytts": return "Mac voices"
            case "voicetts": return "Voice on Mac"
            case "openaitts": return "OpenAI speech"
            case "googletts": return "Google speech"
            case "tts" where tool.name.hasPrefix("elevenlabs"): return "ElevenLabs speech"
            default: return "Voiceover"
            }
        case .effects: return isCreativeFlow ? "Music & effects" : "Sound effects"
        case .music: return "Music"
        case .transcribe: return "Transcription"
        case .isolate: return "Voice isolation"
        case .dub: return "Dubbing"
        case .findModel:
            if tool.workflowKey == "modelslist" { return "List models" }
            return tool.workflowKey == "recommendmodel" ? "Recommend a model" : "Find a model"
        case .runModel: return tool.workflowKey == "submitjob" ? "Queue a job" : "Run a model"
        case .workflow: return "Run a workflow"
        case .status: return tool.workflowKey == "getjobresult" ? "Get job output" : "Check progress"
        }
    }

    var action: String {
        switch kind {
        case .speech: return "Generate speech"
        case .effects: return "Create sound"
        case .music: return "Create music"
        case .transcribe: return "Transcribe audio"
        case .isolate: return "Isolate voice"
        case .dub: return "Dub audio"
        case .findModel, .runModel, .workflow, .status: return title
        }
    }

    var isCreativeFlow: Bool { tool.name == "creative_generate_in_flow" }

    var audioNodes: [String] {
        guard isCreativeFlow, let field = fields.first(where: { $0.name == "node_type" }) else { return [] }
        return ["sfx", "music"].filter { type in field.enumValues.contains { $0 as? String == type } }
    }

    func creativeNode(_ values: [String: String]) -> String? {
        switch tool.name {
        case "creative_generate_speech": return "tts"
        case "creative_transcribe_audio": return "speech-to-text"
        case "creative_generate_in_flow": return values["node_type"] ?? audioNodes.first
        default: return nil
        }
    }

    static func suggestedModel(_ result: [String: Any], node: String) -> String? {
        let rows = SunoClip.payload(result)["node_types"] as? [[String: Any]] ?? []
        return rows.first(where: { $0["type"] as? String == node })?["default_model_id"] as? String
    }

    var fields: [MCPParsedField] { MCPAudioIntelligence.parseFields(for: tool) }
    var modelField: MCPParsedField? {
        fields.first { $0.kind == .text && MCPWorkflowLookup.modelKeys.contains($0.workflowKey) }
    }
    var inputField: MCPParsedField? {
        fields.first { $0.kind == .jsonRaw && !$0.isArray && ["input", "inputs", "parameters", "params", "arguments"].contains($0.workflowKey) }
    }

    var isLocal: Bool { ["saytts", "voicetts"].contains(tool.workflowKey) }
    var isLookup: Bool { kind == .findModel || kind == .status }
}

extension MCPParsedField {
    var workflowKey: String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
}

extension MCPServerConfig {
    var workflowProvider: String {
        if transport == .http {
            switch URL(string: url)?.host?.lowercased() {
            case "api.elevenlabs.io": return "elevenlabs"
            case "mcp.fal.ai": return "fal"
            case "mcp.scenario.com": return "scenario"
            case "mcp.replicate.com": return "replicate"
            default: break
            }
        }
        if transport == .stdio && URL(fileURLWithPath: command).lastPathComponent == "mcp-tts" { return "mcp-tts" }
        return providerHint
    }

    var guidedWorkflows: [MCPGuidedWorkflow] {
        let provider = workflowProvider
        guard !isSuno, enabled else { return [] }
        let models = ["fal", "replicate", "scenario"].contains(provider)
        let voices = ["elevenlabs", "mcp-tts", StudioMacVoices.provider].contains(provider)
        var workflows: [MCPGuidedWorkflow] = []
        for tool in cachedTools where tool.source == nil {
            let kind: MCPWorkflowKind
            switch tool.workflowKey {
            case "texttospeech", "generatespeech", "texttospeechconvert", "createtexttospeech", "synthesizespeech": kind = .speech
            case "saytts", "voicetts", "googletts", "openaitts", "tts", "speak":
                guard voices else { continue }
                kind = .speech
            case "creativegenerateinflow" where provider == "elevenlabs":
                guard let node = MCPAudioIntelligence.parseFields(for: tool).first(where: { $0.name == "node_type" }),
                      let types = node.enumValues as? [String], types.contains("sfx") || types.contains("music") else { continue }
                kind = types.contains("sfx") ? .effects : .music
            case "creativegetflowrunstatus" where provider == "elevenlabs": kind = .status
            case "soundeffects", "texttosoundeffects", "texttosoundeffect", "generatesoundeffect", "generatesoundeffects", "createsoundeffect", "generatesfx": kind = .effects
            case "composemusic", "musiccompose", "generatemusic", "texttomusic", "createmusic": kind = .music
            case "speechtotext", "transcribeaudio", "audiotranscription", "transcribespeech": kind = .transcribe
            case "audioisolation", "isolateaudio", "isolatevoice", "isolatevocals": kind = .isolate
            case "dubaudio", "createdubbing", "dubvideooraudio": kind = .dub
            case "searchmodels", "modelssearch", "modelsearch", "recommendmodel", "listmodels", "modelslist":
                guard models else { continue }
                kind = .findModel
            case "search" where provider == "scenario": kind = .findModel
            case "runmodel", "modelrun", "predictionscreate", "createprediction", "createpredictions", "submitjob", "runprediction", "runamodel":
                guard models else { continue }
                kind = .runModel
            case "workflowrun", "runworkflow":
                guard provider == "scenario" else { continue }
                kind = .workflow
            case "checkjob", "getjobresult", "getprediction", "getpredictions", "predictionsget", "jobget", "getjob":
                guard models else { continue }
                kind = .status
            default: continue
            }
            workflows.append(.init(kind: kind, tool: tool))
        }
        // Keep the server's order within each task, putting local speech first.
        return workflows.sorted {
            if $0.isLocal != $1.isLocal { return $0.isLocal }
            return $0.kind.rawValue < $1.kind.rawValue
        }
    }

    var needsScenarioProject: Bool {
        workflowProvider == "scenario" && oauth?.isSignedIn == true &&
        ["teams_list", "projects_list"].allSatisfy { name in cachedTools.contains { $0.name == name } }
    }

    var voiceLookup: MCPToolSpec? {
        if workflowProvider == "elevenlabs", let voices = cachedTools.first(where: { $0.name == "creative_list_voices" }) {
            return voices
        }
        return cachedTools.first { ["listvoices", "getvoices", "searchvoices", "voiceslist", "listavailablevoices"].contains($0.workflowKey) }
    }
}
