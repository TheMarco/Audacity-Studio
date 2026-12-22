import Foundation

enum SunoSplit: String, CaseIterable {
    case two, twelve
    var count: Int { self == .two ? 2 : 12 }
    var label: String { self == .two ? "Vocals + instrumental" : "12 individual parts" }
}

struct SunoStem: Equatable {
    let id: String
    let name: String
}

struct SunoTake: Identifiable, Equatable {
    let id: String
    let stems: [SunoStem]

    /// Never mix different takes. Ignore failed parts and deduplicate repeated
    /// audio IDs, including in partial groups.
    static func parse(_ body: [String: Any], mode: SunoSplit) throws -> [SunoTake] {
        let rows = body["stems"] as? [[String: Any]] ?? []
        var takes: [String: [SunoStem]] = [:]
        var seen = Set<String>()
        for item in rows {
            let status = item["status"] as? String ?? "complete"
            guard ["complete", "completed", "ready", "success"].contains(status),
                  let id = item["audio_id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
            let take = item["take"].map { String(describing: $0) } ?? "1"
            let part = ["stem_type", "stem", "type", "part", "name", "label", "instrument"]
                .compactMap { item[$0] as? String }.first(where: { !$0.isEmpty })
            let name = part?.replacingOccurrences(of: "_", with: " ").capitalized
                ?? "Part \((takes[take]?.count ?? 0) + 1)"
            takes[take, default: []].append(SunoStem(id: id, name: name))
        }
        guard !takes.isEmpty, takes.count <= 2, takes.values.allSatisfy({ $0.count <= mode.count }) else {
            throw SunoProblem("Suno didn’t return a usable set of parts. Check this split again.")
        }
        return takes.keys.sorted().map { SunoTake(id: $0, stems: takes[$0] ?? []) }
    }
}

/// State lives with the connected provider, so revisiting a result can resume
/// polling without starting or paying for another separation.
@MainActor @Observable
final class SunoStemSession {
    typealias Call = @MainActor (String, [String: Any]) async throws -> [String: Any]
    typealias Fetch = (URL, URL) async throws -> Void

    private(set) var mode: SunoSplit?
    private(set) var groupID: String?
    private(set) var takes: [SunoTake] = []
    private(set) var busy = false
    private(set) var progress = ""
    private(set) var error: String?
    private(set) var needsCredit = false
    private(set) var imported: Set<String> = []
    var selectedTake = ""
    var format = "mp3"
    var current: SunoTake? { takes.first { $0.id == selectedTake } }
    let key: SunoStemKey
    private var requestID = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?

    init(key: SunoStemKey) { self.key = key }

    func cancel() {
        task?.cancel()
        task = nil
        busy = false
        progress = ""
        needsCredit = false
    }

    func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            self?.busy = false
            self?.progress = ""
            self?.task = nil
        }
    }

    func separate(_ split: SunoSplit, clip: SunoClip, call: Call) async throws {
        guard mode == nil || mode == split else { return }
        mode = split
        if groupID == nil {
            if clip.status == "streaming" {
                progress = "Waiting for the finished song…"
                let finished = try await call("audio-wait", ["id": clip.id, "until": "complete"])
                guard finished["status"] as? String == "complete" else {
                    throw SunoProblem("This song is still finishing. Try again in a moment.")
                }
            }
            progress = "Starting separation…"
            try Task.checkCancellation()
            let created = try await call("audio-stems-create", [
                "id": clip.id, "mode": split.rawValue, "idempotency_key": requestID.uuidString
            ])
            guard let group = (created["id"] ?? created["group_id"]) as? String, !group.isEmpty else {
                throw SunoProblem("Suno didn’t return a split ID. Retry to look up the same request.")
            }
            groupID = group
        }
        guard let groupID else { return }
        progress = "Separating \(split.count) parts in Suno…"
        for attempt in 0..<60 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .seconds(3)) }
            let result = try await call("audio-stems-retrieve", ["id": key.clip, "group_id": groupID])
            switch result["status"] as? String {
            case "pending", "processing", "queued": continue
            case "complete", "partial":
                takes = try SunoTake.parse(result, mode: split)
                selectedTake = takes.max { $0.stems.count < $1.stems.count }?.id ?? ""
                return
            default: throw SunoProblem("Suno couldn’t finish this separation. Check the song in your library.")
            }
        }
        throw SunoProblem("This split is still processing. Check again to resume it.")
    }

    /// The first attempt always omits confirm. A single explicit approval can
    /// unlock the song. Subsequent parts only ever make unconfirmed requests.
    func prepare(_ take: SunoTake, confirmed: Bool, call: Call, fetch: Fetch,
                 insert: ([(name: String, url: URL)]) throws -> Void) async throws {
        let approved = confirmed && needsCredit
        var consent = approved
        needsCredit = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var files: [(name: String, url: URL)] = []
        for (index, stem) in take.stems.enumerated() {
            progress = "\(index + 1) of \(take.stems.count)  ·  \(stem.name)"
            var link: URL?
            for attempt in 0..<6 {
                try Task.checkCancellation()
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                var args: [String: Any] = ["id": stem.id, "format": format]
                if consent { args["confirm"] = true; consent = false }
                let result = try await call("audio-download", args)
                let status = result["status"] as? String
                if status == "processing" { continue }
                if status == "requires_credit" || result["requires_credit"] as? Bool == true {
                    if approved || index > 0 {
                        if attempt < 2 { continue }
                        throw SunoProblem("Suno hasn’t confirmed the unlock yet. Wait a moment and try again.")
                    }
                    needsCredit = true
                    return
                }
                if let url = result["url"] as? String { link = URL(string: url) }
                break
            }
            guard let link, link.scheme == "https", link.host != nil else {
                throw SunoProblem("Suno couldn’t prepare \(stem.name). Retry the import to use this same split.")
            }
            let file = directory.appendingPathComponent("\(index).\(format)")
            try await fetch(link, file)
            files.append((stem.name, file))
        }
        try Task.checkCancellation()
        guard !files.isEmpty else { throw SunoProblem("No ready parts in this take.") }
        try insert(files)
        imported.insert(take.id)
    }

    nonisolated static func fetch(_ link: URL, to destination: URL) async throws {
        let (path, response) = try await URLSession.shared.download(from: link)
        defer { try? FileManager.default.removeItem(at: path) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (128...400_000_000).contains(size), http.mimeType?.hasPrefix("text/") != true else {
            throw SunoProblem("A stem wasn’t available. No tracks were added.")
        }
        try FileManager.default.moveItem(at: path, to: destination)
    }
}
