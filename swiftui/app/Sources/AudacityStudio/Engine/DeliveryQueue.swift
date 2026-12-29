import Foundation
import CAudacityEngine

struct DeliverySource: Identifiable {
    let id: String
    var label: String
    var track: Int64?
    var start: Double
    var end: Double

    static func sources(in snapshot: ProjectSnapshot) -> [Self] {
        let waves = snapshot.tracks.filter { $0.isWave && !($0.clips ?? []).isEmpty }
        func end(_ tracks: [TrackModel], audibleOnly: Bool = false) -> Double {
            tracks.map { track in
                let clips = track.clips ?? []
                let audible = clips.lazy.filter { $0.muted != true }.map(\.end).max()
                let source = track.frozenUntil ?? audible.map { $0 + (track.extraTail ?? 0) } ?? 0
                let output = track.routedEnd ?? source
                return audibleOnly ? output : max(source, output, clips.map(\.end).max() ?? 0)
            }.max() ?? 0
        }
        let solo = snapshot.tracks.contains { $0.isWave && $0.solo == true }
        let audibleEnd = end(waves.filter { solo ? $0.solo == true : $0.mute != true }, audibleOnly: true)
        let aligned = end(waves)
        var result = audibleEnd > 0 ? [Self(id: "mix", label: "Master", start: 0, end: audibleEnd)] : []
        let sel = snapshot.selection
        if sel.hasTimeRange { result.append(Self(id: "selection", label: "Selection", start: sel.t0, end: sel.t1)) }
        result += waves.map { Self(id: "track-\($0.id)", label: $0.name, track: $0.id, start: 0, end: aligned) }
        // Plain markers are the fallback for projects without typed chapters.
        // Always allow explicit regions. Notes, transcript and repair cues
        // must neither generate files nor shorten the surrounding chapters.
        let labels = snapshot.tracks.flatMap { $0.labels ?? [] }
        let hasChapters = labels.contains { $0.cueKind == 1 && $0.t0 < audibleEnd }
        let markers = labels.filter {
            $0.cueKind == 1 || (($0.cueKind ?? 0) == 0 && (!hasChapters || $0.t1 > $0.t0))
        }.sorted { $0.t0 < $1.t0 }
        var next = 0
        for (i, marker) in markers.enumerated() where marker.t0 < audibleEnd {
            while next < markers.count && (markers[next].t0 <= marker.t0 || (hasChapters && markers[next].cueKind != 1)) {
                next += 1
            }
            let boundary = next < markers.count ? markers[next].t0 : audibleEnd
            let stop = marker.t1 > marker.t0 ? marker.t1 : min(boundary, audibleEnd)
            result.append(Self(id: "chapter-\(i)", label: marker.title.isEmpty ? "Chapter \(i+1)" : marker.title,
                               start: marker.t0, end: stop))
        }
        return result
    }
}

struct DeliveryItem: Identifiable {
    var id = UUID()
    var source: DeliverySource
    var preset: DeliveryPreset
    var url: URL
    var error: String?
    var complete = false

    static func plan(sources: [DeliverySource], presets: [DeliveryPreset], project: String,
                     folder: URL, formats: [ExportFormatModel]) -> [Self] {
        var used = Set<String>()
        return sources.flatMap { source in
            presets.map { preset in
                let ext = formats.first { $0.formatId == preset.format }?.extensions.first ?? preset.format
                let name = preset.filename(project: project, track: source.label, label: source.label, ext: ext)
                let url = DeliveryPreset.unique(name, in: folder, used: used)
                used.insert(url.lastPathComponent.lowercased())
                return Self(source: source, preset: preset, url: url)
            }
        }
    }

    mutating func render() {
        guard !complete else { return }
        error = nil
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(url.pathExtension)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let options = ["WAV","AIFF","FLAC"].contains(preset.format) ? "{\"bitDepth\":\(preset.depth)}" : nil
        let ok: Bool
        if let id = source.track {
            ok = au_export_track(id, temp.path, preset.format, preset.rate, Int32(preset.channels), true,
                                 source.start, source.end, options)
        } else {
            ok = au_export_audio(temp.path, preset.format, preset.rate, Int32(preset.channels), true,
                                 source.start, source.end, options)
        }
        guard ok else { error = String(cString: au_engine_last_error()); return }
        do {
            try FileManager.default.moveItem(at: temp, to: url)
            complete = true
        } catch { self.error = error.localizedDescription }
    }
}
