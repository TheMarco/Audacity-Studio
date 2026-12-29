import SwiftUI
import CAudacityEngine

enum WaveChannel: Int32, CaseIterable {
    case both = -1, left, right
    var title: String {
        switch self { case .both: "Both"; case .left: "Left"; case .right: "Right" }
    }
}
enum RangeSelection {
    static func merge(_ spans: [Range<Double>]) -> [Range<Double>] {
        var merged = [Range<Double>]()
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) where !span.isEmpty {
            if let last = merged.last, span.lowerBound <= last.upperBound {
                merged[merged.count-1] = last.lowerBound..<max(last.upperBound,span.upperBound)
            } else { merged.append(span) }
        }
        return merged
    }
}
@MainActor extension StudioStore {
    var focusedChannel: WaveChannel {
        selectedTrack?.channels == 2 && editorMode == .waveform ? editingChannel : .both
    }
    var waveformSelections: [Range<Double>] {
        let s = snapshot.selection
        guard s.hasTimeRange, !s.hasSpectralRange else { return [] }
        return RangeSelection.merge(collectedRanges + [s.t0..<s.t1])
    }
    func accumulate(_ spans: [Range<Double>]) {
        let all = RangeSelection.merge(spans)
        guard let last = all.last else { return }
        setSelection(t0: last.lowerBound, t1: last.upperBound)
        collectedRanges = Array(all.dropLast())
    }
    func advanceRange(reverse: Bool = false) -> Bool {
        let all = waveformSelections
        guard editorMode == .waveform, all.count > 1 else { return false }
        let i = all.firstIndex { $0.lowerBound == snapshot.selection.t0 } ?? 0
        let next = (i + (reverse ? all.count-1 : 1)) % all.count
        let chosen = all[next]
        setSelection(t0: chosen.lowerBound, t1: chosen.upperBound)
        collectedRanges = all.filter { $0 != chosen }
        centerOnSample(chosen.lowerBound)
        return true
    }
    func previewSelections() {
        guard !telemetry.hasRecordingTake, let track = selectedTrack else { return }
        let values = waveformSelections.map { AUTimeRange(start: $0.lowerBound, end: $0.upperBound) }
        guard !values.isEmpty else { return }
        reportLastErrorIf(au_transport_preview_ranges(track.id,values,Int32(values.count)),
                          successMsg: "Playing \(values.count) selected ranges")
    }
    @discardableResult
    func changeRangeGain(_ gain: Double, ranges: [Range<Double>]) -> Bool {
        guard !telemetry.hasRecordingTake, let track = selectedTrack else { return false }
        let values = RangeSelection.merge(ranges).map { AUTimeRange(start: $0.lowerBound,end: $0.upperBound) }
        guard !values.isEmpty else { return false }
        let ok = au_ranges_gain(track.id,values,Int32(values.count),focusedChannel.rawValue,gain)
        reportLastErrorIf(ok, successMsg: "Edited \(values.count) ranges · \(focusedChannel.title)")
        refreshSnapshot(invalidateWaveforms: true)
        return ok
    }
}
