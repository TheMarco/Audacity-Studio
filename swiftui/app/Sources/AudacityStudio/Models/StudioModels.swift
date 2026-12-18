import SwiftUI

// ============================================================================
// Adobe Audition Studio Dark Design Tokens
// ============================================================================

enum StudioTheme {
    static let bgVoid      = Color(red: 0.075, green: 0.082, blue: 0.098) // #131519
    static let bgCanvas    = Color(red: 0.094, green: 0.106, blue: 0.125) // #181B20
    static let bgPanel     = Color(red: 0.118, green: 0.129, blue: 0.153) // #1E2127
    static let bgElevated  = Color(red: 0.145, green: 0.161, blue: 0.188) // #252930
    static let bgHeader    = Color(red: 0.169, green: 0.188, blue: 0.220) // #2B3038
    static let border      = Color(red: 0.215, green: 0.239, blue: 0.282) // #373D48
    static let borderSubtle = Color.white.opacity(0.07)

    static let textPrimary   = Color(red: 0.92, green: 0.94, blue: 0.97)
    static let textSecondary = Color(red: 0.62, green: 0.66, blue: 0.74)
    static let textMuted     = Color(red: 0.43, green: 0.47, blue: 0.55)

    // Audition iconic accents
    static let auditionCyan  = Color(red: 0.149, green: 0.878, blue: 0.722) // #26E0B8
    static let auditionBlue  = Color(red: 0.235, green: 0.635, blue: 0.961) // #3CA2F5
    static let timecodeGreen = Color(red: 0.204, green: 0.961, blue: 0.773) // #34F5C5
    static let recordRed     = Color(red: 0.961, green: 0.255, blue: 0.278) // #F54147
    static let soloYellow    = Color(red: 0.980, green: 0.765, blue: 0.200) // #FAC333
    static let muteOrange    = Color(red: 0.949, green: 0.514, blue: 0.220) // #F28338
    static let meterGreen    = Color(red: 0.180, green: 0.840, blue: 0.450)
    static let meterYellow   = Color(red: 0.970, green: 0.780, blue: 0.190)
    static let meterRed      = Color(red: 0.960, green: 0.240, blue: 0.260)

    static let trackColors: [Color] = [
        Color(red: 0.15, green: 0.85, blue: 0.68), // 0: Audition Mint-Cyan
        Color(red: 0.25, green: 0.64, blue: 0.96), // 1: Studio Azure
        Color(red: 0.96, green: 0.65, blue: 0.18), // 2: Warm Amber
        Color(red: 0.62, green: 0.47, blue: 0.98), // 3: Electric Violet
        Color(red: 0.95, green: 0.39, blue: 0.42), // 4: Coral Rose
        Color(red: 0.53, green: 0.87, blue: 0.30), // 5: Lime Synth
        Color(red: 0.93, green: 0.42, blue: 0.68), // 6: Magenta
        Color(red: 0.20, green: 0.78, blue: 0.86), // 7: Deep Teal
        Color(red: 0.95, green: 0.54, blue: 0.22), // 8: Burnt Orange
        Color(red: 0.44, green: 0.56, blue: 0.98)  // 9: Indigo
    ]

    static func trackColor(_ index: Int) -> Color {
        trackColors[((index % trackColors.count) + trackColors.count) % trackColors.count]
    }
}

// ============================================================================
// Workspace & Editor Modes (Adobe Audition Mental Model)
// ============================================================================

enum EditorMode: String, CaseIterable, Identifiable {
    case multitrack = "Multitrack"
    case waveform   = "Waveform"
    var id: String { rawValue }
}

enum EditTool: String, CaseIterable, Identifiable {
    case move        = "Move / Select"
    case timeSelect  = "Time Selection"
    case razor       = "Razor"
    case razorAll    = "Razor All"
    case slip        = "Slip"
    case envelope    = "Automation"
    case stretch     = "Time Stretch"
    case spectralBox = "Spectral Marquee"

    var id: String { rawValue }

    var shortcut: String {
        switch self {
        case .move:        return "V"
        case .timeSelect:  return "T"
        case .razor:       return "R"
        case .razorAll:    return "⇧R"
        case .slip:        return "Y"
        case .envelope:    return "E"
        case .stretch:     return "S"
        case .spectralBox: return "M"
        }
    }

    var systemImage: String {
        switch self {
        case .move:        return "cursorarrow"
        case .timeSelect:  return "character.cursor.ibeam"
        case .razor:       return "scissors"
        case .razorAll:    return "scissors.badge.ellipsis"
        case .slip:        return "arrow.left.and.right.square"
        case .envelope:    return "point.topleft.down.to.point.bottomright.curvepath"
        case .stretch:     return "arrow.left.and.right.circle"
        case .spectralBox: return "rectangle.dashed"
        }
    }
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case files      = "Files"
    case effects    = "FX Rack"
    case markers    = "Markers"
    case history    = "History"
    case properties = "Props"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .files:      return "folder"
        case .effects:    return "slider.horizontal.3"
        case .markers:    return "bookmark"
        case .history:    return "clock.arrow.circlepath"
        case .properties: return "info.circle"
        }
    }
}

enum BottomDockTab: String, CaseIterable, Identifiable {
    case mixer    = "Mixer"
    case analysis = "Meters & Analysis"
    var id: String { rawValue }
}

enum WorkspacePreset: String, CaseIterable, Identifiable {
    case multitrack = "Default Multitrack"
    case waveform   = "Waveform & Spectral"
    case mastering  = "Mastering & Analysis"
    case podcast    = "Podcast / Voice"
    var id: String { rawValue }
}

enum TimeDisplayFormat: String, CaseIterable, Identifiable {
    case hmsMs   = "HMS + ms"
    case bars    = "Bars : Beats"
    case samples = "Samples"
    var id: String { rawValue }
}

// ============================================================================
// Engine JSON Snapshot Models (1:1 with libAudacityEngine.dylib)
// ============================================================================

struct ProjectSnapshot: Codable {
    var path: String = ""
    var sampleRate: Double = 48000
    var tempo: Double = 120
    var timeSigUpper: Int = 4
    var timeSigLower: Int = 4
    var duration: Double = 0
    var masterGainDb: Float = 0
    var hasNoiseProfile: Bool = false
    var dirty: Bool = false
    var selection: SelectionModel = SelectionModel()
    var masterRack: RealtimeRackModel = RealtimeRackModel()
    var tracks: [TrackModel] = []
    var canUndo: Bool = false
    var canRedo: Bool = false
    var historyIndex: Int = 0
    var history: [HistoryItemModel] = []
}

struct SelectionModel: Codable, Equatable {
    var t0: Double = 0
    var t1: Double = 0
    var f0: Double = -1
    var f1: Double = -1

    var hasTimeRange: Bool { t1 > t0 + 1e-4 }
    var hasSpectralRange: Bool { f0 >= 0 && f1 > f0 }
    var duration: Double { max(0, t1 - t0) }
}

struct RealtimeRackModel: Codable, Equatable {
    var active: Bool = true
    var slots: [RealtimeSlotModel] = []
}

struct RealtimeSlotModel: Codable, Identifiable, Equatable {
    var index: Int
    var pluginId: String
    var name: String
    var active: Bool
    var id: String { "\(index)_\(pluginId)" }
}

struct TrackModel: Codable, Identifiable, Equatable {
    var id: Int64
    var index: Int
    var name: String
    var selected: Bool
    var colorIndex: Int
    var kind: String
    var channels: Int?
    var sampleRate: Double?
    var gainDb: Float?
    var pan: Float?
    var mute: Bool?
    var solo: Bool?
    var rack: RealtimeRackModel?
    var clips: [ClipModel]?
    var labels: [LabelModel]?

    var isWave: Bool { kind == "wave" }
    var isLabel: Bool { kind == "label" }
}

struct ClipModel: Codable, Identifiable, Equatable {
    var id: Int64
    var name: String
    var start: Double
    var end: Double
    var duration: Double
    var seqStart: Double
    var seqEnd: Double
    var trimLeft: Double
    var trimRight: Double
    var stretchRatio: Double
    var centShift: Int
    var colorIndex: Int
    var version: Int64
    var envelope: [EnvelopePointModel]
}

struct EnvelopePointModel: Codable, Identifiable, Equatable {
    var index: Int
    var t: Double
    var val: Double
    var id: Int { index }
}

struct LabelModel: Codable, Identifiable, Equatable {
    var id: Int64
    var t0: Double
    var t1: Double
    var title: String
}

struct HistoryItemModel: Codable, Identifiable, Equatable {
    var index: Int
    var label: String
    var id: Int { index }
}

struct EffectDescriptor: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var vendor: String
    var family: String      // "Audacity", "AudioUnit", "VST3", "Nyquist"
    var category: String
    var effectType: Int     // 1=Generate, 2=Process, 3=Analyze, 4=Tool
    var realtime: Bool
    var supportsSpectral: Bool
    var hasNativeUI: Bool
}

struct EffectParamsResponse: Codable {
    var name: String?
    var description: String?
    var family: String?
    var factoryPresets: [String]?
    var userPresets: [String]?
    var params: [EffectParamDescriptor]?
}

struct EffectParamDescriptor: Codable, Identifiable {
    var key: String
    var label: String?
    var unit: String?
    var type: String        // "bool", "int", "double", "enum", "string"
    var value: AnyCodableValue?
    var `default`: AnyCodableValue?
    var min: Double?
    var max: Double?
    var step: Double?
    var options: [String]?

    var id: String { key }
    var displayName: String { (label?.isEmpty == false ? label! : key) }
}

enum AnyCodableValue: Codable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        self = .string("")
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b):   try c.encode(b)
        case .int(let i):    try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        }
    }

    var doubleValue: Double {
        switch self {
        case .double(let d): return d
        case .int(let i):    return Double(i)
        case .bool(let b):   return b ? 1.0 : 0.0
        case .string(let s): return Double(s) ?? 0.0
        }
    }

    var intValue: Int {
        switch self {
        case .int(let i):    return i
        case .double(let d): return Int(d.rounded())
        case .bool(let b):   return b ? 1 : 0
        case .string(let s): return Int(s) ?? 0
        }
    }

    var boolValue: Bool {
        switch self {
        case .bool(let b):   return b
        case .int(let i):    return i != 0
        case .double(let d): return d != 0
        case .string(let s): return s == "1" || s.lowercased() == "true"
        }
    }

    var stringValue: String {
        switch self {
        case .string(let s): return s
        case .int(let i):    return "\(i)"
        case .double(let d): return String(format: "%.3f", d)
        case .bool(let b):   return b ? "true" : "false"
        }
    }
}

struct ExportFormatModel: Codable, Identifiable, Hashable {
    var formatId: String
    var description: String
    var maxChannels: Int
    var extensions: [String]
    var id: String { "\(formatId)_\(description)" }
}

struct AudioDeviceInfo: Codable, Identifiable, Hashable {
    var index: Int
    var name: String
    var host: String
    var channels: Int
    var id: String { "\(host)_\(index)_\(name)" }
}

struct AudioDevicesResponse: Codable {
    var hosts: [String]
    var outputs: [AudioDeviceInfo]
    var inputs: [AudioDeviceInfo]
}

struct AudioDeviceConfig: Codable {
    var host: String = "Core Audio"
    var playbackDevice: String = ""
    var recordingDevice: String = ""
    var latencyMs: Double = 100
    var latencyCorrectionMs: Double = -130
    var recordChannels: Int = 2
}

struct TransportState: Codable {
    var playing: Bool = false
    var paused: Bool = false
    var recording: Bool = false
    var monitoring: Bool = false
    var playhead: Double = 0
    var loop: Bool = false
    var loopStart: Double = 0
    var loopEnd: Double = 0
    var speed: Double = 1.0
}

struct ChannelMeterReading: Codable {
    var peakL: Float = -120
    var peakR: Float = -120
    var rmsL: Float = -120
    var rmsR: Float = -120
    var clipped: Bool = false
}

struct MeterSnapshot: Codable {
    var master: ChannelMeterReading = ChannelMeterReading()
    var input: ChannelMeterReading = ChannelMeterReading()
    var tracks: [String: ChannelMeterReading] = [:]
}

struct PlotSpectrumData: Codable {
    var sampleRate: Double?
    var fftSize: Int?
    var freqs: [Double]?
    var db: [Double]?
}

struct ContrastResult: Codable {
    var fgRmsDb: Double = -120
    var bgRmsDb: Double = -120
    var diffDb: Double = 0
    var wcagPass: Bool = false
}

struct NyquistPromptResult: Codable {
    var ok: Bool
    var output: String
    var error: String
}

struct MediaPoolItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    var name: String { url.lastPathComponent }
}

struct ActiveEffectSheet: Identifiable {
    let id = UUID()
    let pluginId: String
    let trackId: Int64?     // nil for offline/destructive effect; -1 for master rack; >=0 for track rack
    let slotIndex: Int?     // non-nil when editing a live Realtime Effects Rack slot
}

struct MacroStepModel: Identifiable, Codable {
    var id = UUID()
    var command: String
    var displayName: String
    var paramsJson: String = "{}"
}

// ============================================================================
// Timecode Formatter
// ============================================================================

func formatTimecode(_ seconds: Double, format: TimeDisplayFormat = .hmsMs, tempo: Double = 120.0, sampleRate: Double = 48000.0) -> String {
    let s = max(0, seconds)
    switch format {
    case .hmsMs:
        let hrs = Int(s) / 3600
        let mins = (Int(s) % 3600) / 60
        let secs = Int(s) % 60
        let ms = Int((s - floor(s)) * 1000.0)
        if hrs > 0 {
            return String(format: "%02d:%02d:%02d.%03d", hrs, mins, secs, ms)
        }
        return String(format: "%02d:%02d.%03d", mins, secs, ms)
    case .bars:
        let beatsPerSec = max(20.0, tempo) / 60.0
        let totalBeats = s * beatsPerSec
        let bar = Int(totalBeats / 4.0) + 1
        let beat = Int(totalBeats.truncatingRemainder(dividingBy: 4.0)) + 1
        let tick = Int((totalBeats - floor(totalBeats)) * 960.0)
        return String(format: "%03d:%d:%03d", bar, beat, tick)
    case .samples:
        let smp = Int64((s * sampleRate).rounded())
        return "\(smp) smp"
    }
}
