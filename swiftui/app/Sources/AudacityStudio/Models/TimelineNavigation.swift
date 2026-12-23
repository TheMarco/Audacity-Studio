import Foundation

/// Positions used by the timeline while the pointer is down. The engine
/// remains the authority on the final placement and the undo step.
extension TrackModel {
    func trimBounds(for clip: ClipModel) -> ClosedRange<Double> {
        var start = max(0, min(clip.seqStart, clip.start))
        var end = max(clip.seqEnd, clip.end)
        for other in clips ?? [] where other.id != clip.id {
            if other.end <= clip.start { start = max(start, other.end) }
            if other.start >= clip.end { end = min(end, other.start) }
        }
        return start...max(start, end)
    }

    func stretchEnd(for clip: ClipModel, delta: Double) -> Double {
        // The engine accepts ratios in (0.05, 20]. Never jump short clips
        // to a fixed minimum duration when the handle first starts moving.
        guard clip.stretchRatio > 0 else { return clip.end }
        let original = clip.duration / clip.stretchRatio
        let sample = 1 / max(1, sampleRate ?? 48_000)
        let minimum = (clip.start + max(sample, original * 0.05)).nextUp
        let next = (clips ?? []).lazy.filter { $0.id != clip.id && $0.start >= clip.end }
            .map(\.start).min() ?? .infinity
        let maximum = min(next, clip.start + original * 20)
        return min(maximum, max(minimum, clip.end + delta))
    }

    /// Find the closest gap that can contain the whole clip. This mirrors
    /// resolveNonOverlappingStart without moving or copying audio during a drag.
    func previewStart(for clip: ClipModel, requested: Double, sameTrack: Bool) -> Double {
        let rate = max(1, sampleRate ?? 48_000)
        let desired = (max(0, requested) * rate).rounded() / rate
        let epsilon = 0.5 / rate
        let others = (clips ?? []).lazy.filter { !sameTrack || $0.id != clip.id }
        guard others.contains(where: { desired < $0.end - epsilon && desired + clip.duration > $0.start + epsilon })
        else { return desired }

        var left = 0.0
        var best: Double?
        for next in others.sorted(by: { $0.start < $1.start }) {
            let right = next.start - clip.duration
            if right + epsilon >= left {
                let candidate = max(left, min(right, desired))
                if abs(candidate - desired) < abs((best ?? .infinity) - desired) {
                    best = candidate
                }
            }
            left = max(left, next.end)
        }
        let final = max(left, desired)
        if let best, abs(best - desired) <= abs(final - desired) { return best }
        return final
    }
}

extension StudioStore {
    /// Track navigation preserves the time selection for editing another lane.
    func navigateTrack(by step: Int) {
        guard !telemetry.hasRecordingTake else { return }
        let tracks = snapshot.tracks.filter(\.isWave)
        guard let current = tracks.firstIndex(where: { $0.id == selectedTrackId }),
              tracks.indices.contains(current + step) else { return }
        let next = tracks[current + step]
        selectOnlyWaveTrack(next.id)
        let time = snapshot.selection.hasTimeRange ? snapshot.selection.t0 : telemetry.playhead
        if let adjacent = next.clips?.first(where: { $0.start <= time && time < $0.end }) {
            selectedClipId = adjacent.id
        }
        revealTrackToken &+= 1
    }

    var orderedClips: [ClipModel] {
        (selectedTrack?.clips ?? []).sorted { $0.start < $1.start }
    }

    func navigateClip(by step: Int) {
        guard let selected = selectedClip else { return }
        let clips = orderedClips
        guard let current = clips.firstIndex(where: { $0.id == selected.id }),
              clips.indices.contains(current + step) else { return }
        revealClip(clips[current + step])
    }

    func revealClip(_ clip: ClipModel) {
        guard !telemetry.hasRecordingTake else { return }
        selectedClipId = clip.id
        setSelection(t0: clip.start, t1: clip.start)
        seek(to: clip.start)
        if editorMode == .multitrack {
            let x = CGFloat(clip.start) * pixelsPerSecond
            if x < multitrackScrollOffset || x > multitrackScrollOffset + lastViewportWidth - 24 {
                requestScroll(toX: max(0, x - 24))
            }
            revealTrackToken &+= 1
        } else {
            let span = waveformViewEndFrac - waveformViewStartFrac
            let fraction = clip.start / max(0.000001, activeTrackDuration)
            if fraction < waveformViewStartFrac || fraction >= waveformViewEndFrac {
                waveformViewStartFrac = max(0, min(1 - span, fraction - span * 0.1))
                waveformViewEndFrac = waveformViewStartFrac + span
            }
        }
    }
}
