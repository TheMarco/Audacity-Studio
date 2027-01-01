import SwiftUI
import AppKit

enum StudioVersion {
    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.2.0"
}

// ============================================================================
// Safe AppKit Cursor Rect Modifier (Zero NSCursor.push/pop Stack Leaks!)
// ============================================================================

struct CursorRectView: NSViewRepresentable {
    let cursor: NSCursor

    func makeNSView(context: Context) -> CursorTrackingNSView {
        let view = CursorTrackingNSView()
        view.cursor = cursor
        return view
    }

    func updateNSView(_ nsView: CursorTrackingNSView, context: Context) {
        if nsView.cursor !== cursor {
            nsView.cursor = cursor
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }

    final class CursorTrackingNSView: NSView {
        var cursor: NSCursor = .arrow
        override func resetCursorRects() {
            discardCursorRects()
            let rect = visibleRect
            if !rect.isEmpty {
                addCursorRect(rect, cursor: cursor)
            }
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            window?.invalidateCursorRects(for: self)
        }
        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            window?.invalidateCursorRects(for: self)
        }
        override func layout() {
            super.layout()
            window?.invalidateCursorRects(for: self)
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil // Never intercept mouse clicks or drags!
        }
    }
}

extension View {
    func studioCursor(_ cursor: NSCursor) -> some View {
        background(CursorRectView(cursor: cursor))
    }
}

// ============================================================================
// Apple Pro Studio Design Tokens (Final Cut Pro / Logic Pro / Lightroom)
// Strictly neutral calibrated obsidian grays + specular hairlines + jewel accents
// ============================================================================

enum StudioTheme {
    // Neutral calibrated Apple Pro obsidian luminance hierarchy (Final Cut Pro / Logic Pro)
    static let bgVoid       = Color(red: 0.068, green: 0.071, blue: 0.082) // #111215 recessed wells / meter tracks
    static let bgCanvas     = Color(red: 0.082, green: 0.086, blue: 0.098) // #151619 main timeline canvas
    static let bgPanel      = Color(red: 0.114, green: 0.118, blue: 0.133) // #1D1E22 inspector / sidebar / mixer
    static let bgElevated   = Color(red: 0.149, green: 0.153, blue: 0.173) // #26272C active headers / inserts
    static let bgHeader     = Color(red: 0.133, green: 0.137, blue: 0.153) // #222327 toolbar / section headers
    static let bgControl    = Color(red: 0.188, green: 0.196, blue: 0.216) // #303237 interactive pills

    // Crisp Apple Pro 1px dark crevices & hairlines (restrained, flat, no heavy gray boxes)
    static let border       = Color.black.opacity(0.68)
    static let borderLight  = Color.white.opacity(0.085)
    static let borderSubtle = Color.white.opacity(0.055)
    static let innerHighlight = Color.white.opacity(0.11)

    // Calibrated SF Pro dark-mode typography scale
    static let textPrimary   = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.74)
    static let textMuted     = Color.white.opacity(0.57)
    static let controlFont   = Font.system(size: 12, weight: .medium)
    static let captionFont   = Font.system(size: 11, weight: .medium)
    static let titleFont     = Font.system(size: 12, weight: .semibold)
    static let labelFont     = Font.system(size: 11, weight: .semibold)
    static let detailFont    = Font.system(size: 10, weight: .medium)
    static let badgeFont     = Font.system(size: 10, weight: .semibold)
    static let valueFont     = Font.system(size: 11, weight: .medium, design: .monospaced)
    static let scaleFont     = Font.system(size: 10, weight: .medium, design: .monospaced)
    static let actionBlue    = Color(red: 0.06, green: 0.41, blue: 0.83)

    // Restrained Apple Pro accents (FCP / Logic Pro / Lightroom — zero neon glare)
    static let auditionCyan  = Color(red: 0.325, green: 0.620, blue: 0.612) // #539E9C calm studio waveform teal
    static let auditionBlue  = Color(red: 0.039, green: 0.518, blue: 1.000) // #0A84FF macOS Pro Accent Blue
    static let timecodeGreen = Color(red: 0.480, green: 0.855, blue: 0.770) // Calm studio OLED readout
    static let recordRed     = Color(red: 0.960, green: 0.275, blue: 0.265) // #F54644 Apple Pro Crimson
    static let soloYellow    = Color(red: 0.965, green: 0.765, blue: 0.220) // Logic Pro Solo Gold
    static let muteOrange    = Color(red: 0.955, green: 0.545, blue: 0.195) // Pro Amber Mute
    static let meterGreen    = Color(red: 0.188, green: 0.800, blue: 0.365) // Calibrated IEC Green (< -12 dB)
    static let meterYellow   = Color(red: 0.965, green: 0.790, blue: 0.175) // Calibrated IEC Yellow (-12..-3 dB)
    static let meterRed      = Color(red: 0.965, green: 0.255, blue: 0.240) // Calibrated IEC Red (> -3 dB)

    // Refined muted-jewel track palette (Logic Pro / Final Cut Pro roles)
    static let trackColorNames = ["Teal", "Sapphire", "Ochre", "Amethyst", "Rose", "Sage", "Orchid", "Cyan", "Terracotta", "Cobalt"]
    static let trackColors: [Color] = [
        Color(red: 0.325, green: 0.620, blue: 0.612), // 0: Studio Teal (#539E9C)
        Color(red: 0.285, green: 0.545, blue: 0.845), // 1: Pro Sapphire
        Color(red: 0.815, green: 0.560, blue: 0.265), // 2: Warm Ochre
        Color(red: 0.575, green: 0.450, blue: 0.825), // 3: Amethyst
        Color(red: 0.810, green: 0.395, blue: 0.460), // 4: Rose Quartz
        Color(red: 0.425, green: 0.715, blue: 0.380), // 5: Sage Emerald
        Color(red: 0.765, green: 0.435, blue: 0.655), // 6: Orchid
        Color(red: 0.285, green: 0.635, blue: 0.745), // 7: Glacier Cyan
        Color(red: 0.830, green: 0.480, blue: 0.310), // 8: Terracotta
        Color(red: 0.455, green: 0.525, blue: 0.835)  // 9: Cobalt
    ]

    static func trackColor(_ index: Int) -> Color {
        trackColors[((index % trackColors.count) + trackColors.count) % trackColors.count]
    }
}

// ============================================================================
// Single Calibrated IEC / Logic Pro Meter & Fader Scale Transform
// Guarantees 100% alignment between meter fill, RMS bar, peak hold, and dB labels!
// ============================================================================

enum CalibratedMeterScale {
    /// Piecewise-linear IEC-style audio meter curve (-60 dB .. 0 dB):
    /// Gives generous visual resolution in the working -24..0 dB studio range!
    static func dbToNorm(_ db: Float) -> CGFloat {
        if db <= -60.0 { return 0.0 }
        if db >= 0.0   { return 1.0 }
        // Knot points (dB -> normalized 0..1 from bottom):
        //   0 dB -> 1.00
        //  -3 dB -> 0.92
        //  -6 dB -> 0.84
        // -12 dB -> 0.68
        // -18 dB -> 0.54
        // -24 dB -> 0.42
        // -36 dB -> 0.24
        // -48 dB -> 0.10
        // -60 dB -> 0.00
        let knots: [(Float, CGFloat)] = [
            (-60, 0.00), (-48, 0.10), (-36, 0.24), (-24, 0.42),
            (-18, 0.54), (-12, 0.68), ( -6, 0.84), ( -3, 0.92), (0, 1.00)
        ]
        for i in 0..<(knots.count - 1) {
            let (d0, y0) = knots[i]
            let (d1, y1) = knots[i + 1]
            if db >= d0 && db <= d1 {
                let t = CGFloat((db - d0) / (d1 - d0))
                return y0 + t * (y1 - y0)
            }
        }
        return 0.0
    }

    static let tickMarks: [(db: Float, label: String)] = [
        (0, "0"), (-6, "-6"), (-12, "-12"), (-24, "-24"), (-48, "-48")
    ]
}

enum FollowMode: String, CaseIterable, Identifiable, Codable {
    case off    = "Off"
    case page   = "Page"
    case smooth = "Smooth"
    var id: String { rawValue }
}

// ============================================================================
// Reusable Apple Pro App Controls (Double-Bezel Glass, Hover Buttons, Lightroom Sliders)
// ============================================================================

struct ProIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var activeColor: Color = StudioTheme.auditionBlue
    var inactiveColor: Color? = nil
    var size: CGFloat = 26
    var iconSize: CGFloat = 12
    var helpText: String = ""
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .medium))
                .frame(width: size, height: size - 2)
                .foregroundStyle(isActive ? .white : (inactiveColor ?? (isHovering ? StudioTheme.textPrimary : StudioTheme.textSecondary)))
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
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .help(helpText)
        .accessibilityLabel(helpText.isEmpty ? systemName : helpText)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isActive)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isHovering)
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
    var adjustmentName: String? = nil
    var step: Double? = nil
    var jumpOnClick: Bool = false
    var onEditingEnd: (() -> Void)? = nil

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
                        .font(compact ? StudioTheme.captionFont : StudioTheme.controlFont)
                        .foregroundStyle(StudioTheme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(valueFormatter(value))
                        .font(compact ? StudioTheme.scaleFont : StudioTheme.valueFont)
                        .monospacedDigit()
                        .foregroundStyle(isHovering ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                }
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let thumbD: CGFloat = compact ? 10 : 12
                let travel = max(1, w - thumbD)
                let thumbX = travel * norm
                let thumbCenterX = thumbD * 0.5 + thumbX
                let zeroCenterX = thumbD * 0.5 + travel * zeroNorm

                let track = ZStack(alignment: .leading) {
                    // Recessed dark track groove
                    Capsule()
                        .fill(Color.black.opacity(0.65))
                        .frame(height: compact ? 3 : 3.5)
                        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 0.5))

                    // Active fill (bipolar from 0 or unipolar from left — aligned to thumb center!)
                    if hasBipolarZero {
                        let lo = min(zeroCenterX, thumbCenterX)
                        let hi = max(zeroCenterX, thumbCenterX)
                        Capsule()
                            .fill(accent.opacity(0.85))
                            .frame(width: max(2, hi - lo), height: compact ? 3 : 3.5)
                            .offset(x: lo)
                        // Subtle zero-center notch
                        Rectangle()
                            .fill(Color.white.opacity(0.32))
                            .frame(width: 1, height: compact ? 7 : 8)
                            .offset(x: zeroCenterX - 0.5)
                    } else {
                        Capsule()
                            .fill(accent.opacity(0.85))
                            .frame(width: max(2, thumbCenterX), height: compact ? 3 : 3.5)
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
                let reset = TapGesture(count: 2).onEnded {
                    value = defaultValue
                    onEditingEnd?()
                }
                let drag = DragGesture(minimumDistance: jumpOnClick ? 0 : 2)
                    .onChanged { g in
                        let frac = max(0, min(1, Double((g.location.x - thumbD * 0.5) / travel)))
                        value = range.lowerBound + frac * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in onEditingEnd?() }
                if jumpOnClick {
                    // Let mouse-down update the value while the reset recognizer
                    // is still waiting to see whether a second click follows.
                    track.gesture(drag.simultaneously(with: reset))
                } else {
                    track.gesture(reset).gesture(drag)
                }
            }
            .frame(height: jumpOnClick ? 22 : (compact ? 14 : 16))
        }
        .onHover { isHovering = $0 }
        .modifier(StudioAdjustment(
            name: adjustmentName ?? title, display: valueFormatter(value), value: value, range: range,
            step: step ?? (range.upperBound - range.lowerBound) / 100, reset: defaultValue
        ) { newValue in
            value = newValue
            onEditingEnd?()
        })
    }
}

// ============================================================================
// Workspace & Editor Modes (Adobe Audition Mental Model)
// ============================================================================

enum EditorMode: String, CaseIterable, Identifiable, Codable {
    case multitrack = "Multitrack"
    case waveform   = "Waveform"
    var id: String { rawValue }
}

enum SnapDivision: Int, CaseIterable, Codable {
    case half = 2, quarter = 4, eighth = 8, sixteenth = 16, thirtySecond = 32

    var label: String { "1/\(rawValue)" }
    var quarterNotes: Double { 4.0 / Double(rawValue) }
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

enum SidebarTab: String, CaseIterable, Identifiable, Codable {
    case files      = "Media"
    case effects    = "FX Rack"
    case restore    = "Restore"
    case markers    = "Markers"
    case history    = "History"
    case properties = "Inspector"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .files:      return "folder"
        case .effects:    return "slider.horizontal.3"
        case .restore:    return "bandage"
        case .markers:    return "bookmark"
        case .history:    return "clock.arrow.circlepath"
        case .properties: return "slider.vertical.3"
        }
    }
}

enum BottomDockTab: String, CaseIterable, Identifiable, Codable {
    case mixer    = "Mixer"
    case analysis = "Meters & Scope"
    case picture = "Picture"
    var id: String { rawValue }
}

enum WorkspacePreset: String, CaseIterable, Identifiable, Codable {
    case multitrack = "Multitrack"
    case waveform   = "Spectral Edit"
    case mastering  = "Mastering"
    case podcast    = "Voice / Podcast"
    var id: String { rawValue }
}

enum TimeDisplayFormat: String, CaseIterable, Identifiable, Codable {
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
    var buses: String?
    var picture: String?
    var hasNoiseProfile: Bool = false
    var dirty: Bool = false
    var selection: SelectionModel = SelectionModel()
    var masterRack: RealtimeRackModel = RealtimeRackModel()
    var tracks: [TrackModel] = []
    var canUndo: Bool = false
    var canRedo: Bool = false
    var historyIndex: Int = 0
    var history: [HistoryItemModel] = []

    var projectName: String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Untitled Session" }
        return URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
    }
}

struct SelectionModel: Codable, Equatable {
    var t0: Double = 0
    var t1: Double = 0
    var f0: Double = -1
    var f1: Double = -1

    // A nonempty selection must never fall through to a whole-clip action.
    var hasTimeRange: Bool { t1 > t0 }
    var hasSpectralRange: Bool { f0 >= 0 && f1 > f0 }
    var duration: Double { max(0, t1 - t0) }

    /// A horizontal stroke still selects a narrow band. Equal bounds would
    /// otherwise be treated as a full-band time selection by the engine.
    static func spectralBounds(_ a: Double, _ b: Double, height: CGFloat) -> ClosedRange<Double> {
        let lo = max(0, min(1, min(a, b)))
        let hi = max(0, min(1, max(a, b)))
        let minimum = min(1, 2 / max(1, Double(height)))
        if hi - lo >= minimum { return lo...hi }
        let start = max(0, min(1 - minimum, (lo + hi - minimum) / 2))
        return start...min(1, start + minimum)
    }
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
    var duckSettings: String? = nil
    var voiceKey: String? = nil
    var route: String? = nil
    var frozenUntil: Double? = nil
    var extraTail: Double? = nil
    var routedEnd: Double? = nil
    var pan: Float?
    var mute: Bool?
    var solo: Bool?
    var rack: RealtimeRackModel?
    var clips: [ClipModel]?
    var labels: [LabelModel]?

    var isWave: Bool { kind == "wave" }
    var isLabel: Bool { kind == "label" }

    // Matches AudioIoCallback::SequenceShouldBeSilent and FindExportWaveTracks.
    // Solo overrides the stored track mute. Individual clip mutes still apply.
    func passesMuteAndSolo(anySolo: Bool) -> Bool {
        anySolo ? solo == true : mute != true
    }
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
    var inheritsTrackColor: Bool? = nil
    var sourceName: String? = nil
    var transitionShape: Int? = nil
    var muted: Bool? = nil
    var timeLocked: Bool? = nil
    var loopCell: Bool? = nil
    var clipRack: String? = nil
    var takeFolders: Int? = nil
    var groupId: Int64? = nil
    var version: Int64
    var envelope: [EnvelopePointModel]
    var envelopeStartGain: Double?
    var envelopeEndGain: Double?
    var envelopeExponential: Bool?

    var visibleEnvelope: ArraySlice<EnvelopePointModel> {
        let first = envelope.firstIndex { $0.t >= start } ?? envelope.endIndex
        return envelope[first...].prefix { $0.t <= end }
    }

    func envelopeDragTime(_ point: EnvelopePointModel, to time: Double, rate: Double) -> Double {
        let gap = 1 / max(1, rate)
        let i = point.index
        var lo = start
        var hi = end
        if i > 0 { lo = max(lo, envelope[i - 1].t + gap) }
        if i + 1 < envelope.count { hi = min(hi, envelope[i + 1].t - gap) }
        return min(max(hi, point.t), max(min(lo, point.t), time))
    }
}

struct EnvelopePointModel: Codable, Identifiable, Equatable {
    var index: Int
    var t: Double
    var val: Double
    var id: Int { index }
}

struct LabelModel: Codable, Identifiable, Equatable {
    static let kinds = ["Marker", "Chapter", "Note", "Speech", "Repair"]
    var cueKind: Int?
    var cueMode: Int?
    var kind: String {
        let i = cueKind ?? 0
        return Self.kinds.indices.contains(i) ? Self.kinds[i] : Self.kinds[0]
    }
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
    var numericText: Bool?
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
    var sampleRates: [Double]?
    var id: String { "\(formatId)_\(description)" }

    func availableRates(projectRate: Double) -> [Double] {
        if let rates = sampleRates, !rates.isEmpty { return rates.sorted() }
        return Array(Set([8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100,
                          48000, 88200, 96000, 176400, 192000, projectRate])).sorted()
    }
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
    var automaticLatencyCompensation: Bool = true
    var recordChannels: Int = 2
    // Commit these preferences in the same write as the device selection.
    var recordOverdub: Bool?
    var recordNewTrack: Bool?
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

struct ChannelMeterReading: Codable, Equatable {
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
    var valid: Bool = false
    var fgRmsDb: Double = -120
    var bgRmsDb: Double = -120
    var diffDb: Double = 0
    var wcagPass: Bool = false
}

enum LoudnessTargetPreset: String, CaseIterable, Identifiable, Codable {
    case youtubeSpotify = "Streaming (-14 LUFS)"
    case applePodcasts  = "Apple / Podcasts (-16 LUFS)"
    case ebuR128        = "EBU R128 Broadcast (-23 LUFS)"
    case atscA85        = "ATSC A/85 TV (-24 LUFS)"
    case clubMaster     = "Loud Master (-9 LUFS)"

    var id: String { rawValue }
    var shortLabel: String {
        switch self {
        case .youtubeSpotify: return "Streaming -14"
        case .applePodcasts:  return "Apple -16"
        case .ebuR128:        return "EBU -23"
        case .atscA85:        return "ATSC -24"
        case .clubMaster:     return "Master -9"
        }
    }
    var targetLufs: Double {
        switch self {
        case .youtubeSpotify: return -14.0
        case .applePodcasts:  return -16.0
        case .ebuR128:        return -23.0
        case .atscA85:        return -24.0
        case .clubMaster:     return -9.0
        }
    }
    var maxTruePeakDbtp: Double {
        switch self {
        case .atscA85:    return -2.0
        case .clubMaster: return -0.5
        default:          return -1.0
        }
    }
}

struct LoudnessComplianceModel: Codable {
    var spotifyYoutubePass: Bool = false
    var applePodcastsPass: Bool = false
    var ebuR128Pass: Bool = false
    var atscA85Pass: Bool = false
}

struct LoudnessAnalysisResult: Codable {
    var hasSignal: Bool = false
    var sampleRate: Double = 48000
    var startSec: Double = 0
    var endSec: Double = 0
    var durationSec: Double = 0
    var trackCount: Int = 0
    var integratedLufs: Double = -70
    var shortTermMaxLufs: Double = -70
    var momentaryMaxLufs: Double = -70
    var loudnessRangeLu: Double = 0
    var truePeakL: Double = -120
    var truePeakR: Double = -120
    var truePeakMaxDbtp: Double = -120
    var samplePeakMaxDbfs: Double = -120
    var compliance: LoudnessComplianceModel = LoudnessComplianceModel()
}

struct AIProvenanceEntry: Identifiable, Codable {
    var id: String = UUID().uuidString
    var timestampMs: Int64
    var actor: String       // "mcp-generator" | "external-agent" | "loudness-engine" | "human"
    var serverOrAgent: String
    var action: String
    var detail: String
    var trackName: String? = nil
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

struct ActiveEffectSheet: Identifiable, Equatable {
    let id = UUID()
    let pluginId: String
    let trackId: Int64?     // nil for offline/destructive effect; -1 for master rack; >=0 for track rack
    let slotIndex: Int?     // non-nil when editing a live Realtime Effects Rack slot
}

/// Unified single modal sheet state — guarantees two sheets can NEVER stack or strand `hasOpenSheet = true`!
enum ActiveStudioSheet: Identifiable {
    case effect(ActiveEffectSheet)
    case splitStems(StemSource)
    case audioTools(AudioToolTarget)
    case audioModels
    case nyquistPrompt
    case plotSpectrum
    case contrast
    case loudness
    case mcpStudio
    case agentHub
    case deliveryQueue
    case matchFiles
    case selectionStatistics
    case commands
    case transition(JoinPoint)
    case pasteSpecial
    case documents
    case speechReview
    case ducking
    case syncWaveforms
    case clipLoop
    case repairReview
    case spectralBrush
    case fitBed
    case clipInserts
    case freezeTrack
    case mixDesk
    case writeAutomation
    case recordingInputs
    case metronome
    case punchRecording
    case takeEditor
    case exportAudio
    case importRaw
    case metadata
    case macros
    case preferences
    case workspace(WorkspaceAction)

    var id: String {
        switch self {
        case .effect(let s): return "effect_\(s.id.uuidString)"
        case .splitStems(let source): return "stems_\(source.id.uuidString)"
        case .audioTools(let target): return "audioTools_\(target.id.uuidString)"
        case .audioModels: return "audioModels"
        case .nyquistPrompt: return "nyquistPrompt"
        case .plotSpectrum:  return "plotSpectrum"
        case .contrast:      return "contrast"
        case .loudness:      return "loudness"
        case .mcpStudio:     return "mcpStudio"
        case .agentHub:      return "agentHub"
        case .deliveryQueue: return "deliveryQueue"
        case .matchFiles: return "matchFiles"
        case .selectionStatistics: return "selectionStatistics"
        case .commands: return "commands"
        case .transition(let point): return "transition_\(point.id)"
        case .pasteSpecial: return "pasteSpecial"
        case .documents: return "documents"
        case .speechReview: return "speechReview"
        case .ducking: return "ducking"
        case .syncWaveforms: return "syncWaveforms"
        case .clipLoop: return "clipLoop"
        case .repairReview: return "repairReview"
        case .spectralBrush: return "spectralBrush"
        case .fitBed: return "fitBed"
        case .clipInserts: return "clipInserts"
        case .freezeTrack: return "freezeTrack"
        case .mixDesk: return "mixDesk"
        case .writeAutomation: return "writeAutomation"
        case .recordingInputs: return "recordingInputs"
        case .metronome: return "metronome"
        case .punchRecording: return "punchRecording"
        case .takeEditor: return "takeEditor"
        case .exportAudio:   return "exportAudio"
        case .importRaw:     return "importRaw"
        case .metadata:      return "metadata"
        case .macros:        return "macros"
        case .preferences:   return "preferences"
        case .workspace(let action): return "workspace_\(action.rawValue)"
        }
    }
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

func formatTimecode(
    _ seconds: Double,
    format: TimeDisplayFormat = .hmsMs,
    tempo: Double = 120.0,
    sampleRate: Double = 48000.0,
    timeSigUpper: Int = 4,
    timeSigLower: Int = 4,
    duration: Bool = false
) -> String {
    let s = max(0, seconds)
    switch format {
    case .hmsMs:
        let totalMs = Int64((s * 1000.0).rounded())
        let ms = Int(totalMs % 1000)
        let totalSec = Int(totalMs / 1000)
        let hrs = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        let secs = totalSec % 60
        if hrs > 0 {
            return String(format: "%02d:%02d:%02d.%03d", hrs, mins, secs, ms)
        }
        return String(format: "%02d:%02d.%03d", mins, secs, ms)
    case .bars:
        let beatsPerBar = max(1, timeSigUpper)
        let beatUnitScale = Double(max(1, timeSigLower)) / 4.0
        let beatsPerSec = (max(20.0, tempo) / 60.0) * beatUnitScale
        let totalTicks = Int64((s * beatsPerSec * 960.0).rounded())
        let tick = Int(totalTicks % 960)
        let totalBeats = Int(totalTicks / 960)
        // Positions count from bar one, beat one. Durations count from zero.
        let origin = duration ? 0 : 1
        let bar = (totalBeats / beatsPerBar) + origin
        let beat = (totalBeats % beatsPerBar) + origin
        return String(format: "%03d:%d:%03d", bar, beat, tick)
    case .samples:
        let smp = Int64((s * sampleRate).rounded())
        return "\(smp) smp"
    }
}
