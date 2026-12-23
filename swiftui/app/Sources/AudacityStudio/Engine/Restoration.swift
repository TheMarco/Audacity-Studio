import Foundation

struct ClippingReport: Decodable {
    struct Region: Decodable {
        let t0: Double
        let t1: Double
    }
    let count: Int
    let regions: [Region]
}

/// The restoration panel operates on one named track even in a multitrack selection.
/// A selection in a gap must never be expanded to the whole track.
struct RestorationRange: Equatable {
    let trackID: Int64
    let rate: Double
    let start: Double
    let end: Double
    let isSelection: Bool
    let isBand: Bool
    let hasAudio: Bool
    let generation: Int

    var samples: Double { max(0, (end * rate).rounded() - (start * rate).rounded()) }
    var canProcess: Bool { hasAudio && !isBand && samples >= 1 }
    var canRepair: Bool { canProcess && isSelection && samples <= 128 }

    init?(track: TrackModel?, selection: SelectionModel, projectRate: Double, generation: Int) {
        guard let track, track.isWave, let clips = track.clips,
              let first = clips.map(\.start).min(), let last = clips.map(\.end).max() else { return nil }
        trackID = track.id
        rate = max(1, track.sampleRate ?? projectRate)
        isSelection = selection.hasTimeRange
        isBand = selection.hasSpectralRange
        let lo = selection.hasTimeRange ? max(first, selection.t0) : first
        let hi = selection.hasTimeRange ? min(last, selection.t1) : last
        start = lo
        end = max(lo, hi)
        hasAudio = hi > lo && clips.contains { $0.start < hi && $0.end > lo }
        self.generation = generation
    }
}

enum RestorationEdit {
    case clipFix(threshold: Int, headroom: Int)
    case noiseReduction(amount: Int, sensitivity: Double, smoothing: Int)
    case clickRemoval(threshold: Int, width: Int)
    case repair

    var plugin: String {
        switch self {
        case .clipFix: return "nyquist:clipfix"
        case .noiseReduction: return "builtin:Noise Reduction"
        case .clickRemoval: return "builtin:Click removal"
        case .repair: return "builtin:Repair"
        }
    }

    var parameters: [String: Double] {
        switch self {
        case let .clipFix(threshold, headroom):
            return ["THRESHOLD": Double(threshold), "GAIN": -Double(headroom)]
        case let .noiseReduction(amount, sensitivity, smoothing):
            return ["Noise Gain": Double(amount), "Sensitivity": sensitivity,
                    "Frequency Smoothing Bands": Double(smoothing), "Noise Reduction Choice": 0]
        case let .clickRemoval(threshold, width):
            return ["Threshold": Double(threshold), "Width": Double(width)]
        case .repair: return [:]
        }
    }
}

extension StudioStore {
    var restorationRange: RestorationRange? {
        RestorationRange(track: selectedTrack, selection: snapshot.selection,
                         projectRate: snapshot.sampleRate, generation: waveformCacheGeneration)
    }

    func openRestoration(track: TrackModel, clip: ClipModel) {
        guard !telemetry.hasRecordingTake else { return }
        let sel = snapshot.selection
        let keepSelection = selectedTrack?.id == track.id && sel.hasTimeRange
            && sel.t0 >= clip.start && sel.t1 <= clip.end
        selectOnlyWaveTrack(track.id)
        selectedClipId = clip.id
        if !keepSelection { setSelection(t0: clip.start, t1: clip.end) }
        revealSidebar(.restore)
    }

    @discardableResult
    func restoreAudio(_ edit: RestorationEdit) -> Bool {
        guard !telemetry.hasRecordingTake, let range = restorationRange, range.canProcess else { return false }
        switch edit {
        case .repair where !range.canRepair: return false
        case .clickRemoval where range.samples <= 4096: return false
        case .noiseReduction where !snapshot.hasNoiseProfile: return false
        default: break
        }
        guard let data = try? JSONEncoder().encode(edit.parameters) else { return false }
        errorMessage = nil
        return applyEffectTargeted(pluginId: edit.plugin, trackId: range.trackID, t0: range.start,
                                   t1: range.end, paramsJson: String(decoding: data, as: UTF8.self),
                                   operation: .restoration(edit))
    }

    /// Inspect the defect without narrowing the processing range to a flat peak.
    /// Clip Fix needs the slopes on both sides of it.
    func inspectWaveform(at time: Double, span seconds: Double) {
        switchEditorMode(.waveform)
        let duration = activeTrackDuration
        let span = min(1, max(minimumWaveformSpan, seconds / duration))
        let start = min(1 - span, max(0, time / duration - span / 2))
        waveformViewStartFrac = start
        waveformViewEndFrac = start + span
    }

    func inspectClipping(_ region: ClippingReport.Region) {
        guard !telemetry.hasRecordingTake, let range = restorationRange else { return }
        let middle = (region.t0 + region.t1) / 2
        seek(to: middle)
        inspectWaveform(at: middle, span: max(1024 / range.rate, (region.t1 - region.t0) * 4))
    }
}
