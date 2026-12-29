import Foundation

enum DeliveryIntent { case mix, repeatLast, editedCopy }

struct DeliveryPreset: Codable, Equatable {
    var format = "WAV"
    var rate: Double = 48000
    var depth = 24
    var channels = 2
    var scope = 0
    var pattern = "{project} - {scope}"

    static let savedKey = "Studio.Delivery.presets.v1"
    static let lastKey = "Studio.Delivery.last.v1"
    static let folderKey = "Studio.Delivery.folder"
    static func read(_ key: String, from defaults: UserDefaults = .standard) -> [String: Self] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Self].self, from: data)) ?? [:]
    }

    static func write(_ presets: [String: Self], key: String, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(presets) { defaults.set(data, forKey: key) }
    }

    static func clean(_ name: String) -> String {
        let chars = CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)
        let trimmed = name.components(separatedBy: chars).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var stem = trimmed.isEmpty ? "Mix" : String(trimmed.prefix(150))
        while stem.utf8.count > 200 { stem.removeLast() }
        return stem.isEmpty ? "Mix" : stem
    }

    func filename(project: String, track: String, label: String, ext: String) -> String {
        let name = pattern.replacingOccurrences(of: "{project}", with: project)
            .replacingOccurrences(of: "{track}", with: track)
            .replacingOccurrences(of: "{scope}", with: label)
            .replacingOccurrences(of: "{rate}", with: String(Int(rate)))
        return Self.clean(name) + "." + Self.clean(ext.lowercased())
    }

    static func unique(_ name: String, in folder: URL, used: Set<String> = []) -> URL {
        let original = folder.appendingPathComponent(name)
        var candidate = original
        var n = 1
        while used.contains(candidate.lastPathComponent.lowercased())
            || FileManager.default.fileExists(atPath: candidate.path) {
            n += 1
            candidate = folder.appendingPathComponent(original.deletingPathExtension().lastPathComponent + " \(n)")
                .appendingPathExtension(original.pathExtension)
        }
        return candidate
    }

    func problem(formats: [ExportFormatModel], projectRate: Double) -> String? {
        guard let formatInfo = formats.first(where: { $0.formatId == format }) else { return "\(format) encoder is unavailable." }
        guard formatInfo.availableRates(projectRate: projectRate).contains(rate) else {
            return "\(format) does not support this sample rate. Choose another rate."
        }
        guard (1...2).contains(channels), channels <= formatInfo.maxChannels else { return "Choose a supported channel count." }
        if (format == "FLAC" && ![16, 24].contains(depth)) ||
            (["WAV", "AIFF"].contains(format) && ![16, 24, 32].contains(depth)) {
            return "This resolution is unavailable for \(format)."
        }
        return nil
    }

    static func edited(_ track: TrackModel, formats: [ExportFormatModel], projectRate: Double) -> (Self, String?) {
        let source = track.clips?.compactMap(\.sourceName).first ?? track.name
        let ext = (source as NSString).pathExtension.lowercased()
        let codec = formats.first { info in !ext.isEmpty && info.extensions.contains { $0.lowercased() == ext } }
        let original = DeliveryPreset(format: codec?.formatId ?? "WAV", rate: track.sampleRate ?? projectRate,
                                      channels: track.channels ?? 2, scope: 4, pattern: "{track} - Edited")
        if let error = original.problem(formats: formats, projectRate: projectRate) {
            return (DeliveryPreset(rate: projectRate, channels: min(2, max(1, original.channels)),
                                  scope: 4, pattern: original.pattern), error + " Review the WAV settings before saving.")
        }
        return (original, codec == nil && !ext.isEmpty ? "No \(ext.uppercased()) encoder available. Review the WAV settings before saving." : nil)
    }
}
