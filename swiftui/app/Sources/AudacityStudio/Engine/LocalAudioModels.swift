import Foundation
import StemKit

struct LocalAudioModel: Identifiable, Decodable, Sendable {
    let id: String
    let title: String
    let engine: String
    let detail: String
    let file: String
    let bytes: Int64
    let sha256: String
    let source: URL

    enum State { case missing, installed, incomplete }

    var isStem: Bool { file.hasSuffix(".safetensors") }
    var directory: URL {
        let fm = FileManager.default
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_MODELS"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        if isStem {
            // Share the existing Demucs cache with Split Stems and its Metal worker.
            return fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("demucs-rs", isDirectory: true)
        }
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Audacity Studio/Models", isDirectory: true)
    }

    var installedBytes: Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    var state: State {
        guard let size = installedBytes else { return .missing }
        return size == bytes ? .installed : .incomplete
    }

    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    static let all: [LocalAudioModel] = {
        var url = Bundle.main.url(forResource: "StudioModels", withExtension: "json")
        #if DEBUG
        if url == nil {
            let root = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
            url = root.appendingPathComponent("desktop/stems/models.json")
        }
        #endif
        guard let url, let data = try? Data(contentsOf: url),
              let models = try? JSONDecoder().decode([LocalAudioModel].self, from: data) else { return [] }
        return models
    }()

    static func named(_ id: String) -> LocalAudioModel? { all.first { $0.id == id } }

    enum Action: String { case install, verify, remove }
    func perform(_ action: Action, progress: @escaping AudioWorker.Progress) async throws {
        let files = try AudioWorker()
        let data = try JSONEncoder().encode(["action": action.rawValue, "model": id])
        try await files.run(data, cache: directory, progress: progress)
    }
}

/// A job owns its scratch files until the worker has exited and the last
/// playback or engine import using those files is finished.
final class AudioWorker: Sendable {
    typealias Progress = @MainActor @Sendable (String, Double) -> Void
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioAudio-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static var executable: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["STUDIO_TEST_AUDIO_WORKER"] {
            return URL(fileURLWithPath: path)
        }
        #endif
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/StudioAudioWorker.app/Contents/MacOS/StudioAudioWorker")
    }

    func audio(_ index: Int, processed: Bool) -> URL {
        let name = processed ? "part-\(index)" : (index == 0 ? "mix" : "mix-\(index)")
        return directory.appendingPathComponent(name + ".f32")
    }

    func run(_ request: Data, cache: URL, progress: @escaping Progress) async throws {
        guard FileManager.default.isExecutableFile(atPath: Self.executable.path) else {
            throw StemFailure("This build is missing the local audio tools. Install the full Studio app.")
        }
        try request.write(to: directory.appendingPathComponent("lab.json"))
        var limits = StemLimits()
        limits.stall = 240
        try await StemProcess.launch(Self.executable, arguments: ["--audio-tools"], directory: directory,
                                     audioCache: cache, limits: limits, progress: progress)
    }
}
