import Foundation
import CAudacityEngine

struct TakeFolder: Decodable, Equatable {
    let time: Double
    let frames: Int
    let rate: Int
    let passes: Int
    let lead: Int
    let tail: Int
    let fits: Bool
    let detached: Bool?
    let cuts: [[Int]]
    let join: Double

    static func read(_ track: Int64, _ clip: Int64) -> [Self] {
        guard let value = au_take_folders_json(track,clip) else { return [] }
        defer { au_engine_free_string(value) }
        return (try? JSONDecoder().decode([Self].self,from: Data(bytes: value,count: strlen(value)))) ?? []
    }

    // Keep the owner of each boundary. Swiping over the middle of a
    // phrase restores its previous source at the first untouched frame.
    static func choose(_ source: Int, from: Int, until: Int, length: Int, over cuts: [[Int]]) -> [[Int]] {
        let a = max(0, min(from,until)), b = min(length, max(from,until))
        guard a < b else { return cuts }
        var updated = cuts.filter { $0[0] < a || $0[0] > b }
        updated.append([a,source])
        if b < length { updated.append([b,cuts.last { $0[0] <= b }?[1] ?? 0]) }
        return updated.sorted { $0[0] < $1[0] }.reduce(into: []) { result, item in
            if result.last?[1] != item[1] { result.append(item) }
        }
    }

    static func peaks(_ track: Int64, _ clip: Int64, _ folder: Int, _ source: Int) -> [Float] {
        var samples = [Float](repeating: 0,count: 920)
        return au_take_peaks(track,clip,Int32(folder),Int32(source),&samples,920) ? samples : []
    }
}

@MainActor extension StudioStore {
    var punchRange: ClosedRange<Double>? {
        let sel = snapshot.selection
        guard let clip = selectedClip, sel.hasTimeRange, sel.t0 >= clip.start-1e-7, sel.t1 <= clip.end+1e-7 else { return nil }
        return sel.t0...sel.t1
    }

    func startPunch(first: Int, channels: Int, passes: Int, lead: Double, tail: Double) {
        guard let track = selectedTrack, let clip = selectedClip, let r = punchRange, !telemetry.hasRecordingTake,
              (0...31).contains(first), (1...2).contains(channels), (1...16).contains(passes) else { return }
        let spec = AUPunchSpec(track_id: track.id, clip_id: clip.id, from: r.lowerBound, until: r.upperBound,
                               lead: lead, tail: tail, passes: Int32(passes), first_channel: Int32(first), channels: Int32(channels))
        let started = au_transport_punch(spec)
        reportLastErrorIf(started,successMsg: "Recording…")
        if started {
            pendingPunch = (track.id,clip.id,clip.takeFolders ?? 0)
            activeSheet = nil
        }
        refreshSnapshot()
    }

    func finishPunchIfNeeded() {
        guard let take = pendingPunch else { return }
        pendingPunch = nil
        guard let track = snapshot.tracks.first(where: { $0.id == take.track }),
              let clip = track.clips?.first(where: { $0.id == take.clip }),
              (clip.takeFolders ?? 0) > take.folders else {
            if errorMessage == nil { statusMessage = "Punch stopped early · Any partial recording is on a muted track" }
            return
        }
        selectedTrackId = take.track
        selectedClipId = take.clip
        statusMessage = "Recording complete · Original preserved · Choose takes to apply"
        if !hasOpenSheet { activeSheet = .takeEditor }
    }
}
