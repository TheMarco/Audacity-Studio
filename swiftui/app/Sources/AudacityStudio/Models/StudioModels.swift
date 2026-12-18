import SwiftUI

// ============================================================================
// Apple Pro Studio Design Tokens (Final Cut Pro / Logic Pro / Lightroom)
// Strictly neutral calibrated obsidian grays + specular hairlines + jewel accents
// ============================================================================

enum StudioTheme {
    // Neutral calibrated obsidian luminance hierarchy (zero muddy blue cast)
    static let bgVoid       = Color(white: 0.055) // #0E0E0F deep recessed wells / LCD / meters
    static let bgCanvas     = Color(white: 0.082) // #151517 main timeline backdrop
    static let bgPanel      = Color(white: 0.112) // #1C1C1E sidebar / inspector / mixer shell
    static let bgElevated   = Color(white: 0.145) // #252528 cards / rack slots / active headers
    static let bgHeader     = Color(white: 0.130) // #212124 unified control bar / headers
    static let bgControl    = Color(white: 0.185) // #2F2F33 interactive pill surfaces

    // Apple Pro hairline bevels & dark crevices (replaces heavy gray borders)
    static let border       = Color.black.opacity(0.72)
    static let borderLight  = Color.white.opacity(0.085)
    static let borderSubtle = Color.white.opacity(0.055)
    static let innerHighlight = Color.white.opacity(0.12)

    // Calibrated SF Pro dark-mode typography scale
    static let textPrimary   = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.60)
    static let textMuted     = Color.white.opacity(0.38)

    // Restrained Apple Pro accents (FCP / Logic Pro / Lightroom)
    static let auditionCyan  = Color(red: 0.200, green: 0.720, blue: 0.960) // Logic/FCP Pro Sky-Teal
    static let auditionBlue  = Color(red: 0.039, green: 0.518, blue: 1.000) // macOS Pro System Blue #0A84FF
    static let timecodeGreen = Color(red: 0.340, green: 0.870, blue: 0.760) // Calm studio OLED readout
    static let recordRed     = Color(red: 0.980, green: 0.265, blue: 0.255) // Apple Pro Crimson #FA4441
    static let soloYellow    = Color(red: 0.990, green: 0.785, blue: 0.215) // Logic Pro Solo Gold
    static let muteOrange    = Color(red: 0.980, green: 0.530, blue: 0.175) // Pro Amber Mute
    static let meterGreen    = Color(red: 0.190, green: 0.820, blue: 0.345) // Apple Pro Green #30D158
    static let meterYellow   = Color(red: 0.990, green: 0.810, blue: 0.140)
    static let meterRed      = Color(red: 0.990, green: 0.235, blue: 0.220)

    // Refined muted-jewel track palette (Logic Pro / Final Cut Pro roles)
    static let trackColors: [Color] = [
        Color(red: 0.18, green: 0.72, blue: 0.64), // 0: Studio Jade
        Color(red: 0.22, green: 0.56, blue: 0.95), // 1: Pro Sapphire
        Color(red: 0.90, green: 0.58, blue: 0.20), // 2: Warm Ochre
        Color(red: 0.62, green: 0.44, blue: 0.92), // 3: Amethyst
        Color(red: 0.88, green: 0.36, blue: 0.44), // 4: Rose Quartz
        Color(red: 0.44, green: 0.78, blue: 0.34), // 5: Sage Emerald
        Color(red: 0.84, green: 0.39, blue: 0.66), // 6: Orchid
        Color(red: 0.20, green: 0.68, blue: 0.82), // 7: Glacier Cyan
        Color(red: 0.90, green: 0.47, blue: 0.26), // 8: Terracotta
        Color(red: 0.44, green: 0.52, blue: 0.92)  // 9: Cobalt
    ]

    static func trackColor(_ index: Int) -> Color {
        trackColors[((index % trackColors.count) + trackColors.count) % trackColors.count]
    }
}

// ============================================================================
// Reusable Apple Pro App Controls (Double-Bezel Glass, Hover Buttons, Lightroom Sliders)
// ============================================================================

struct ProIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var activeColor: Color = StudioTheme.auditionBlue
    var size: CGFloat = 26
    var iconSize: CGFloat = 12
    var helpText: String = ""
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .medium))
                .frame(width: size, height: size - 2)
                .foregroundStyle(isActive ? .white : (isHovering ? StudioTheme.textPrimary : StudioTheme.textSecondary))
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            isActive
                                ? activeColor.opacity(0.88)
                                : (isHovering ? Color.white.opacity(0.09) : Color.clear)
                        )
                }
                .overlay {
                    if isActive {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
        .animation(.spring(response: 0.2, dampingFraction: 0.85), value: isActive)
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

/// Lightroom / Final Cut Pro precision horizontal slider with slim track, fine circular thumb,
/// monospaced tabular readout, and double-click to reset to default.
struct LightroomSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var defaultValue: Double = 0.0
    var accent: Color = StudioTheme.auditionBlue
    var valueFormatter: (Double) -> String = { String(format: "%.1f", $0) }
    var compact: Bool = false

    @State private var isHovering = false

    private var norm: CGFloat {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return CGFloat(max(0, min(1, (value - range.lowerBound) / span)))
    }

    private var hasBipolarZero: Bool {
        range.lowerBound < 0 && range.upperBound > 0
    }

    private var zeroNorm: CGFloat {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return CGFloat((0 - range.lowerBound) / span)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            if !title.isEmpty {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: compact ? 9.5 : 11, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(valueFormatter(value))
                        .font(.system(size: compact ? 9.5 : 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isHovering ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                }
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let thumbD: CGFloat = compact ? 10 : 12
                let travel = max(1, w - thumbD)
                let thumbX = travel * norm

                ZStack(alignment: .leading) {
                    // Recessed dark track groove
                    Capsule()
                        .fill(Color.black.opacity(0.65))
                        .frame(height: compact ? 3 : 3.5)
                        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 0.5))

                    // Active fill (bipolar from 0 or unipolar from left)
                    if hasBipolarZero {
                        let lo = min(zeroNorm, norm) * w
                        let hi = max(zeroNorm, norm) * w
                        Capsule()
                            .fill(accent.opacity(0.85))
                            .frame(width: max(2, hi - lo), height: compact ? 3 : 3.5)
                            .offset(x: lo)
                        // Subtle zero-center notch
                        Rectangle()
                            .fill(Color.white.opacity(0.32))
                            .frame(width: 1, height: compact ? 7 : 8)
                            .offset(x: zeroNorm * w)
                    } else {
                        Capsule()
                            .fill(accent.opacity(0.85))
                            .frame(width: max(2, thumbX + thumbD * 0.5), height: compact ? 3 : 3.5)
                    }

                    // Machined circular thumb
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(white: isHovering ? 0.95 : 0.84), Color(white: 0.58)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: thumbD, height: thumbD)
                        .overlay(Circle().stroke(Color.black.opacity(0.65), lineWidth: 0.75))
                        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        .offset(x: thumbX)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            let frac = max(0, min(1, Double((g.location.x - thumbD * 0.5) / travel)))
                            value = range.lowerBound + frac * (range.upperBound - range.lowerBound)
                        }
                )
                .onTapGesture(count: 2) {
                    value = defaultValue
                }
            }
            .frame(height: compact ? 13 : 16)
        }
        .onHover { isHovering = $0 }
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
        case .spectralBox: return "B"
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
    case files      = "Media"
    case effects    = "FX Rack"
    case markers    = "Markers"
    case history    = "History"
    case properties = "Inspector"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .files:      return "folder"
        case .effects:    return "slider.horizontal.3"
        case .markers:    return "bookmark"
        case .history:    return "clock.arrow.circlepath"
        case .properties: return "slider.vertical.3"
        }
    }
}

enum BottomDockTab: String, CaseIterable, Identifiable {
    case mixer    = "Mixer"
    case analysis = "Meters & Scope"
    var id: String { rawValue }
}

enum WorkspacePreset: String, CaseIterable, Identifiable {
    case multitrack = "Multitrack"
    case waveform   = "Spectral Edit"
    case mastering  = "Mastering"
    case podcast    = "Voice / Podcast"
    var id: String { rawValue }
}

enum TimeDisplayFormat: String, CaseIterable, Identifiable {
    case hmsMs   = "Timecode"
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
