import AppKit
import AVFoundation
import CAudacityEngine
import StemKit

/// Keep the exact rate as a rational. Repeatedly adding one rounded audio
/// frame would put a 29.97 reference several seconds out by the end of a reel.
enum PictureRate: String, CaseIterable, Codable, Sendable {
    case film24 = "23.976", fps24 = "24", fps25 = "25", ntsc30 = "29.97", drop30 = "29.97 DF", fps30 = "30"
    case fps50 = "50", ntsc60 = "59.94", drop60 = "59.94 DF", fps60 = "60"
    var nominal: Int {
        switch self {
        case .film24,.fps24: return 24
        case .fps25: return 25
        case .fps50: return 50
        case .ntsc60,.drop60,.fps60: return 60
        default: return 30
        }
    }
    var isFractional: Bool {
        switch self {
        case .film24,.ntsc30,.drop30,.ntsc60,.drop60: return true
        default: return false
        }
    }
    var drop: Int { self == .drop30 ? 2 : (self == .drop60 ? 4 : 0) }
    var numerator: Int { nominal * (isFractional ? 1000 : 1) }
    var denominator: Int { isFractional ? 1001 : 1 }
    var fps: Double { Double(numerator)/Double(denominator) }
    static func nearest(_ fps: Double) -> Self {
        allCases.filter { $0.drop == 0 }.min { abs($0.fps-fps) < abs($1.fps-fps) } ?? .fps24
    }
    func frame(_ seconds: Double) -> Int {
        max(0,Int(exactly:(seconds * fps).rounded()) ?? 0)
    }
    func seconds(_ frame: Int) -> Double { Double(frame) * Double(denominator) / Double(numerator) }
    func time(_ frame: Int) -> CMTime {
        CMTime(value: Int64(frame) * Int64(denominator), timescale: Int32(numerator))
    }
    func timecode(_ index: Int) -> String {
        let minute = nominal * 60 - drop
        let ten = 10 * minute + drop
        let n = max(0,index)
        let extra = drop * (9 * (n / ten) + max(0,n % ten-drop) / minute)
        let total = n + extra, sec = total / nominal
        return String(format:"%02d:%02d:%02d%@%02d", sec/3600, sec/60%60, sec%60, drop>0 ? ";" : ":", total%nominal)
    }
    func parse(_ code: String) -> Int? {
        let fields = code.replacingOccurrences(of:";",with:":").split(separator:":",omittingEmptySubsequences:false)
        guard fields.count == 4, fields.allSatisfy({ $0.count <= 2 && !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let h = Int(fields[0]), let m = Int(fields[1]), m<60,
              let s = Int(fields[2]), s<60, let f = Int(fields[3]), f<nominal else { return nil }
        if m % 10 != 0 && s == 0 && f < drop { return nil }
        let minutes = 60*h+m
        return (minutes*60+s)*nominal+f-drop*(minutes-minutes/10)
    }
}

struct PictureGuide: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var rate: PictureRate
    var offset: Int = 0       // SMPTE frame number at timeline zero
    var movieAt: Int = 0      // timeline frame at the start of this movie
    var snap = true

    static func decode(_ text: String?) -> Self? {
        guard let text, !text.isEmpty, let guide = try? JSONDecoder().decode(Self.self,from: Data(text.utf8)),
              !guide.name.isEmpty, guide.name.utf8.count < 2048, (0...22_000_000).contains(guide.offset),
              (-5_184_000...5_184_000).contains(guide.movieAt) else { return nil }
        return guide
    }

    private var key: String { "picture.bookmark." + id.uuidString }
    func link(to url: URL) throws {
        let data = try url.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
        UserDefaults.standard.set(data,forKey:key)
    }
    func resolve() -> URL? {
        var stale = false
        guard let data = UserDefaults.standard.data(forKey:key),
              let url = try? URL(resolvingBookmarkData:data,options:[.withoutUI,.withoutMounting],relativeTo:nil,
                                 bookmarkDataIsStale:&stale), url.isFileURL,
              FileManager.default.isReadableFile(atPath:url.path) else { return nil }
        if stale { try? link(to:url) }
        return url
    }
}

@MainActor extension StudioStore {
    // The linked movie can outlast every cue or precede the first one.
    // Keep its extent out of the project duration used by export and Select All.
    var pictureEnd: Double {
        guard let guide = picture, let film = monitoredPicture, film.id == guide.id else { return 0 }
        return min(86_400, max(0, film.duration + guide.rate.seconds(guide.movieAt)))
    }
    var monitorDuration: Double { max(snapshot.duration, pictureEnd) }

    func savePicture(_ guide: PictureGuide?) throws {
        guard !telemetry.hasRecordingTake else { throw StemFailure("Stop recording before changing the movie.") }
        let text = try guide.map { String(decoding:try JSONEncoder().encode($0),as:UTF8.self) } ?? ""
        guard guide == nil || PictureGuide.decode(text) != nil, au_project_set_picture(text) else {
            throw StemFailure("Couldn’t save these movie settings.")
        }
        refreshSnapshot()
    }
    func pictureTime(_ seconds: Double, bypass: Bool) -> Double {
        guard let guide = picture, guide.snap, !bypass else { return seconds }
        return guide.rate.seconds(guide.rate.frame(seconds))
    }
    func stepPicture(_ delta: Int) {
        guard let guide = picture, !telemetry.hasRecordingTake else { return }
        let n = guide.rate.frame(telemetry.playhead)
        if telemetry.playing { stopTransport() }
        seek(to:guide.rate.seconds(max(0,n+delta)))
    }
}
