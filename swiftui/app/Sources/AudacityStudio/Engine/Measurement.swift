import Foundation
import CAudacityEngine

struct AudioMeasurement: Decodable, Sendable {
    struct Channel: Decodable, Sendable {
        var minimum, maximum, peak, rms, dc: Double
        var minAt, maxAt, peakAt, clipped: Int
    }
    var frames, rate, channels: Int
    var format: String
    var stats: [Channel]
    var lufs, truePeak: Double
    var signal: Bool
    var warning: String
    var written: Bool?
    var sourceLufs, gain: Double?

    struct Failure: LocalizedError { var errorDescription: String? }
    static func decode(_ ptr: UnsafeMutablePointer<CChar>?) throws -> Self {
        guard let ptr else { throw Failure(errorDescription: String(cString: au_engine_last_error())) }
        defer { au_engine_free_string(ptr) }
        return try JSONDecoder().decode(Self.self, from: Data(bytes: ptr, count: strlen(ptr)))
    }
    static func file(_ source: URL, copy: URL? = nil, target: Double = -16, ceiling: Double = -1) throws -> Self {
        try decode(au_measure_audio_json(source.path, copy?.path, target, ceiling))
    }
    var channelReport: String {
        var lines = ["Format\t\(format)\tSamples\t\(frames)\tHz\t\(rate)",
                     "Channel\tMinimum\tMinimum at\tMaximum\tMaximum at\tPeak\tPeak at\tRMS\tDC\tClipped samples"]
        for (i, c) in stats.enumerated() {
            lines.append([String(i+1), String(c.minimum), String(c.minAt), String(c.maximum),
                          String(c.maxAt), String(c.peak), String(c.peakAt), String(c.rms),
                          String(c.dc), String(c.clipped)].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor extension StudioStore {
    func measureSelection(track: TrackModel, range: Range<Double>, processed: Bool) throws -> AudioMeasurement {
        guard processed else {
            return try AudioMeasurement.decode(au_track_statistics_json(track.id, range.lowerBound, range.upperBound))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: file) }
        guard au_export_track(track.id, file.path, "WAV", track.sampleRate ?? snapshot.sampleRate, 2, true,
                              range.lowerBound, range.upperBound, "{\"bitDepth\":32}") else {
            throw AudioMeasurement.Failure(errorDescription: String(cString: au_engine_last_error()))
        }
        return try AudioMeasurement.file(file)
    }

    func centerOnSample(_ seconds: Double) {
        seek(to: seconds)
        let duration = max(0.001, activeTrackDuration)
        let span = min(1, max(minimumWaveformSpan, min(waveformViewEndFrac-waveformViewStartFrac, 1.5/duration)))
        waveformViewStartFrac = max(0, min(1-span, seconds/duration-span/2))
        waveformViewEndFrac = waveformViewStartFrac + span
        requestScroll(toX: CGFloat(seconds) * pixelsPerSecond - lastViewportWidth/2)
    }
}

struct LoudnessFile: Identifiable {
    let id = UUID()
    let source: URL
    var copy: URL?
    var report: AudioMeasurement?
    var error: String?
    var message: String {
        if let error { return error }
        if let report { return report.warning.isEmpty ? (report.written == true ? "Verified" : "Measured") : report.warning }
        return "Pending"
    }
    static func csv(_ rows: [Self], target: Double, ceiling: Double) -> String {
        func quote(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        let header = "Source,Copy,Format,Hz,Channels,Target LUFS,Limit dBTP,Source LUFS,Measured LUFS,Measured dBTP,Status"
        let body = rows.map { row in
            let m = row.report
            let fields = [row.source.path, row.copy?.path ?? "", m?.format ?? "",
                          m.map { String($0.rate) } ?? "", m.map { String($0.channels) } ?? "",
                          number(target), number(ceiling), number(m?.sourceLufs ?? m?.lufs),
                          number(m?.lufs), number(m?.truePeak), row.message]
            return fields.map(quote).joined(separator: ",")
        }
        return ([header] + body).joined(separator: "\r\n") + "\r\n"
    }
}
