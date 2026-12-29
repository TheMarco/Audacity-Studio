import AppKit
import CAudacityEngine

enum ClipStep: String, CaseIterable {
    case sample = "1 sample", millisecond = "1 ms", ten = "10 ms", grid = "Grid"
    func seconds(rate: Double, grid: Double) -> Double {
        switch self {
        case .sample: 1 / max(rate, 1)
        case .millisecond: 0.001
        case .ten: 0.01
        case .grid: grid
        }
    }
}

enum ArrangementSheet: Identifiable {
    case rename(TrackModel, ClipModel), position(TrackModel, ClipModel), stereo(TrackModel)
    var id: String {
        switch self {
        case .rename(let t, let c): "rename-\(t.id)-\(c.id)"
        case .position(let t, let c): "position-\(t.id)-\(c.id)"
        case .stereo(let t): "pair-\(t.id)"
        }
    }
}

struct SnapLanding: Equatable {
    let start: Double
    let anchor: Double
    let label: String?
}

extension StudioStore {
    var soloedTracks: [Int64] {
        snapshot.tracks.filter { $0.isWave && $0.solo == true }.map(\.id)
    }

    func setSoloTracks(_ ids: [Int64]) {
        guard !telemetry.hasRecordingTake, Set(ids) != Set(soloedTracks) else { return }
        let ok = ids.withUnsafeBufferPointer { au_track_set_solos($0.baseAddress, Int32($0.count)) }
        reportLastErrorIf(ok, successMsg: ids.isEmpty ? "Cleared all solos" : "Soloed \(ids.count) track(s)")
        if ok { refreshSnapshot() }
    }

    func reorderTrack(_ id: Int64, to index: Int) {
        guard !telemetry.hasRecordingTake, snapshot.tracks.indices.contains(index),
              let old = snapshot.tracks.firstIndex(where: { $0.id == id }), old != index else { return }
        let ok = au_track_move(id, Int32(index))
        reportLastErrorIf(ok, successMsg: "Moved track to row \(index + 1)")
        if ok { refreshSnapshot() }
    }

    func renameClip(_ track: TrackModel, _ clip: ClipModel, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !telemetry.hasRecordingTake, !title.isEmpty, title != clip.name else { return }
        let ok = title.withCString { au_clip_rename(track.id, clip.id, $0) }
        reportLastErrorIf(ok, successMsg: "Renamed clip")
        if ok { refreshSnapshot() }
    }

    func setClipFlags(_ track: TrackModel, _ clip: ClipModel, mute: Bool? = nil, lock: Bool? = nil) {
        guard !telemetry.hasRecordingTake else { return }
        let ok = au_clip_set_flags(track.id, clip.id, mute ?? clip.muted ?? false, lock ?? clip.timeLocked ?? false)
        reportLastErrorIf(ok, successMsg: "Updated clip settings")
        if ok { refreshSnapshot() }
    }

    func setClipColor(_ track: TrackModel, _ clip: ClipModel, to index: Int) {
        guard !telemetry.hasRecordingTake, (-1...9).contains(index) else { return }
        let ok = au_clip_set_color(track.id, clip.id, Int32(index))
        reportLastErrorIf(ok, successMsg: index == -1 ? "Using track color" : "Changed clip color")
        if ok { refreshSnapshot() }
    }

    func pairStereo(left: Int64, right: Int64, keep: Bool) {
        guard left != right, !telemetry.hasRecordingTake else { return }
        let id = au_track_pair_stereo(left, right, keep)
        reportLastErrorIf(id >= 0, successMsg: keep ? "Stereo pair created · originals muted" : "Combined as stereo")
        if id >= 0 {
            refreshSnapshot(invalidateWaveforms: true)
            selectOnlyWaveTrack(id)
        }
    }

    func positionProblem(_ track: TrackModel, _ clip: ClipModel, _ seconds: Double) -> String? {
        if clip.timeLocked == true { return "Unlock the clip to move it." }
        guard seconds.isFinite, seconds >= 0, seconds + clip.duration <= 86400 else {
            return "Enter a start time within the 24-hour timeline."
        }
        if selectedParts(track, clip).count > 1 { return nil }
        let resolved = track.previewStart(for: clip, requested: seconds, sameTrack: true)
        if abs(resolved - seconds) > 0.501 / max(1, track.sampleRate ?? 48_000) {
            return "Another clip occupies this position. Nearest available start is \(String(format: "%.6f", resolved)) s."
        }
        return nil
    }

    func placeClip(_ track: TrackModel, _ clip: ClipModel, at time: Double) {
        guard !telemetry.hasRecordingTake else { return }
        if let error = positionProblem(track, clip, time) {
            errorMessage = error
            return
        }
        if editLinked(track.id, clip.id, "move", to: time) { return }
        let start = track.previewStart(for: clip, requested: time, sameTrack: true)
        selectOnlyWaveTrack(track.id)
        selectedClipId = clip.id
        moveClip(trackId: track.id, clipId: clip.id, newStart: start)
    }

    func nudge(_ track: TrackModel, _ clip: ClipModel, by direction: Int) {
        let delta = nudgeUnit.seconds(rate: track.sampleRate ?? 48_000, grid: snapStepSeconds)
        placeClip(track, clip, at: clip.start + Double(direction) * delta)
    }

    /// Use screen distance for magnetic targets. The grid is a fallback even
    /// when its lines are farther apart than the magnetic capture distance.
    func landing(at raw: Double, moving: ClipModel? = nil, excluding: Int64? = nil,
                 bypass: Bool = false) -> SnapLanding {
        let time = max(0, raw)
        let free = SnapLanding(start: time, anchor: time, label: nil)
        if let guide = picture, guide.snap, !bypass {
            let frame = guide.rate.frame(time)
            let target = guide.rate.seconds(frame)
            return SnapLanding(start: target,anchor: target,label: guide.rate.timecode(frame + guide.offset))
        }
        guard snapEnabled && !bypass else { return free }
        let span = moving?.duration ?? 0
        var best = 7 / max(0.01, Double(pixelsPerSecond))
        var found: SnapLanding?
        func consider(_ cue: Double, _ name: @autoclosure () -> String) {
            let offset = span > 0 && abs(cue - time - span) < abs(cue - time) ? span : 0
            let distance = abs(cue - offset - time)
            if cue >= offset, distance < best {
                best = distance
                found = SnapLanding(start: cue - offset, anchor: cue, label: name())
            }
        }
        if snapToPlayhead { consider(telemetry.playhead, "Playhead") }
        for lane in snapshot.tracks {
            if snapToCues {
                for marker in lane.labels ?? [] {
                    consider(marker.t0, marker.title.isEmpty ? "Marker" : marker.title)
                    if marker.t1 > marker.t0 { consider(marker.t1, "Marker end") }
                }
            }
            if snapToEdges {
                for c in lane.clips ?? [] where c.id != (excluding ?? moving?.id) {
                    consider(c.start, "Clip start")
                    consider(c.end, "Clip end")
                }
            }
        }
        if let found { return found }
        guard snapToGrid, snapStepSeconds > 0.0001 else { return free }
        let start = (time / snapStepSeconds).rounded() * snapStepSeconds
        return SnapLanding(start: start, anchor: start, label: "Grid")
    }
}
