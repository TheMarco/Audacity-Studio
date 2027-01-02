// SPDX-License-Identifier: GPL-3.0-or-later
// Only built by the Hub's isolated macOS suite test.
import CAudacityEngine
import Foundation
import AVFoundation

@main struct AudioIntakeCheck {
    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: env["NEURAL_HUB_DEV_ROOT"]!)
        let file = root.appendingPathComponent("edited.wav")
        precondition(au_engine_init(CommandLine.arguments[1]))
        defer { au_engine_shutdown() }
        precondition(au_project_new(48_000))
        let receipt = try await AgentFixture.receive(kind: "audio.wav.v1") { name, args in
            try await HubAgent.call(name: name, arguments: args, context: "test-wave", authorized: { true }) { wav in
                // A test receiver stands in for the modal audition decision.
                au_import_file(wav.path, -1, 0)
            }
        }
        precondition(receipt["imported"] as? Bool == true && receipt["path"] == nil)
        precondition(au_master_set_gain_db(-6))
        precondition(au_export_audio(file.path, "WAV", 48_000, 2, false, 0, 0, nil))
        let audio = try AVAudioFile(forReading: file)
        precondition(audio.length > 0 && audio.fileFormat.sampleRate == 48_000)
        print("Verified Audacity agent WAV import, gain edit and decoded export")
    }
}
