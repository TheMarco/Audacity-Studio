import AppKit
import Observation
import UniformTypeIdentifiers
import CAudacityEngine

struct RecentItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: URL
    var project: Bool
    var pinned = false
    var name: String { url.lastPathComponent }
    var folder: String { url.deletingLastPathComponent().path }
}

@MainActor @Observable
final class RecentLibrary {
    private let defaults: UserDefaults
    private static let key = "Studio.LocalRecentMedia"
    private(set) var items: [RecentItem] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: Self.key) }
        }
    }

    init(_ defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode([RecentItem].self, from: data) {
            items = saved.filter { $0.url.isFileURL }
        }
    }

    func remember(_ url: URL, project: Bool) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL
        let record = items.first { $0.url == path } ?? RecentItem(url: path, project: project)
        var ordinary = 0
        items = [record] + items.filter {
            if $0.url == path { return false }
            if $0.pinned || $0.project != project { return true }
            ordinary += 1
            return ordinary < 40
        }
    }

    func pin(_ item: RecentItem) {
        if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].pinned.toggle() }
    }

    @discardableResult
    func relocate(_ item: RecentItem, to url: URL) -> Bool {
        guard url.isFileURL, items.contains(where: { $0.id == item.id }),
              item.project == StudioStore.projectExtensions.contains(url.pathExtension.lowercased()) else { return false }
        var updated = item
        updated.url = url.standardizedFileURL
        updated.pinned = item.pinned || items.contains { $0.url == updated.url && $0.pinned }
        items = [updated] + items.filter { $0.id != item.id && $0.url != updated.url }
        return true
    }

    func clear() { items.removeAll { !$0.pinned } }
    func remove(_ item: RecentItem) { items.removeAll { $0.id == item.id } }

    func matches(_ filter: String, projects: Bool) -> [RecentItem] {
        let matches = items.filter { $0.project == projects && (filter.isEmpty || $0.url.path.localizedStandardContains(filter)) }
        return matches.filter(\.pinned) + matches.filter { !$0.pinned }
    }
}

struct MediaPlacement: Identifiable {
    let id = UUID()
    let files: [URL]
    let at: Double
    let lane: Int64?
    var preview = false
}

extension StudioStore {
    func noteRecent(_ url: URL, project: Bool) {
        recents.remember(url, project: project)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    func browseMedia() {
        let panel = NSOpenPanel()
        panel.title = "Preview and Insert Audio"
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie, .data]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        placement = MediaPlacement(files: panel.urls, at: telemetry.playhead, lane: nil, preview: true)
    }

    func placeMedia(_ urls: [URL], at time: Double, on lane: Int64?, sequence: Bool, from: Double = 0, to: Double = -1) -> String? {
        guard !telemetry.hasRecordingTake, !urls.isEmpty, urls.count <= 256 else {
            return "Stop recording and choose between 1 and 256 audio files."
        }
        let wasEmpty = snapshot.tracks.isEmpty
        let paths = urls.map { $0.path as NSString }
        let names = urls.map { $0.deletingPathExtension().lastPathComponent as NSString }
        let ok = withExtendedLifetime((paths,names)) {
            au_import_audio_set(paths.map(\.utf8String), names.map(\.utf8String), Int32(urls.count), lane ?? -1, time, sequence, from, to)
        }
        guard ok else { return String(cString: au_engine_last_error()) }
        for url in urls {
            noteRecent(url, project: false)
            if !mediaPool.contains(where: { $0.url == url }) { mediaPool.append(MediaPoolItem(url: url)) }
        }
        refreshSnapshot(invalidateWaveforms: true)
        if let id = lane ?? snapshot.tracks.last(where: \.isWave)?.id {
            selectOnlyWaveTrack(id)
            if let clip = selectedTrack?.clips?.first(where: { abs($0.start - time) < 0.0001 }) { selectedClipId = clip.id }
        }
        if wasEmpty { fitSessionToViewport() }
        statusMessage = "Inserted \(urls.count) source\(urls.count == 1 ? "" : "s") at \(formatTime(time))"
        return nil
    }
}
