// SPDX-License-Identifier: GPL-3.0-or-later
#if canImport(NeuralHub)
import Foundation
import NeuralHub

/// The native receiver owns file paths. Send only reviewed receipts back to the agent.
@MainActor enum HubAgent {
    static let names = Set(NeuralHub.agentTools.compactMap { $0["name"] as? String })

    static func call(name: String, arguments: [String: Any], context: String,
                     authorized: () -> Bool, review: (URL) -> Bool) async throws -> [String: Any] {
        guard names.contains(name), authorized() else { throw CocoaError(.userCancelled) }
        let reply = try await NeuralHub.agentCall(name: name, arguments: arguments, context: context)
        guard authorized() else { throw CocoaError(.userCancelled) }
        guard name == "hub_import_result" else { return reply }
        guard let id = reply["id"] as? String, id == arguments["jobId"] as? String,
              let output = reply["output"] as? [String: Any], output["kind"] as? String == "audio.wav.v1",
              let path = reply["path"] as? String, !path.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let file = URL(fileURLWithPath: path)
        guard file.pathExtension.lowercased() == "wav", review(file) else { throw CocoaError(.userCancelled) }
        return ["ok": true, "id": id, "imported": true, "status": "imported"]
    }
}
#endif
