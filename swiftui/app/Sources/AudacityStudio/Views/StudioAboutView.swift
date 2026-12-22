import AppKit
import SwiftUI

@MainActor
enum StudioArtwork {
    // The unbundled SwiftPM executable runs directly from the checkout.
    static let pulse: NSImage = {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let url = Bundle.main.url(forResource: "Studio-Pulse", withExtension: "icns")
            ?? source.appendingPathComponent("../../../../artwork/Studio-Pulse.icns").standardizedFileURL
        return NSImage(contentsOf: url) ?? NSApp.applicationIconImage
    }()
}

@MainActor
final class StudioAboutPanel: NSPanel {
    static let shared = StudioAboutPanel()

    private init() {
        super.init(contentRect: NSRect(origin: .zero, size: StudioAboutView.size),
                   styleMask: [.titled, .closable, .fullSizeContentView],
                   backing: .buffered, defer: true)
        title = "About Audacity Studio"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    func showAbout() {
        if !isVisible {
            let artwork = NSHostingView(rootView: StudioAboutView())
            // The full-size panel already includes the transparent title bar.
            artwork.safeAreaRegions = []
            artwork.sizingOptions = []
            contentView = artwork
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }

    override func close() {
        super.close()
        contentView = nil // Release the animation timeline while closed.
    }
}

struct StudioAboutView: View {
    static let size = CGSize(width: 620, height: 448)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingCredits = false
    @State private var copied = false
    private static let repository = URL(string: "https://github.com/TheMarco/Audacity-SwiftUI")!

    private var version: String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return "Version \(StudioVersion.current)" + (build.map { "  ·  Build \($0)" } ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: StudioArtwork.pulse)
                .resizable()
                .interpolation(.high)
                .frame(width: 220, height: 220)
                .shadow(color: .black.opacity(0.48), radius: 14, y: 8)
                .accessibilityHidden(true)
                .padding(.top, 32)

            Text("Audacity \(Text("Studio").fontWeight(.light))")
                .font(.system(size: 43, weight: .bold))
                .tracking(-0.95)
                .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.81, green: 0.85, blue: 1)],
                                                 startPoint: .top, endPoint: .bottom))
                .accessibilityAddTraits(.isHeader)

            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString("Audacity Studio " + version, forType: .string)
            } label: {
                HStack(spacing: 8) {
                    Text(version).monospacedDigit()
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 15)
                }
                .font(.system(size: 14, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(AboutButtonStyle())
            .help(copied ? "Copied" : "Copy version information")
            .accessibilityLabel(copied ? "Version copied" : "Copy \(version)")
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copied = false }
            }
            .padding(.top, 2)

            Spacer()
            actions.padding(.bottom, 40)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(alignment: .top) {
            PulseBackdrop(reduceMotion: reduceMotion)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .preferredColorScheme(.dark)
    }

    private var actions: some View {
        HStack(spacing: 3) {
            Button { showingCredits.toggle() } label: {
                Label("Credits", systemImage: "person.2")
            }
            .popover(isPresented: $showingCredits, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 16) {
                    credit("Audacity Studio for macOS", "Marco van Hylckama Vlieg")
                    credit("Audio engine", "The Audacity Team and contributors")
                    credit("Open source", "GNU General Public License v3")
                }
                .textSelection(.enabled)
                .padding(22)
            }
            separator
            Button {
                let license = Bundle.main.url(forResource: "LICENSE", withExtension: "txt")
                    ?? Self.repository.appendingPathComponent("blob/main/LICENSE.txt")
                NSWorkspace.shared.open(license)
            } label: {
                Label("License", systemImage: "doc.text")
            }
            separator
            Button { NSWorkspace.shared.open(Self.repository) } label: {
                Label("Source Code", systemImage: "arrow.up.right")
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: 13, weight: .medium))
        .buttonStyle(AboutButtonStyle(padded: true))
        .padding(4)
        .background(.white.opacity(0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.8))
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 14)
    }

    private func credit(_ role: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(role).font(.callout).foregroundStyle(.secondary)
            Text(name).font(.headline)
        }
    }
}

private struct AboutButtonStyle: ButtonStyle {
    var padded = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, padded ? 16 : 0)
            .padding(.vertical, padded ? 10 : 0)
            .foregroundStyle(.white.opacity(hovering ? 1 : padded ? 0.9 : 0.68))
            .background(.white.opacity(configuration.isPressed ? 0.16 : hovering ? 0.09 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: hovering)
    }
}

// Each fan of Bézier curves twists around two shared crossing points. Only the
// control points drift. No audio taps or updates to the workspace are needed.
private struct PulseBackdrop: View {
    let reduceMotion: Bool
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.028, green: 0.043, blue: 0.098),
                                    Color(red: 0.057, green: 0.060, blue: 0.115),
                                    Color(red: 0.032, green: 0.035, blue: 0.065)],
                           startPoint: .top, endPoint: .bottom)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || activeState == .inactive)) { time in
                let phase = reduceMotion ? 0 : time.date.timeIntervalSinceReferenceDate * 0.62
                Canvas { context, size in
                    context.translateBy(x: size.width / 2, y: size.height / 2)
                    context.blendMode = .plusLighter
                    Self.wave(in: context, width: size.width / 2, phase: phase,
                              colors: [.indigo, .blue, .cyan, .mint])
                    context.scaleBy(x: -1, y: -1)
                    Self.wave(in: context, width: size.width / 2, phase: phase + 1.8,
                              colors: [.purple, .pink, .orange, .pink])
                }
            }
            .frame(height: 284)
            Canvas { context, size in
                // Stable positions keep the fine specks of light still as the waves move.
                for i in 1...164 {
                    let x = sin(Double(i) * 341.9) * 0.5 + 0.5
                    let y = cos(Double(i) * 73.1) * sin(Double(i) * 13.1)
                    let radius: CGFloat = i.isMultiple(of: 9) ? 0.95 : 0.48
                    let dot = CGRect(x: x * size.width, y: (y + 1) * size.height / 2,
                                     width: 2 * radius, height: 2 * radius)
                    context.fill(Path(ellipseIn: dot), with: .color(.white.opacity((1 - abs(y)) * 0.56)))
                }
            }
            .frame(height: 270)
        }
    }

    private static func wave(in context: GraphicsContext, width: CGFloat, phase: Double, colors: [Color]) {
        let field = Path(CGRect(x: -width, y: -142, width: width * 2, height: 284))
        for (x, color) in [(-78.0, colors[0]), (-202.0, colors[1])] {
            context.fill(field, with: .radialGradient(Gradient(colors: [color.opacity(0.26), .clear]),
                                                      center: CGPoint(x: x, y: 0), startRadius: 0, endRadius: 142))
        }
        let light = GraphicsContext.Shading.linearGradient(Gradient(colors: colors),
                                                            startPoint: .zero, endPoint: CGPoint(x: -width, y: 0))
        let swell = 18 * sin(phase)
        let tilt = 22 * cos(phase * 0.74)
        var trace = Path()
        trace.move(to: CGPoint(x: -width, y: 33 - swell))
        trace.addCurve(to: CGPoint(x: -62, y: 2),
                       control1: CGPoint(x: -226, y: -142 + tilt),
                       control2: CGPoint(x: -172, y: 128 + swell))
        var whisper = context
        whisper.opacity = 0.42
        whisper.stroke(trace, with: light, lineWidth: 0.7)

        for index in 0...44 {
            let t = Double(index) / 44
            let strand = 2 * t - 1
            let bend = -8 + strand * 26
            let tangent = 86 + 56 * strand - swell
            var curve = Path()
            curve.move(to: CGPoint(x: -width, y: -38 + strand * 51 + swell))
            curve.addCurve(to: CGPoint(x: -154, y: bend),
                           control1: CGPoint(x: -248, y: 146 - 90 * strand + tilt),
                           control2: CGPoint(x: -212, y: bend - tangent))
            curve.addCurve(to: CGPoint(x: -12, y: -4),
                           control1: CGPoint(x: -96, y: bend + tangent),
                           control2: CGPoint(x: -84, y: -54 - 27 * strand))
            var filament = context
            filament.opacity = 0.12 + 0.54 * pow(abs(strand), 9)
            filament.stroke(curve, with: light, lineWidth: 0.72)
        }
    }
}
