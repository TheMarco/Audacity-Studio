import Foundation
import CAudacityEngine

struct ClipAddress: Hashable {
    let track: Int64
    let clip: Int64
    init(_ t: TrackModel, _ c: ClipModel) { track = t.id; clip = c.id }
}

struct TimelinePart: Identifiable {
    let track: TrackModel
    let clip: ClipModel
    var id: ClipAddress { ClipAddress(track, clip) }
}

enum RippleScope: String, CaseIterable { case track = "This Track", linked = "Linked Tracks", all = "All Tracks" }

enum RippleAction: Int32, CaseIterable {
    // Keep in sync with au_arrange_ranges.
    case remove = 0, split = 1, gap = 2, lift = 3
    var closesGaps: Bool { self == .remove || self == .gap }
    var title: String {
        switch self {
        case .remove: "Remove range and close gap"
        case .gap: "Close gap at playhead"
        case .lift: "Remove and leave space"
        case .split: "Split at boundaries"
        }
    }
    var button: String {
        switch self {
        case .gap: "Close Gap"
        case .remove: "Remove Range"
        case .lift: "Lift Range"
        case .split: "Split"
        }
    }
}

struct TimelineCueImpact: Equatable {
    var shifted = 0
    var removed = 0

    init(_ cues: [LabelModel], start: Double, end: Double) {
        guard end > start, start >= 0 else { return }
        for cue in cues where (cue.cueMode ?? 0) == 0 && cue.t1 > start {
            if cue.cueKind == 3 && cue.t0 >= start && cue.t1 <= end { removed += 1 }
            else { shifted += 1 }
        }
    }
}

extension StudioStore {
    var timelineParts: [TimelinePart] {
        snapshot.tracks.flatMap { track in
            (track.clips ?? []).map { TimelinePart(track: track, clip: $0) }
        }
    }

    // Highlight and edit the same set, including groups reached through
    // Command-clicks. Resolve once for the timeline, not once per clip.
    var linkedClipIDs: Set<ClipAddress> {
        var ids = additionalClips
        var groups = Set<Int64>()
        if let owner = selectedTrack, let primary = selectedClip {
            ids.insert(ClipAddress(owner, primary))
            if let group = primary.groupId, group >= 0 { groups.insert(group) }
        }
        guard !suspendGroups else { return ids }
        if !additionalClips.isEmpty {
            for track in snapshot.tracks {
                for clip in track.clips ?? [] where additionalClips.contains(ClipAddress(track, clip)) {
                    if let group = clip.groupId, group >= 0 { groups.insert(group) }
                }
            }
        }
        if !groups.isEmpty {
            for track in snapshot.tracks {
                for clip in track.clips ?? [] where groups.contains(clip.groupId ?? -1) {
                    ids.insert(ClipAddress(track, clip))
                }
            }
        }
        return ids
    }

    func selectPart(_ track: TrackModel, _ clip: ClipModel, extending: Bool = false) {
        let address = ClipAddress(track, clip)
        if extending, let old = selectedClip, let oldTrack = selectedTrack {
            if additionalClips.remove(address) != nil { return }
            let previous = ClipAddress(oldTrack, old)
            if previous != address { additionalClips.insert(previous) }
        }
        selectOnlyWaveTrack(track.id, keepingAdditionalClips: extending)
        selectedClipId = clip.id
    }

    func selectedParts(_ track: TrackModel, _ clip: ClipModel) -> [TimelinePart] {
        let address = ClipAddress(track, clip)
        let selected = linkedClipIDs
        if selected.contains(address) { return timelineParts.filter { selected.contains($0.id) } }
        // A context menu can target a clip outside the active selection.
        let group = suspendGroups ? -1 : (clip.groupId ?? -1)
        return timelineParts.filter { $0.id == address || (group >= 0 && $0.clip.groupId == group) }
    }

    func selectColumn(_ track: TrackModel, _ clip: ClipModel) {
        selectPart(track, clip)
        additionalClips = Set(timelineParts.filter {
            $0.clip.start < clip.end && $0.clip.end > clip.start && $0.id != ClipAddress(track, clip)
        }.map(\.id))
    }

    func arrange(_ parts: [TimelinePart], _ command: String, by amount: Double = 0) {
        guard !parts.isEmpty, !telemetry.hasRecordingTake else { return }
        let refs = parts.map { AUClipRef(track_id: $0.track.id, clip_id: $0.clip.id) }
        let ok = refs.withUnsafeBufferPointer {
            au_arrange_clips($0.baseAddress, Int32($0.count), command, amount)
        }
        reportLastErrorIf(ok, successMsg: "Updated \(parts.count) clips")
        if ok {
            if command == "group" || command == "ungroup" || command == "split" {
                additionalClips.removeAll()
            }
            refreshSnapshot(invalidateWaveforms: true)
            if command == "duplicate", let first = parts.first {
                let start = first.clip.start + amount
                if let target = snapshot.tracks.first(where: { $0.id == first.track.id }),
                   let copy = target.clips?.first(where: { abs($0.start - start) < 0.51 / max(1, target.sampleRate ?? 48000) }) {
                    selectPart(target, copy)
                }
            }
        }
    }

    func editLinked(_ track: Int64, _ clip: Int64, _ op: String, to value: Double) -> Bool {
        guard let owner = snapshot.tracks.first(where: { $0.id == track }),
              let part = owner.clips?.first(where: { $0.id == clip }) else { return false }
        let parts = selectedParts(owner, part)
        guard parts.count > 1 else { return false }
        switch op {
        case "duplicate":
            let length = (parts.map(\.clip.end).max() ?? 0) - (parts.map(\.clip.start).min() ?? 0)
            arrange(parts, op, by: length)
        case "split": arrange(parts, op, by: value)
        default: arrange(parts, op, by: value - (op == "right" ? part.end : part.start))
        }
        return true
    }

    func rippleTracks(scope: RippleScope, anchor: TrackModel) -> [TrackModel] {
        let tracks = snapshot.tracks.filter(\.isWave)
        if scope == .all { return tracks }
        if scope == .track { return [anchor] }
        var ids = Set(tracks.filter(\.selected).map(\.id)).union(additionalClips.map(\.track))
        ids.insert(anchor.id)
        let groups = Set(timelineParts.filter { ids.contains($0.track.id) }.compactMap { $0.clip.groupId }.filter { $0 >= 0 })
        return tracks.filter { t in
            ids.contains(t.id) || (t.clips ?? []).contains { groups.contains($0.groupId ?? -1) }
        }
    }

    @discardableResult
    func applyRanges(_ ranges: [AUTimeRange], lanes: [Int64], mode: Int32, moveMarkers: Bool) -> Bool {
        guard !telemetry.hasRecordingTake, !lanes.isEmpty, !ranges.isEmpty else { return false }
        let ok = lanes.withUnsafeBufferPointer { ids in
            ranges.withUnsafeBufferPointer {
                au_arrange_ranges(ids.baseAddress, Int32(ids.count), $0.baseAddress, Int32($0.count), mode, moveMarkers)
            }
        }
        reportLastErrorIf(ok, successMsg: "Edited \(ranges.count) ranges on \(lanes.count) tracks · Undo to restore")
        if ok {
            additionalClips.removeAll()
            refreshSnapshot(invalidateWaveforms: true)
        }
        return ok
    }
}
