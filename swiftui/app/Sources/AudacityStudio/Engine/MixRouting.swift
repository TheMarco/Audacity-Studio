import Foundation

struct MixBus: Codable, Identifiable, Equatable {
    struct Room: Codable, Equatable {
        var mix = 1.0
        var decay = 1.5
    }
    var id: Int
    var name: String
    var output = 0
    var gain = 0.0
    var mute = false
    var solo = false
    var room: Room?
}

struct TrackRoute: Codable, Equatable {
    struct Send: Codable, Identifiable, Equatable {
        var id: Int { bus }
        var bus: Int
        var pre = false
        var gain = -12.0
    }
    var output = 0
    var sends: [Send] = []
    var pan: [[Double]] = []
    var trim: [[Double]] = []
    var space: [[Double]] = []

    init() {}

    // Templates and older rendered projects may omit unused automation lanes.
    // Keep their output and sends intact when editing the mixer.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        output = try fields.decode(Int.self, forKey: .output)
        sends = try fields.decodeIfPresent([Send].self, forKey: .sends) ?? []
        pan = try fields.decodeIfPresent([[Double]].self, forKey: .pan) ?? []
        trim = try fields.decodeIfPresent([[Double]].self, forKey: .trim) ?? []
        space = try fields.decodeIfPresent([[Double]].self, forKey: .space) ?? []
    }

    subscript(_ key: MixerParameter) -> [[Double]] {
        get { switch key { case .pan: pan; case .trim: trim; case .space: space } }
        set {
            switch key {
            case .pan: pan = newValue
            case .trim: trim = newValue
            case .space: space = newValue
            }
        }
    }
}

struct MixPlan: Codable, Equatable {
    struct Lane: Codable, Identifiable, Equatable {
        var id: Int64
        var route: TrackRoute
    }
    var buses: [MixBus]
    var tracks: [Lane]

    init(_ snapshot: ProjectSnapshot) {
        let decoder = JSONDecoder()
        buses = (try? decoder.decode([MixBus].self, from: Data((snapshot.buses ?? "").utf8))) ?? []
        tracks = snapshot.tracks.filter(\.isWave).map { t in
            var route = (try? decoder.decode(TrackRoute.self, from: Data((t.route ?? "").utf8))) ?? TrackRoute()
            for key in MixerParameter.allCases {
                route[key] = route[key].filter { $0.count == 2 && $0[0] >= 0 && key.bounds.contains($0[1]) }
            }
            return Lane(id: t.id, route: route)
        }
    }
    var json: String? {
        try? String(decoding: JSONEncoder().encode(self), as: UTF8.self)
    }
    func leadsTo(_ id: Int, _ destination: Int) -> Bool {
        var current = id
        for _ in 0...buses.count {
            if current == destination { return true }
            guard current != 0, let next = buses.first(where: { $0.id == current }) else { return false }
            current = next.output
        }
        return true
    }
    var valid: Bool {
        buses.allSatisfy { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.name.utf16.count <= 80 && !leadsTo($0.output, $0.id) }
    }
    mutating func addBus(room: Bool) {
        guard let id = (1...32).first(where: { n in !buses.contains { $0.id == n } }) else { return }
        buses.append(MixBus(id: id, name: room ? "Room \(id)" : "Bus \(id)", room: room ? .init() : nil))
    }
    mutating func removeBus(_ id: Int) {
        buses.removeAll { $0.id == id }
        for i in buses.indices where buses[i].output == id { buses[i].output = 0 }
        for i in tracks.indices {
            if tracks[i].route.output == id { tracks[i].route.output = 0 }
            tracks[i].route.sends.removeAll { $0.bus == id }
        }
    }
}

enum MixerParameter: Int32, CaseIterable, Identifiable {
    case pan, trim, space
    var id: Int32 { rawValue }
    var name: String {
        switch self { case .pan: "Pan"; case .trim: "Output trim"; case .space: "Room mix" }
    }
    var bounds: ClosedRange<Double> {
        switch self { case .pan: -1...1; case .trim: -36...12; case .space: 0...1 }
    }
    func label(_ value: Double) -> String {
        switch self {
        case .pan:
            return abs(value) < 0.005 ? "Center" : "\(Int((abs(value)*100).rounded())) \(value < 0 ? "L" : "R")"
        case .trim: return String(format: "%+.1f dB", value)
        case .space: return "\(Int((value*100).rounded()))%"
        }
    }
    func value(_ points: [[Double]], at time: Double, fallback: Double) -> Double {
        guard let first = points.first, let last = points.last else { return fallback }
        if time <= first[0] { return first[1] }
        if time >= last[0] { return last[1] }
        var lo = 0, hi = points.count - 1
        while hi - lo > 1 {
            let i = (hi + lo) / 2
            if points[i][0] < time { lo = i } else { hi = i }
        }
        let a = points[lo], b = points[hi]
        return a[1] + (b[1] - a[1]) * (time - a[0]) / max(1e-12, b[0] - a[0])
    }
}

enum AutomationMode: String, CaseIterable { case read = "Read", touch = "Touch", latch = "Latch" }

// Keep the original lane outside a pass, including the interpolation slope
// that applied before the first touch. Coalesce dense controller events.
struct AutomationPass {
    private(set) var samples: [[Double]] = []

    mutating func push(time: Double, value: Double) {
        if let end = samples.last, time <= end[0] {
            samples[samples.count - 1][1] = value
            return
        }
        if samples.count >= 2 {
            let a = samples[samples.count - 2], b = samples[samples.count - 1]
            let line = a[1] + (value - a[1]) * (b[0] - a[0]) / (time - a[0])
            if abs(b[1] - line) < 0.0005 || (samples.count > 2 && time - b[0] < 0.008) {
                samples.removeLast()
            }
        }
        samples.append([time, value])
    }
    func commit(over points: [[Double]], release: Double, parameter: MixerParameter, fallback: Double) -> [[Double]] {
        guard let first = samples.first, let last = samples.last else { return points }
        let enter = max(0, first[0] - 0.005)
        let finish = max(release, last[0])
        let exit = finish + 0.08
        var result = points.filter { $0[0] < enter }
        if enter < first[0] {
            result.append([enter, parameter.value(points, at: enter, fallback: fallback)])
        }
        result += samples
        if finish > last[0] { result.append([finish, last[1]]) }
        result.append([exit, parameter.value(points, at: exit, fallback: fallback)])
        return result + points.filter { $0[0] > exit }
    }
}
