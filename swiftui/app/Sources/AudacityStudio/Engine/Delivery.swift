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
    private static func load(_ key: String, from defaults: UserDefaults) throws -> [String: Self] {
        guard let stored = defaults.object(forKey: key) else { return [:] }
        guard let data = stored as? Data else { throw CocoaError(.propertyListReadCorrupt) }
        return try JSONDecoder().decode([String: Self].self, from: data)
    }

    static func read(_ key: String, from defaults: UserDefaults = .standard) -> [String: Self] {
        (try? load(key, from: defaults)) ?? [:]
    }

    static func updateNamed(_ name: String, value: Self?, in defaults: UserDefaults = .standard) throws -> [String: Self] {
        // The sheet's list can be stale or empty after a decoding error.
        // Change only the requested entry in a successfully loaded collection.
        var current = try load(savedKey, from: defaults)
        current[name] = value
        defaults.set(try JSONEncoder().encode(current), forKey: savedKey)
        return current
    }

    func rememberLast(in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(["last": self]) { defaults.set(data, forKey: Self.lastKey) }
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
        // Only expand placeholders from the pattern. A track title may
        // contain literal braces, including text such as "{rate}".
        let name = pattern.replacing(#/\{(project|track|scope|rate)\}/#) { match in
            switch match.1 {
            case "project": return project
            case "track": return track
            case "scope": return label
            default: return String(Int(rate))
            }
        }
        return Self.clean(name) + "." + Self.clean(ext.lowercased())
    }

    struct Filenames {
        let folder: URL
        private var used = Set<String>()
        private var lastSuffix = [String: Int]()

        init(in folder: URL) { self.folder = folder }

        mutating func reserve(_ name: String) -> URL {
            let key = name.lowercased()
            let original = folder.appendingPathComponent(name)
            var candidate = original
            // A queue can have thousands of clips with the same title.
            // Skip previous suffixes but still check user names and files on disk.
            var n = lastSuffix[key] ?? 1
            while used.contains(candidate.lastPathComponent.lowercased())
                || FileManager.default.fileExists(atPath: candidate.path) {
                n += 1
                candidate = folder.appendingPathComponent(original.deletingPathExtension().lastPathComponent + " \(n)")
                    .appendingPathExtension(original.pathExtension)
            }
            lastSuffix[key] = n
            used.insert(candidate.lastPathComponent.lowercased())
            return candidate
        }
    }

    static func unique(_ name: String, in folder: URL) -> URL {
        var names = Filenames(in: folder)
        return names.reserve(name)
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
