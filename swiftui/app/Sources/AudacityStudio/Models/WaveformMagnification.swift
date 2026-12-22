import Foundation
import Accelerate

/// Visual magnification only. Both channels use the same multiplier and the
/// overview, audio samples, playback meters and automation stay at true scale.
enum WaveformMagnification: String, CaseIterable {
    case automatic = "Auto"
    case fit = "Fit"
    case original = "1×"

    var title: String {
        switch self {
        case .automatic: "Auto · Follow time zoom"
        case .fit: "Fit visible waveform"
        case .original: "Actual amplitude · 1×"
        }
    }

    func scale(zoom: Double, left: WaveformSliceResult, right: WaveformSliceResult?,
               visible: Range<Double> = 0..<1) -> Float {
        guard self != .original, zoom.isFinite, self == .fit || zoom > 1 else { return 1 }
        let peak = max(left.magnitude(visible), right?.magnitude(visible) ?? 0)
        guard peak.isFinite, peak > 0 else { return 1 }
        let limit = self == .fit ? 64 : min(64, 1 + 2 * (zoom - 1))
        return max(1, min(Float(limit), 0.9 / peak))
    }

    static func decibelLabel(_ amplitude: Double, scale: Float) -> String {
        guard amplitude != 0 else { return "−∞" }
        return String(Int((20 * log10(abs(amplitude) / Double(scale))).rounded()))
    }
}

private extension WaveformSliceResult {
    func magnitude(_ visible: Range<Double>) -> Float {
        let columns = peaks.count / 3
        guard columns > 0, !visible.isEmpty else { return 0 }
        let lo = Int(floor(max(0, min(1, visible.lowerBound)) * Double(columns)))
        let hi = Int(ceil(max(0, min(1, visible.upperBound)) * Double(columns)))
        guard hi > lo else { return 0 }
        // Scan the existing display buffer, never the source samples. RMS
        // cannot exceed the largest absolute extremum in its column.
        return peaks.withUnsafeBufferPointer { buffer in
            var peak: Float = 0
            if let start = buffer.baseAddress {
                vDSP_maxmgv(start.advanced(by: lo * 3), 1, &peak, vDSP_Length((hi - lo) * 3))
            }
            return peak
        }
    }
}
