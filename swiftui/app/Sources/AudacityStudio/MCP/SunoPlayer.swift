import AVFoundation
import Foundation

struct SunoProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct SunoStemKey: Hashable {
    let server: String
    let clip: String
}

/// Audition uses the official embed or stream. Never upgrade a preview to a
/// billable download. A new selection cancels any outstanding load.
@MainActor @Observable
final class SunoPlayer {
    private(set) var key: SunoStemKey?
    private(set) var embeddedJob: String?
    private(set) var loading = false
    private(set) var playing = false
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var error: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var task: Task<Void, Never>?
    private static let session = URLSession(configuration: .ephemeral)

    nonisolated static func streamRequest(_ id: String) throws -> URLRequest {
        guard !id.isEmpty, id.utf8.count <= 255,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let url = URL(string: "https://api.suno.com/v0/audio/\(id)/stream")
        else { throw SunoProblem("This song has no playable ID.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("audio/*", forHTTPHeaderField: "Accept")
        return request
    }

    func showEmbed(_ key: SunoStemKey, job: String) {
        stop()
        self.key = key
        embeddedJob = job
    }

    func start(_ key: SunoStemKey, request: @escaping @MainActor () async throws -> URLRequest) {
        stop()
        self.key = key
        loading = true
        task = Task { [weak self] in
            do {
                let req = try await request()
                try Task.checkCancellation()
                let (file, response) = try await Self.session.download(for: req)
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                guard let self, self.key == key else { return }
                if let http = response as? HTTPURLResponse, [401, 403].contains(http.statusCode) {
                    throw SunoProblem("Suno hasn’t enabled streaming for this clip. Check Recent songs for a playable link.")
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let sound = try? AVAudioPlayer(contentsOf: file), sound.duration > 0 else {
                    throw SunoProblem("Preview unavailable. If the song is still finishing, try Play again shortly.")
                }
                self.player = sound
                self.duration = sound.duration
                self.loading = false
                self.resume()
            } catch {
                guard !Task.isCancelled, self?.key == key else { return }
                self?.loading = false
                self?.error = error.localizedDescription
            }
        }
    }

    func toggle() {
        guard let player else { stop(); return }
        if playing {
            player.pause()
            playing = false
            task?.cancel()
        } else {
            resume()
        }
    }

    private func resume() {
        guard let player, player.play() else {
            error = "Couldn’t start audio playback. Check the Mac’s output device."
            return
        }
        playing = true
        task = Task { [weak self, weak player] in
            while !Task.isCancelled, let player, let self, self.player === player {
                self.position = player.currentTime
                if !player.isPlaying {
                    self.playing = false
                    self.seek(0)
                    return
                }
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
    }

    func seek(_ seconds: Double) {
        position = min(duration, max(0, seconds))
        player?.currentTime = position
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        loading = false
        playing = false
        position = 0
        duration = 0
        embeddedJob = nil
        key = nil
        error = nil
    }
}
