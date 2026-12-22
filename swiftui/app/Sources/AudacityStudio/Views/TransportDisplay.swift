import SwiftUI
import CAudacityEngine

/// The screen is laid out in LCD cells. Both sizes use the same physical pitch
/// and a single grid over the entire aperture, including the meters and labels.
enum LCD {
    static let pitch: CGFloat = 1
    static let rows = 36

    static func points(_ cells: Int) -> CGFloat { CGFloat(cells) * pitch }
}

struct TransportDisplay: View {
    let store: StudioStore
    let compact: Bool

    var body: some View {
        let clock = compact ? 168 : 186
        let session = compact ? 86 : 94
        let levels = compact ? 94 : 128
        HStack(spacing: 0) {
            PositionReadout(store: store, columns: clock)
            SessionReadout(store: store, columns: session)
            StereoReadout(telemetry: store.telemetry, columns: levels)
        }
        .frame(height: LCD.points(LCD.rows))
        .padding(.horizontal, compact ? 4 : 5)
        .padding(.vertical, 4)
        .background { LCDHousing() }
        .overlay {
            LCDGlass(columns: clock + session + levels, dividers: [clock, clock + session])
                .padding(2.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// A thin machined lip, recessed gasket and cool, edge-lit backing plate.
private struct LCDHousing: View {
    var body: some View {
        let rim = RoundedRectangle(cornerRadius: 9, style: .continuous)
        ZStack {
            rim.fill(.linearGradient(colors: [.black, .black.opacity(0.8), .white.opacity(0.26)],
                                     startPoint: .top, endPoint: .bottom))
            rim.inset(by: 0.75).fill(.linearGradient(stops: [
                .init(color: .white.opacity(0.35), location: 0),
                .init(color: .white.opacity(0.12), location: 0.09),
                .init(color: .black.opacity(0.64), location: 0.49),
                .init(color: .black, location: 0.95),
                .init(color: .white.opacity(0.09), location: 1)
            ], startPoint: .top, endPoint: .bottom))
            rim.inset(by: 1.75).fill(.black)
            rim.inset(by: 2.5).fill(.linearGradient(colors: [
                Color(red: 0.013, green: 0.052, blue: 0.063),
                Color(red: 0.055, green: 0.122, blue: 0.138),
                Color(red: 0.022, green: 0.071, blue: 0.087)
            ], startPoint: .top, endPoint: .bottom))
        }
    }
}

private struct LCDGlass: View {
    let columns: Int
    let dividers: [Int]
    @Environment(\.displayScale) private var scale

    var body: some View {
        Canvas { context, size in
            let w = LCD.points(columns), h = LCD.points(LCD.rows)
            let origin = CGPoint(x: (size.width - w) / 2, y: (size.height - h) / 2)
            context.translateBy(x: origin.x, y: origin.y)
            let lens = CGRect(x: -origin.x, y: -origin.y, width: size.width, height: size.height)
            let edge = Path(roundedRect: lens, cornerRadius: 6.5, style: .continuous)
            context.clip(to: edge)

            for column in dividers {
                let line = CGRect(x: LCD.points(column), y: LCD.points(4),
                                  width: LCD.pitch, height: LCD.points(28))
                context.fill(Path(line), with: .color(DisplayInk.ice.opacity(0.23)))
            }
            // One fixed grid over every readout. Only the reflections
            // belong on the outside of the lens.
            var grid = Path()
            for x in stride(from: -3 * LCD.pitch, through: lens.maxX, by: LCD.pitch) {
                grid.addRect(CGRect(x: x - 0.5, y: lens.minY, width: 0.5, height: lens.height))
            }
            for y in stride(from: -3 * LCD.pitch, through: lens.maxY, by: LCD.pitch) {
                grid.addRect(CGRect(x: lens.minX, y: y - 0.5, width: lens.width, height: 0.5))
            }
            if scale > 1 {
                context.fill(grid, with: .color(.black.opacity(0.47)), style: FillStyle(antialiased: false))
            }

            var reflection = Path()
            reflection.move(to: CGPoint(x: lens.minX, y: lens.minY))
            reflection.addLine(to: CGPoint(x: lens.maxX, y: lens.minY))
            reflection.addLine(to: CGPoint(x: lens.maxX, y: h * 0.32))
            reflection.addQuadCurve(to: CGPoint(x: lens.minX, y: h * 0.53),
                                    control: CGPoint(x: w * 0.5, y: h * 0.69))
            reflection.closeSubpath()
            context.fill(reflection, with: .linearGradient(Gradient(colors: [
                .white.opacity(0.21), .white.opacity(0.035), .white.opacity(0.082)
            ]), startPoint: CGPoint(x: 0, y: lens.minY), endPoint: CGPoint(x: 0, y: h * 0.6)))

            context.fill(edge, with: .linearGradient(Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .white.opacity(0.09), location: 0.29),
                .init(color: .white.opacity(0.028), location: 0.30),
                .init(color: .white.opacity(0.05), location: 0.46),
                .init(color: .white.opacity(0.018), location: 0.47),
                .init(color: .clear, location: 1)
            ]), startPoint: CGPoint(x: w * 0.08, y: 0), endPoint: CGPoint(x: w * 0.44, y: h * 3.1)))
            // Rolled edges catch light along the top and reflect a fine
            // blue line at the bottom, fading to black at the sides.
            context.fill(edge, with: .linearGradient(Gradient(stops: [
                .init(color: .black.opacity(0.64), location: 0),
                .init(color: .clear, location: 0.021),
                .init(color: .clear, location: 0.979),
                .init(color: .black.opacity(0.64), location: 1)
            ]), startPoint: CGPoint(x: lens.minX, y: 0), endPoint: CGPoint(x: lens.maxX, y: 0)))
            context.stroke(edge, with: .linearGradient(Gradient(stops: [
                .init(color: .white.opacity(0.57), location: 0),
                .init(color: .white.opacity(0.06), location: 0.12),
                .init(color: .clear, location: 0.8),
                .init(color: DisplayInk.ice.opacity(0.28), location: 1)
            ]), startPoint: .zero, endPoint: CGPoint(x: 0, y: h)), lineWidth: 1)
            let glint = CGRect(x: 0, y: lens.minY + 0.5, width: w, height: 0.5)
            context.fill(Path(glint), with: .linearGradient(Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .white.opacity(0.46), location: 0.19),
                .init(color: .clear, location: 0.42),
                .init(color: .clear, location: 0.73),
                .init(color: .white.opacity(0.29), location: 0.88),
                .init(color: .clear, location: 1)
            ]), startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))
        }
    }
}

private struct PositionReadout: View {
    let store: StudioStore
    let columns: Int
    @State private var hovering = false

    var body: some View {
        let time = store.formatTime(store.telemetry.playhead)
        let color = store.telemetry.recording ? Color(red: 1, green: 0.36, blue: 0.31) : DisplayInk.mint
        Button {
            let formats = TimeDisplayFormat.allCases
            if let index = formats.firstIndex(of: store.timeFormat) {
                store.timeFormat = formats[(index + 1) % formats.count]
            }
        } label: {
            CounterFace(time: time, samples: store.timeFormat == .samples, columns: columns, ink: color)
                .frame(height: LCD.points(LCD.rows))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .brightness(hovering ? 0.12 : 0)
        .accessibilityLabel("Time display · \(store.timeFormat.rawValue)")
        .accessibilityValue(time)
        .help("Click to cycle timecode, bars and beats, and samples")
    }
}

private struct SessionReadout: View {
    let store: StudioStore
    let columns: Int
    @State private var hovering = false

    var body: some View {
        let project = store.snapshot
        let bpm = String(format: "%.0f", project.tempo)
        let rate = String(format: "%.1f", project.sampleRate / 1000)
        let signature = "\(project.timeSigUpper)/\(project.timeSigLower)"
        Menu {
            Menu("Project Tempo") {
                ForEach([80, 90, 100, 110, 120, 128, 140, 160], id: \.self) { bpm in
                    Button("\(bpm) BPM") {
                        _ = au_project_set_tempo(Double(bpm))
                        store.refreshSnapshot()
                    }
                }
            }
            Menu("Time Signature") {
                ForEach([(4, 4), (3, 4), (6, 8), (5, 4), (7, 8)], id: \.0) { sig in
                    Button("\(sig.0)/\(sig.1)") {
                        _ = au_project_set_time_signature(Int32(sig.0), Int32(sig.1))
                        store.refreshSnapshot()
                    }
                }
            }
        } label: {
            Canvas { context, _ in
                let number = LCDLine(bpm, font: .tempo, spacing: 2)
                let unit = LCDLine("BPM")
                let left = (columns - number.width - 5 - unit.width) / 2
                number.draw(in: context, x: left, y: 3, ink: DisplayInk.amber)
                unit.draw(in: context, x: left + number.width + 5, y: 8, ink: DisplayInk.amber)
                let info = LCDLine("\(signature) \(rate)K")
                info.draw(in: context, x: (columns - info.width) / 2, y: 22, ink: DisplayInk.ice)
            }
            .frame(width: LCD.points(columns), height: LCD.points(LCD.rows))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .brightness(hovering ? 0.12 : 0)
        .accessibilityLabel("Project tempo and time signature")
        .accessibilityValue("\(bpm) BPM, \(signature), \(rate) kilohertz")
        .help("Change project tempo or time signature")
    }
}

private enum DisplayInk {
    static let mint = Color(red: 0.44, green: 1, blue: 0.85)
    static let amber = Color(red: 1, green: 0.84, blue: 0.52)
    static let ice = Color(red: 0.81, green: 0.93, blue: 0.99)
}

private struct StereoReadout: View {
    let telemetry: PlaybackTelemetryStore
    let columns: Int

    var body: some View {
        let meter = telemetry.masterMeter
        HStack(spacing: 0) {
            VStack(spacing: LCD.points(6)) {
                row("L", peak: meter.peakL, rms: meter.rmsL, hold: telemetry.masterPeakHoldL)
                row("R", peak: meter.peakR, rms: meter.rmsR, hold: telemetry.masterPeakHoldR)
            }
            Button { telemetry.masterClipped = false } label: {
                Rectangle()
                    .fill(telemetry.masterClipped ? StudioTheme.recordRed : Color(red: 0.32, green: 0.16, blue: 0.16))
                    .frame(width: LCD.points(4), height: LCD.points(14))
                    .shadow(color: StudioTheme.recordRed.opacity(telemetry.masterClipped ? 0.55 : 0), radius: 3)
                    .frame(width: LCD.points(16), height: LCD.points(LCD.rows))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset master clip indicator")
            .accessibilityValue(telemetry.masterClipped ? "Clipped" : "Clear")
            .help("Reset master clip indicator")
        }
        .frame(width: LCD.points(columns))
    }

    private func row(_ channel: String, peak: Float, rms: Float, hold: Float) -> some View {
        Canvas { context, _ in
            LCDLine(channel).draw(in: context, x: 8, y: 0, ink: DisplayInk.ice)
            let start = 21
            let count = columns - 16 - start
            func cells(_ level: Float) -> Int {
                Int((CalibratedMeterScale.dbToNorm(level) * CGFloat(count)).rounded(.up))
            }
            let bright = cells(min(rms, peak))
            let lit = cells(peak)
            let held = cells(hold) - 1
            context.scaleBy(x: LCD.pitch, y: LCD.pitch)
            context.translateBy(x: CGFloat(start), y: 1)
            // The glass supplies the grid. Fill contiguous level ranges
            // together instead of issuing a draw call for every meter cell.
            func band(_ first: Int, _ last: Int, _ color: Color) {
                func fill(_ lower: Int, _ upper: Int, _ opacity: Double) {
                    let left = max(first, lower), right = min(last, upper)
                    guard left < right else { return }
                    let rect = CGRect(x: left, y: 0, width: right - left, height: 9)
                    context.fill(Path(rect), with: .color(color.opacity(opacity)))
                }
                fill(0, bright, 1)
                fill(bright, lit, 0.58)
                fill(lit, count, 0.17)
                fill(held, held + 1, 1)
            }
            let amber = cells(-6), red = cells(-3)
            band(0, amber, DisplayInk.mint)
            band(amber, red, DisplayInk.amber)
            band(red, count, StudioTheme.meterRed)
        }
        .frame(width: LCD.points(columns - 16), height: LCD.points(11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(channel == "L" ? "Left peak" : "Right peak")
        .accessibilityValue(peak <= -60 ? "Below −60 dB" : String(format: "%.1f dB", peak))
    }
}

private struct CounterFace: View {
    let time: String
    let samples: Bool
    let columns: Int
    let ink: Color

    private static let suffix = LCDLine("SMP")
    private static let timeFaces: [LCDFont] = [.clock, .narrow, .samples, .caption]
    private static let sampleFaces: [LCDFont] = [.narrow, .samples, .caption]

    var body: some View {
        Canvas { context, _ in
            // Reserve digits so the sample unit stays put as playback advances.
            let digits = time.prefix(while: \.isNumber)
            let value = samples ? String(repeating: "0", count: max(0, 9 - digits.count)) + digits : time
            let available = columns - (samples ? Self.suffix.width + 5 : 0)
            let separators = value.filter { !$0.isNumber }.count
            let numbers = value.count - separators
            let spaces = max(1, value.count - 1)

            // Keep the same spacing as numerals change. Switch to a narrower
            // face only when a field grows, e.g. at the one-hour boundary.
            let faces = samples ? Self.sampleFaces : Self.timeFaces
            for face in faces {
                let width = numbers * face.width + separators * face.dot
                let gap = min(samples ? 3 : 5, (available - width - 8) / spaces)
                guard gap >= 2 else { continue }
                let counter = LCDLine(value, font: face, spacing: gap)
                let left = (available - counter.width) / 2
                let top = (LCD.rows - face.height) / 2
                if samples {
                    Self.suffix.draw(in: context, x: left + counter.width + 5, y: top + face.height - 11, ink: DisplayInk.ice)
                }
                counter.draw(in: context, x: left, y: top, ink: ink)
                return
            }

            let caption = LCDLine(value, spacing: 1)
            caption.draw(in: context, x: (columns - caption.width) / 2, y: samples ? 4 : 12, ink: ink)
            if samples {
                Self.suffix.draw(in: context, x: (columns - Self.suffix.width) / 2, y: 21, ink: DisplayInk.ice)
            }
        }
        .frame(width: LCD.points(columns))
        .accessibilityHidden(true)
    }
}
