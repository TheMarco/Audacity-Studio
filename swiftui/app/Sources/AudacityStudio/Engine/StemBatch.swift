import Foundation
import Demucs
import StemKit

extension StemMode {
    /// A direct SwiftPM build can still use Demucs without the bundled tools.
    var catalogModel: LocalAudioModel? {
        guard let model, FileManager.default.isExecutableFile(atPath: AudioWorker.executable.path) else { return nil }
        switch model {
        case .fourStem: return .named("standard")
        case .sixStem: return .named("six")
        case .fineTuned: return .named("fine")
        }
    }

    var weightsReady: Bool {
        if let catalogModel { return catalogModel.state == .installed }
        return model.map(DemucsEngine.isDownloaded) ?? true
    }
}

@Observable
@MainActor
final class StemBatch {
    private(set) var completed = 0
    private(set) var currentTitle = ""
    private(set) var stage = ""
    private(set) var fraction: Double?
    private var downloadID: UUID?
    private var transferredSolos: Set<Int64> = []

    // The main meter covers the queue. A download has its own byte count,
    // and a finished prediction still needs to be inserted into the project.
    private func preparation(_ text: String, _ progress: Double) {
        stage = text
        if progress > 0, progress < 1 {
            stage += " · " + progress.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    func run(_ sources: [StemSource], store: StudioStore, sheetID: UUID, mode: StemMode,
             engine: StemEngine = .automatic, mute: Bool, separator: URL?) async throws {
        guard completed < sources.count else { return }
        let total = Double(sources.count)
        currentTitle = sources[completed].title
        fraction = completed > 0 ? Double(completed) / total : nil
        defer { fraction = Double(completed) / total }
        guard !mode.specialist || separator != nil else {
            throw StemFailure("Choose your local audio-separator executable first.")
        }
        if let item = mode.catalogModel {
            // Verify existing weights once per batch. A damaged file should
            // surface a repair option before the separator starts.
            try await item.perform(item.state == .installed ? .verify : .install) { [weak self] stage, fraction in
                self?.preparation(stage, fraction)
            }
        } else if let model = mode.model, !DemucsEngine.isDownloaded(model) {
            let token = UUID()
            downloadID = token
            defer { downloadID = nil }
            stage = "Downloading Demucs…"
            try await DemucsEngine.download(model) { [weak self] update in
                Task { @MainActor in
                    if self?.downloadID == token { self?.preparation("Downloading Demucs…", update.fraction) }
                }
            }
        }
        // A retry resumes at the first unfinished clip, never reimporting a
        // completed clip. Every successful insertion is one undoable edit.
        for source in sources.dropFirst(completed) {
            try Task.checkCancellation()
            let history = store.snapshot.historyIndex
            func validate() throws {
                try Task.checkCancellation()
                guard case .splitStems(let active) = store.activeSheet, active.id == sheetID,
                      history == store.snapshot.historyIndex, source.matches(store.snapshot),
                      !store.telemetry.hasRecordingTake else {
                    throw StemFailure("The session changed. Reopen Split Stems and try again.")
                }
            }
            try validate()
            currentTitle = source.title
            let base = Double(completed)
            fraction = completed > 0 ? base / total : nil
            stage = "Reading clip…"
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("StudioStems-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let job = try await store.stageStemAudio(source, mode: mode, engine: engine, in: dir)
            try validate()
            if mode.model != nil {
                stage = "Separating with Demucs…"
                let share = mode.specialist ? 0.5 : 0.95
                try await StemProcess.run(StemProcess.helper(), arguments: [dir.path], job: job) { [weak self] progress in
                    self?.fraction = (base + share * progress) / total
                }
            }
            if mode.specialist, let separator {
                try validate()
                stage = mode == .drums ? "Separating the drum kit…" : "Separating with RoFormer…"
                try await SpecialistStems.run(job, executable: separator)
            }
            stage = "Adding tracks…"
            fraction = (base + 0.97) / total
            await Task.yield()
            try validate()
            // Replacing the first clip clears Solo on its source track. Keep
            // that routing for later clips from this track, even after Resume.
            let solo = store.snapshot.tracks.first { $0.id == source.trackID }?.solo == true
            try store.addSeparatedParts(job, to: source, muteSource: mute,
                                        previouslySoloed: transferredSolos.contains(source.trackID),
                                        prefix: sources.count > 1 ? source.title + " · " : "")
            if mute && solo { transferredSolos.insert(source.trackID) }
            completed += 1
        }
        if completed > 1 { store.statusMessage = "Separated \(completed) clips · Undo once per clip" }
    }
}
