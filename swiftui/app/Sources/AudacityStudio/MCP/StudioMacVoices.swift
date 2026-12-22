import Foundation

/// A small local MCP server shipped inside the app. No StudioStore, UI, audio
/// engine or user preferences are initialized by the stdio entry point.
enum StudioMacVoices {
    static let argument = "--studio-mac-voices-mcp"
    static let provider = "studio-mac-voices"
    static let command = "studio:mac-voices"

    static func serve() {
        while let line = readLine() {
            autoreleasepool {
                guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = message["id"], let method = message["method"] as? String else { return }
                var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
                do {
                    switch method {
                    case "initialize":
                        response["result"] = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]],
                                              "serverInfo": ["name": "Mac Voices", "version": "1.0"]]
                    case "ping": response["result"] = [String: Any]()
                    case "tools/list": response["result"] = ["tools": tools]
                    case "tools/call":
                        let params = message["params"] as? [String: Any] ?? [:]
                        switch params["name"] as? String {
                        case "list_voices":
                            let rows = try voices()
                            response["result"] = ["structuredContent": ["voices": rows],
                                "content": [["type": "text", "text": rows.compactMap { $0["name"] }.joined(separator: ", ")]]]
                        case "say_tts":
                            let data = try speak(params["arguments"] as? [String: Any] ?? [:])
                            response["result"] = ["content": [["type": "audio", "mimeType": "audio/aiff",
                                "title": "Mac voiceover", "data": data.base64EncodedString()]]]
                        default:
                            response["error"] = ["code": -32602, "message": "Unknown Mac Voices tool."]
                        }
                    default: response["error"] = ["code": -32601, "message": "Method not available."]
                    }
                } catch {
                    response["result"] = ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]]
                }
                if var encoded = try? JSONSerialization.data(withJSONObject: response, options: [.withoutEscapingSlashes]) {
                    encoded.append(10)
                    FileHandle.standardOutput.write(encoded)
                }
            }
        }
    }

    static var tools: [[String: Any]] {
        let fields: [String: Any] = [
            "text": ["type": "string", "title": "Script", "maxLength": 3000],
            "voice": ["type": "string", "title": "Voice"],
            "rate": ["type": "integer", "title": "Words per minute", "minimum": 80, "maximum": 360, "default": 175]
        ]
        return [
            ["name": "say_tts", "title": "Create a voiceover", "description": "Make an audio file using a voice on this Mac.",
             "inputSchema": ["type": "object", "required": ["text"], "properties": fields]],
            ["name": "list_voices", "title": "List Mac voices", "inputSchema": ["type": "object", "properties": [:]]]
        ]
    }

    private static func say(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw MCPActionError("Mac speech synthesis failed. Try another installed voice.")
        }
        return output
    }

    static func voices() throws -> [[String: String]] {
        let list = String(decoding: try say(["-v", "?"]), as: UTF8.self)
        return list.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let locale = parts.last else { return nil }
            let name = parts.dropLast().joined(separator: " ")
            let language = Locale.current.localizedString(forIdentifier: String(locale)) ?? String(locale)
            return ["name": name, "voice_id": name, "description": language]
        }
    }

    static func speak(_ arguments: [String: Any]) throws -> Data {
        guard let text = arguments["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= 3000 else { throw MCPActionError("Enter a script of up to 3,000 characters.") }
        let rate = arguments["rate"] as? Int ?? 175
        guard (80...360).contains(rate) else { throw MCPActionError("Choose a rate between 80 and 360 words per minute.") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("script.txt")
        let output = dir.appendingPathComponent("voice.aiff")
        try Data(text.utf8).write(to: input)
        var options = ["-r", String(rate), "-f", input.path, "-o", output.path]
        if let name = arguments["voice"] as? String, !name.isEmpty {
            guard try voices().contains(where: { $0["name"] == name }) else {
                throw MCPActionError("Choose a voice installed on this Mac.")
            }
            options += ["-v", name]
        }
        _ = try say(options)
        let data = try Data(contentsOf: output)
        guard data.count > 128, data.starts(with: "FORM".utf8) else {
            throw MCPActionError("The Mac voice didn’t produce audio. Try another voice.")
        }
        return data
    }
}
