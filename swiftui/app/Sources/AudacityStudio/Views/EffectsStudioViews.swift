import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CAudacityEngine

// ============================================================================
// Native macOS AudioUnit / VST3 Cocoa NSView Host inside SwiftUI!
// ============================================================================

struct NativePluginCocoaHostView: NSViewRepresentable {
    let pluginId: String
    let trackId: Int64?
    let slotIndex: Int?
    @Binding var preferredSize: CGSize

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        var w: Int32 = 640
        var h: Int32 = 400
        let rawHandle: UnsafeMutableRawPointer?
        if let tid = trackId, let si = slotIndex {
            rawHandle = au_plugin_ui_create_realtime_view(tid, Int32(si), &w, &h)
        } else {
            rawHandle = pluginId.withCString { au_plugin_ui_create_offline_view($0, &w, &h) }
        }
        if let handle = rawHandle {
            context.coordinator.pluginHandle = handle
            let hosted = Unmanaged<NSView>.fromOpaque(handle).takeUnretainedValue()
            hosted.autoresizingMask = [.width, .height]
            hosted.frame = container.bounds
            container.addSubview(hosted)
            let sz = CGSize(width: max(360, CGFloat(w)), height: max(220, CGFloat(h)))
            DispatchQueue.main.async { preferredSize = sz }
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let h = coordinator.pluginHandle {
            au_plugin_ui_destroy_view(h)
            coordinator.pluginHandle = nil
        }
    }

    final class Coordinator {
        var pluginHandle: UnsafeMutableRawPointer?
    }
}

// ============================================================================
// Universal Pro-Audio Effect & Plugin Editor Sheet
// (Custom Compressor/Limiter Curve, Noise Reduction Studio, Native AU/VST3 View,
//  Factory & User Presets, Dynamic Controls for ALL 93+ Effects/Generators)
// ============================================================================

struct EffectStudioSheetView: View {
    @Bindable var store: StudioStore
    let sheet: ActiveEffectSheet
    @Environment(\.dismiss) private var dismiss

    @State private var schema = EffectParamsResponse()
    @State private var doubleValues: [String: Double] = [:]
    @State private var intValues: [String: Int] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var stringValues: [String: String] = [:]
    @State private var selectedPreset: String = "Factory Defaults"
    @State private var newPresetName: String = ""
    @State private var showSavePresetPrompt: Bool = false
    @State private var useNativeView: Bool = true
    @State private var nativeSize: CGSize = CGSize(width: 640, height: 380)

    private var descriptor: EffectDescriptor? {
        store.effects.first(where: { $0.id == sheet.pluginId })
    }
    private var isRealtime: Bool { sheet.trackId != nil && sheet.slotIndex != nil }
    private var isNoiseReduction: Bool { sheet.pluginId == "builtin:Noise Reduction" }
    private var isCompressorOrLimiter: Bool {
        sheet.pluginId.contains("Compressor") || sheet.pluginId.contains("Limiter")
    }
    private var isToneShapingEQ: Bool {
        sheet.pluginId.contains("Bass and Treble") || sheet.pluginId.contains("Filter Curve") || sheet.pluginId.contains("Graphic EQ")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Studio Effect Header
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(schema.name ?? descriptor?.name ?? sheet.pluginId)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text(isRealtime ? "REALTIME RACK" : (descriptor?.family.uppercased() ?? "EFFECT"))
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(StudioTheme.bgVoid)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(StudioTheme.auditionCyan, in: Capsule())
                    }
                    if let desc = schema.description, !desc.isEmpty {
                        Text(desc)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if descriptor?.hasNativeUI == true {
                    Picker("", selection: $useNativeView) {
                        Text("Native UI").tag(true)
                        Text("Parameters").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                    .controlSize(.small)
                }

                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
            .background(StudioTheme.bgHeader)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }

            // Preset Ribbon
            HStack(spacing: 8) {
                Text("PRESET")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(StudioTheme.textMuted)

                let allPresets = ["Factory Defaults"] + (schema.factoryPresets ?? []) + (schema.userPresets ?? [])
                Picker("", selection: $selectedPreset) {
                    ForEach(allPresets, id: \.self) { p in Text(p).tag(p) }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .controlSize(.small)
                .onChange(of: selectedPreset) { _, next in
                    store.loadEffectPreset(pluginId: sheet.pluginId, preset: next)
                    loadSchema()
                }

                Button("Save Preset…") { showSavePresetPrompt = true }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                Spacer()

                if isNoiseReduction {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.snapshot.hasNoiseProfile ? StudioTheme.meterGreen : StudioTheme.muteOrange)
                            .frame(width: 8, height: 8)
                        Text(store.snapshot.hasNoiseProfile ? "Noise Print Ready" : "No Noise Print")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.textSecondary)
                        Button("Capture Noise Print") { store.captureNoisePrint() }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .tint(StudioTheme.auditionBlue)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(StudioTheme.bgElevated)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.borderSubtle).frame(height: 1) }

            // Body: Native Cocoa Plugin View OR Interactive DSP + Parameter Controls
            if descriptor?.hasNativeUI == true && useNativeView {
                NativePluginCocoaHostView(
                    pluginId: sheet.pluginId,
                    trackId: sheet.trackId,
                    slotIndex: sheet.slotIndex,
                    preferredSize: $nativeSize
                )
                .frame(minWidth: 560, minHeight: 340)
                .background(StudioTheme.bgVoid)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Interactive Dynamics Transfer Curve for Compressor / Limiter
                        if isCompressorOrLimiter {
                            DynamicsTransferCurveCard(
                                thresholdDb: doubleValues["Threshold"] ?? doubleValues["thresholdDb"] ?? -18.0,
                                ratio: doubleValues["Ratio"] ?? doubleValues["compressionRatio"] ?? 4.0,
                                kneeDb: doubleValues["KneeWidth"] ?? doubleValues["kneeWidthDb"] ?? 6.0,
                                makeupDb: doubleValues["MakeupGain"] ?? doubleValues["makeupGainDb"] ?? 0.0
                            )
                        }

                        // Interactive Frequency Response Visualizer for EQ Effects
                        if isToneShapingEQ {
                            EQResponseVisualizerCard(
                                bassDb: doubleValues["Bass"] ?? 0.0,
                                trebleDb: doubleValues["Treble"] ?? 0.0,
                                gainDb: doubleValues["Gain"] ?? 0.0,
                                title: schema.name ?? "EQ Response Curve"
                            )
                        }

                        let params = schema.params ?? []
                        if params.isEmpty {
                            Text("This effect runs directly with no configurable parameters (or uses native audio analysis).")
                                .font(.system(size: 12))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(params) { param in
                                paramRow(param)
                            }
                        }
                    }
                    .padding(16)
                }
                .background(StudioTheme.bgPanel)
            }

            // Footer Action Bar
            HStack {
                if !isRealtime && descriptor?.realtime == true {
                    Button {
                        let target = store.rackTargetMaster ? -1 : (store.selectedTrack?.id ?? -1)
                        store.addRealtimeEffect(trackId: target, pluginId: sheet.pluginId)
                        dismiss()
                    } label: {
                        Label("Insert in Realtime Rack", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if isRealtime {
                    Button("Done") {
                        pushParamsToEngine()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Apply to Audio") {
                        let json = buildParamsJson()
                        if store.applyEffect(pluginId: sheet.pluginId, paramsJson: json) {
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
            .background(StudioTheme.bgHeader)
            .overlay(alignment: .top) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 540)
        .onAppear { loadSchema() }
        .alert("Save User Preset", isPresented: $showSavePresetPrompt) {
            TextField("Preset Name", text: $newPresetName)
            Button("Save") {
                if !newPresetName.isEmpty {
                    pushParamsToEngine()
                    store.saveEffectPreset(pluginId: sheet.pluginId, preset: newPresetName)
                    newPresetName = ""
                    loadSchema()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func paramRow(_ p: EffectParamDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch p.type {
            case "bool":
                Toggle(p.displayName, isOn: Binding(
                    get: { boolValues[p.key] ?? p.value?.boolValue ?? false },
                    set: { boolValues[p.key] = $0; if isRealtime { pushParamsToEngine() } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

            case "enum":
                HStack {
                    Text(p.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer()
                    let opts = p.options ?? []
                    Picker("", selection: Binding(
                        get: { intValues[p.key] ?? p.value?.intValue ?? 0 },
                        set: { intValues[p.key] = $0; if isRealtime { pushParamsToEngine() } }
                    )) {
                        ForEach(opts.indices, id: \.self) { idx in
                            Text(opts[idx]).tag(idx)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                    .controlSize(.small)
                }

            case "int":
                let lo = p.min ?? 0
                let hi = max(lo + 1, min(100000, p.max ?? 100))
                let val = Binding<Double>(
                    get: { Double(intValues[p.key] ?? p.value?.intValue ?? Int(lo)) },
                    set: { intValues[p.key] = Int($0.rounded()); if isRealtime { pushParamsToEngine() } }
                )
                HStack {
                    Text(p.displayName).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text("\(Int(val.wrappedValue)) \(p.unit ?? "")")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(StudioTheme.timecodeGreen)
                }
                Slider(value: val, in: lo...hi, step: max(1, p.step ?? 1))
                    .tint(StudioTheme.auditionCyan)

            case "string":
                HStack {
                    Text(p.displayName).font(.system(size: 12, weight: .medium))
                    Spacer()
                    TextField("", text: Binding(
                        get: { stringValues[p.key] ?? p.value?.stringValue ?? "" },
                        set: { stringValues[p.key] = $0; if isRealtime { pushParamsToEngine() } }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                }

            default: // "double"
                let lo = max(-10000, p.min ?? -48)
                let hi = max(lo + 0.01, min(100000, p.max ?? 48))
                let val = Binding<Double>(
                    get: { doubleValues[p.key] ?? p.value?.doubleValue ?? 0 },
                    set: { doubleValues[p.key] = $0; if isRealtime { pushParamsToEngine() } }
                )
                HStack {
                    Text(p.displayName).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(String(format: "%.2f %@", val.wrappedValue, p.unit ?? ""))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(StudioTheme.timecodeGreen)
                }
                Slider(value: val, in: lo...hi)
                    .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(StudioTheme.bgElevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
    }

    private func loadSchema() {
        let resp = store.getEffectParams(pluginId: sheet.pluginId, trackId: sheet.trackId, slotIndex: sheet.slotIndex)
        schema = resp
        doubleValues.removeAll()
        intValues.removeAll()
        boolValues.removeAll()
        stringValues.removeAll()
        for p in resp.params ?? [] {
            switch p.type {
            case "bool":   boolValues[p.key] = p.value?.boolValue ?? false
            case "int", "enum": intValues[p.key] = p.value?.intValue ?? 0
            case "string": stringValues[p.key] = p.value?.stringValue ?? ""
            default:       doubleValues[p.key] = p.value?.doubleValue ?? 0
            }
        }
    }

    private func buildParamsJson() -> String {
        var dict: [String: Any] = [:]
        for (k, v) in doubleValues { dict[k] = v }
        for (k, v) in intValues { dict[k] = v }
        for (k, v) in boolValues { dict[k] = v }
        for (k, v) in stringValues { dict[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    private func pushParamsToEngine() {
        store.setEffectParams(pluginId: sheet.pluginId, paramsJson: buildParamsJson(), trackId: sheet.trackId, slotIndex: sheet.slotIndex)
    }
}

private struct DynamicsTransferCurveCard: View {
    let thresholdDb: Double
    let ratio: Double
    let kneeDb: Double
    let makeupDb: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("DYNAMICS TRANSFER CURVE")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(StudioTheme.auditionCyan)
                Spacer()
                Text(String(format: "Thresh %.1f dB • Ratio %.1f:1 • Makeup %+.1f dB", thresholdDb, max(1, ratio), makeupDb))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(StudioTheme.textSecondary)
            }

            Canvas { ctx, size in
                let minDb = -60.0, maxDb = 0.0
                func mapX(_ db: Double) -> CGFloat { CGFloat((db - minDb) / (maxDb - minDb)) * size.width }
                func mapY(_ db: Double) -> CGFloat { size.height * (1.0 - CGFloat((db - minDb) / (maxDb - minDb))) }

                // Unity diagonal reference
                var diag = Path()
                diag.move(to: CGPoint(x: 0, y: size.height))
                diag.addLine(to: CGPoint(x: size.width, y: 0))
                ctx.stroke(diag, with: .color(Color.white.opacity(0.12)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                // Threshold guide
                let tx = mapX(thresholdDb)
                var tGuide = Path()
                tGuide.move(to: CGPoint(x: tx, y: 0))
                tGuide.addLine(to: CGPoint(x: tx, y: size.height))
                ctx.stroke(tGuide, with: .color(StudioTheme.muteOrange.opacity(0.45)), lineWidth: 1)

                // Soft-knee transfer curve
                var curve = Path()
                let r = max(1.0, ratio)
                let k = max(0.01, kneeDb)
                for i in 0...120 {
                    let inDb = minDb + Double(i) / 120.0 * (maxDb - minDb)
                    var outDb = inDb
                    if 2.0 * (inDb - thresholdDb) < -k {
                        outDb = inDb
                    } else if 2.0 * abs(inDb - thresholdDb) <= k {
                        let d = inDb - thresholdDb + k * 0.5
                        outDb = inDb + (1.0 / r - 1.0) * d * d / (2.0 * k)
                    } else {
                        outDb = thresholdDb + (inDb - thresholdDb) / r
                    }
                    outDb = max(minDb, min(maxDb, outDb + makeupDb))
                    let pt = CGPoint(x: mapX(inDb), y: mapY(outDb))
                    if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                }
                ctx.stroke(curve, with: .color(StudioTheme.auditionCyan), lineWidth: 2.2)
            }
            .frame(height: 128)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
        }
    }
}

private struct EQResponseVisualizerCard: View {
    let bassDb: Double
    let trebleDb: Double
    let gainDb: Double
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("FREQUENCY RESPONSE CURVE")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(StudioTheme.auditionCyan)
                Spacer()
                Text(String(format: "Low %+.1f dB • High %+.1f dB • Gain %+.1f dB", bassDb, trebleDb, gainDb))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(StudioTheme.textSecondary)
            }

            Canvas { ctx, size in
                let midY = size.height * 0.5
                // 0 dB center axis
                var zero = Path()
                zero.move(to: CGPoint(x: 0, y: midY))
                zero.addLine(to: CGPoint(x: size.width, y: midY))
                ctx.stroke(zero, with: .color(Color.white.opacity(0.16)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                // Log-frequency grid
                let logMin = log10(20.0), logMax = log10(20000.0)
                for hz in [60.0, 250.0, 1000.0, 4000.0, 12000.0] {
                    let x = CGFloat((log10(hz) - logMin) / (logMax - logMin)) * size.width
                    var g = Path()
                    g.move(to: CGPoint(x: x, y: 0))
                    g.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(g, with: .color(Color.white.opacity(0.06)), lineWidth: 1)
                    let lbl = hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
                    ctx.draw(Text(lbl).font(.system(size: 8.5, design: .monospaced)).foregroundStyle(StudioTheme.textMuted),
                             at: CGPoint(x: x + 2, y: size.height - 11), anchor: .topLeading)
                }

                // Smooth shelving response curve
                var line = Path()
                var fill = Path()
                let samples = 120
                for i in 0...samples {
                    let u = Double(i) / Double(samples)
                    let hz = pow(10.0, logMin + u * (logMax - logMin))
                    let lowShelf = bassDb / (1.0 + pow(hz / 250.0, 2.0))
                    let highShelf = trebleDb / (1.0 + pow(4000.0 / hz, 2.0))
                    let totalDb = max(-24.0, min(24.0, lowShelf + highShelf + gainDb))
                    let x = CGFloat(u) * size.width
                    let y = midY - CGFloat(totalDb / 24.0) * (size.height * 0.44)
                    if i == 0 {
                        line.move(to: CGPoint(x: x, y: y))
                        fill.move(to: CGPoint(x: x, y: midY))
                        fill.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        line.addLine(to: CGPoint(x: x, y: y))
                        fill.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                fill.addLine(to: CGPoint(x: size.width, y: midY))
                fill.closeSubpath()
                ctx.fill(fill, with: .color(StudioTheme.auditionCyan.opacity(0.18)))
                ctx.stroke(line, with: .color(StudioTheme.auditionCyan), lineWidth: 2.0)
            }
            .frame(height: 112)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
        }
    }
}

// ============================================================================
// Nyquist Prompt Lisp IDE Sheet
// ============================================================================

struct NyquistPromptSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var code: String = ";version 4\n; Scale selection amplitude by -3 dB\n(mult *track* (db-to-linear -3.0))"
    @State private var outputLog: String = ""
    @State private var lastOk: Bool? = nil

    private let snippets: [(String, String)] = [
        ("Attenuate -3 dB", ";version 4\n(mult *track* (db-to-linear -3.0))"),
        ("Soft Clip Saturator", ";version 4\n(clip (mult *track* 1.5) 0.85)"),
        ("High-Pass 80 Hz", ";version 4\n(highpass2 *track* 80)"),
        ("Low-Pass 4 kHz", ";version 4\n(lowpass2 *track* 4000)"),
        ("Tremolo 5 Hz", ";version 4\n(mult *track* (sum 0.65 (mult 0.35 (hzosc 5.0))))")
    ]

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("Nyquist Prompt (Audacity Lisp DSP Engine)", systemImage: "terminal.fill")
                    .font(.system(size: 14, weight: .bold))
                Spacer()
                Menu("Insert Snippet") {
                    ForEach(snippets, id: \.0) { (title, body) in
                        Button(title) { code = body }
                    }
                }
                .controlSize(.small)
            }

            TextEditor(text: $code)
                .font(.system(size: 12.5, design: .monospaced))
                .frame(minHeight: 160)
                .padding(6)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))

            if !outputLog.isEmpty || lastOk != nil {
                ScrollView {
                    Text(outputLog.isEmpty ? (lastOk == true ? "Nyquist execution succeeded." : "Execution failed.") : outputLog)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(lastOk == false ? StudioTheme.recordRed : StudioTheme.timecodeGreen)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 80)
                .padding(8)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                Button("Close") { dismiss() }
                Spacer()
                Button("Run Nyquist Script") {
                    let res = store.runNyquistPrompt(code: code)
                    lastOk = res.ok
                    outputLog = res.ok ? res.output : (res.error.isEmpty ? res.output : res.error)
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 600, height: 390)
        .background(StudioTheme.bgPanel)
    }
}

// ============================================================================
// Plot Spectrum Analyzer Dialog (Audacity FFT Frequency Curve)
// ============================================================================

struct PlotSpectrumSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var fftSize: Int = 2048
    @State private var windowType: Int = 3
    @State private var data = PlotSpectrumData()
    @State private var cursorInfo: String = "Hover over curve to inspect frequency & level"

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("Frequency Analysis (Plot Spectrum)", systemImage: "chart.xyaxis.line")
                    .font(.system(size: 14, weight: .bold))
                Spacer()
                Picker("FFT", selection: $fftSize) {
                    ForEach([512, 1024, 2048, 4096, 8192], id: \.self) { n in Text("\(n)").tag(n) }
                }
                .frame(width: 110)
                .controlSize(.small)
                .onChange(of: fftSize) { _, _ in compute() }

                Picker("Window", selection: $windowType) {
                    Text("Hann").tag(3)
                    Text("Hamming").tag(2)
                    Text("Blackman").tag(4)
                    Text("Blackman-Harris").tag(5)
                    Text("Rectangular").tag(0)
                }
                .frame(width: 150)
                .controlSize(.small)
                .onChange(of: windowType) { _, _ in compute() }
            }

            GeometryReader { geo in
                Canvas { ctx, size in
                    let freqs = data.freqs ?? []
                    let dbs = data.db ?? []
                    guard freqs.count > 2, freqs.count == dbs.count else { return }
                    let nyq = (data.sampleRate ?? 48000) * 0.5
                    let logMin = log10(20.0)
                    let logMax = log10(max(100.0, nyq))

                    // Vertical log-Hz gridlines
                    for hz in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000, 20000] where hz < nyq {
                        let x = CGFloat((log10(hz) - logMin) / (logMax - logMin)) * size.width
                        var g = Path()
                        g.move(to: CGPoint(x: x, y: 0))
                        g.addLine(to: CGPoint(x: x, y: size.height))
                        ctx.stroke(g, with: .color(Color.white.opacity(0.08)), lineWidth: 1)
                        let lbl = hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
                        ctx.draw(Text(lbl).font(.system(size: 9, design: .monospaced)).foregroundStyle(StudioTheme.textMuted),
                                 at: CGPoint(x: x + 3, y: size.height - 12), anchor: .topLeading)
                    }

                    var line = Path()
                    var fill = Path()
                    var started = false
                    for i in freqs.indices where freqs[i] >= 20.0 {
                        let x = CGFloat((log10(freqs[i]) - logMin) / (logMax - logMin)) * size.width
                        let normY = CGFloat(max(0, min(1, (dbs[i] + 100.0) / 100.0)))
                        let y = size.height * (1.0 - normY)
                        if !started {
                            line.move(to: CGPoint(x: x, y: y))
                            fill.move(to: CGPoint(x: x, y: size.height))
                            fill.addLine(to: CGPoint(x: x, y: y))
                            started = true
                        } else {
                            line.addLine(to: CGPoint(x: x, y: y))
                            fill.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    if started {
                        fill.addLine(to: CGPoint(x: size.width, y: size.height))
                        fill.closeSubpath()
                        ctx.fill(fill, with: .linearGradient(
                            Gradient(colors: [StudioTheme.auditionCyan.opacity(0.4), Color.clear]),
                            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                        ))
                        ctx.stroke(line, with: .color(StudioTheme.auditionCyan), lineWidth: 1.6)
                    }
                }
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
                .onContinuousHover { phase in
                    if case .active(let loc) = phase {
                        let nyq = (data.sampleRate ?? 48000) * 0.5
                        let u = max(0, min(1, Double(loc.x / max(1, geo.size.width))))
                        let hz = pow(10.0, log10(20.0) + u * (log10(max(100, nyq)) - log10(20.0)))
                        let db = -100.0 * Double(loc.y / max(1, geo.size.height))
                        cursorInfo = String(format: "Cursor: %.1f Hz  |  %.1f dB", hz, db)
                    }
                }
            }
            .frame(height: 270)

            HStack {
                Text(cursorInfo)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(StudioTheme.timecodeGreen)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 680, height: 390)
        .background(StudioTheme.bgPanel)
        .onAppear { compute() }
    }

    private func compute() {
        let sel = store.snapshot.selection
        if let ptr = au_analyze_spectrum_json(sel.hasTimeRange ? sel.t0 : 0, sel.hasTimeRange ? sel.t1 : 0, Int32(fftSize), Int32(windowType)) {
            defer { au_engine_free_string(ptr) }
            let d = Data(bytes: ptr, count: strlen(ptr))
            if let parsed = try? JSONDecoder().decode(PlotSpectrumData.self, from: d) {
                data = parsed
            }
        }
    }
}

// ============================================================================
// Contrast WCAG 2.0 Analyzer Dialog
// ============================================================================

struct ContrastAnalyzerSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var fgT0: Double = 0
    @State private var fgT1: Double = 1
    @State private var bgT0: Double = 1
    @State private var bgT1: Double = 2
    @State private var result = ContrastResult()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Contrast Analysis (WCAG 2.0 Speech Intelligibility)", systemImage: "ear.and.waveform")
                .font(.system(size: 14, weight: .bold))

            HStack {
                VStack(alignment: .leading) {
                    Text("Foreground (Speech)").font(.system(size: 11, weight: .semibold))
                    Text("\(formatTimecode(fgT0)) – \(formatTimecode(fgT1))").font(.system(size: 11, design: .monospaced))
                    Button("Measure Selection") {
                        fgT0 = store.snapshot.selection.t0
                        fgT1 = max(fgT0 + 0.1, store.snapshot.selection.t1)
                        measure()
                    }.controlSize(.small)
                }
                Spacer()
                Text(String(format: "%.1f dB RMS", result.fgRmsDb))
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(StudioTheme.timecodeGreen)
            }
            .padding(10)
            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))

            HStack {
                VStack(alignment: .leading) {
                    Text("Background (Noise/Music)").font(.system(size: 11, weight: .semibold))
                    Text("\(formatTimecode(bgT0)) – \(formatTimecode(bgT1))").font(.system(size: 11, design: .monospaced))
                    Button("Measure Selection") {
                        bgT0 = store.snapshot.selection.t0
                        bgT1 = max(bgT0 + 0.1, store.snapshot.selection.t1)
                        measure()
                    }.controlSize(.small)
                }
                Spacer()
                Text(String(format: "%.1f dB RMS", result.bgRmsDb))
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(StudioTheme.auditionBlue)
            }
            .padding(10)
            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))

            HStack {
                Text(String(format: "Difference: %.1f dB", result.diffDb))
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                Text(result.wcagPass ? "WCAG 2.0 PASS (≥ 20 dB)" : "WCAG 2.0 FAIL (< 20 dB)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(result.wcagPass ? StudioTheme.meterGreen : StudioTheme.recordRed, in: Capsule())
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 460)
        .background(StudioTheme.bgPanel)
        .onAppear { measure() }
    }

    private func measure() {
        if let ptr = au_analyze_contrast_json(fgT0, fgT1, bgT0, bgT1) {
            defer { au_engine_free_string(ptr) }
            let d = Data(bytes: ptr, count: strlen(ptr))
            if let parsed = try? JSONDecoder().decode(ContrastResult.self, from: d) {
                result = parsed
            }
        }
    }
}

// ============================================================================
// Export Audio & Export Multiple Dialog (ALL 13 AU3 Codecs!)
// ============================================================================

struct ExportStudioSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedFormat: String = "WAV"
    @State private var sampleRate: Double = 48000
    @State private var channels: Int = 2
    @State private var exportMode: Int = 0 // 0=Full Mix, 1=Selection Only, 2=Multiple by Tracks, 3=Multiple by Markers

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Export Audio (All Audacity Codecs)", systemImage: "square.and.arrow.up.fill")
                .font(.system(size: 15, weight: .bold))

            Form {
                Picker("Export Mode", selection: $exportMode) {
                    Text("Entire Multitrack Mixdown").tag(0)
                    Text("Time Selection Only").tag(1)
                    Text("Export Multiple — Separate File per Track").tag(2)
                    Text("Export Multiple — Split by Markers / Labels").tag(3)
                }

                Picker("Format", selection: $selectedFormat) {
                    let uniqueIds = Array(NSOrderedSet(array: store.exportFormats.map(\.formatId))) as? [String] ?? ["WAV", "FLAC", "MP3", "OGG", "Opus", "AIFF", "M4A"]
                    ForEach(uniqueIds, id: \.self) { fmt in
                        Text(fmt).tag(fmt)
                    }
                }

                Picker("Sample Rate", selection: $sampleRate) {
                    ForEach([44100.0, 48000.0, 88200.0, 96000.0, 192000.0], id: \.self) { r in
                        Text("\(Int(r)) Hz").tag(r)
                    }
                }

                Picker("Channels", selection: $channels) {
                    Text("Mono (1 ch)").tag(1)
                    Text("Stereo (2 ch)").tag(2)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Edit Metadata Tags…") {
                    dismiss()
                    store.showMetadataSheet = true
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Export…") { performExport() }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 480, height: 340)
        .background(StudioTheme.bgPanel)
        .onAppear { sampleRate = store.snapshot.sampleRate }
    }

    private func performExport() {
        if exportMode == 2 || exportMode == 3 {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Export Here"
            if panel.runModal() == .OK, let dir = panel.url {
                let ok = dir.path.withCString { d in
                    selectedFormat.withCString { f in
                        exportMode == 2
                            ? au_export_multiple_by_tracks(d, f, sampleRate, nil)
                            : au_export_multiple_by_labels(d, f, sampleRate, nil)
                    }
                }
                if ok {
                    store.statusMessage = "Exported multiple \(selectedFormat) files to \(dir.lastPathComponent)"
                    dismiss()
                } else {
                    store.errorMessage = String(cString: au_engine_last_error())
                }
            }
        } else {
            let ext = store.exportFormats.first(where: { $0.formatId == selectedFormat })?.extensions.first ?? selectedFormat.lowercased()
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Mixdown.\(ext)"
            if panel.runModal() == .OK, let url = panel.url {
                let sel = store.snapshot.selection
                let selOnly = (exportMode == 1 && sel.hasTimeRange)
                let ok = url.path.withCString { p in
                    selectedFormat.withCString { f in
                        au_export_audio(p, f, sampleRate, Int32(channels), selOnly, sel.t0, sel.t1, nil)
                    }
                }
                if ok {
                    store.statusMessage = "Exported \(url.lastPathComponent)"
                    dismiss()
                } else {
                    store.errorMessage = String(cString: au_engine_last_error())
                }
            }
        }
    }
}

// ============================================================================
// Import Raw Data, Metadata Tags, Macros/Batch & Preferences Sheets
// ============================================================================

struct ImportRawSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var channels: Int = 2
    @State private var sampleRate: Double = 48000
    @State private var bits: Int = 16
    @State private var isFloat: Bool = false
    @State private var bigEndian: Bool = false
    @State private var byteOffset: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Import Raw Audio Data", systemImage: "doc.badge.gearshape")
                .font(.system(size: 14, weight: .bold))
            Form {
                Picker("Encoding", selection: $bits) {
                    Text("8-bit Unsigned PCM").tag(8)
                    Text("16-bit Signed PCM").tag(16)
                    Text("24-bit Signed PCM").tag(24)
                    Text("32-bit Float IEEE").tag(32)
                }
                .onChange(of: bits) { _, b in isFloat = (b == 32) }
                Toggle("Big-Endian Byte Order", isOn: $bigEndian)
                Picker("Channels", selection: $channels) {
                    Text("Mono").tag(1); Text("Stereo").tag(2)
                }
                TextField("Sample Rate (Hz)", value: $sampleRate, format: .number)
                TextField("Start Offset (Bytes)", value: $byteOffset, format: .number)
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Choose Raw File…") {
                    let p = NSOpenPanel()
                    if p.runModal() == .OK, let u = p.url {
                        let ok = u.path.withCString { au_import_raw($0, Int32(channels), sampleRate, Int32(bits), isFloat, bigEndian, Int64(byteOffset)) }
                        if ok { store.refreshSnapshot(invalidateWaveforms: true); dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 440, height: 320)
        .background(StudioTheme.bgPanel)
    }
}

struct MetadataEditorSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var tags: [String: String] = [:]
    private let standardKeys = ["ARTIST", "TITLE", "ALBUM", "TRACKNUMBER", "YEAR", "GENRE", "COMMENTS"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Metadata & ID3 Tags Editor", systemImage: "tag.fill")
                .font(.system(size: 14, weight: .bold))
            Form {
                ForEach(standardKeys, id: \.self) { key in
                    TextField(key.capitalized, text: Binding(
                        get: { tags[key] ?? "" },
                        set: { tags[key] = $0 }
                    ))
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save Metadata") {
                    if let data = try? JSONSerialization.data(withJSONObject: tags),
                       let s = String(data: data, encoding: .utf8) {
                        _ = s.withCString { au_tags_set_json($0) }
                        store.statusMessage = "Updated Metadata Tags"
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 460, height: 370)
        .background(StudioTheme.bgPanel)
        .onAppear {
            if let ptr = au_tags_get_json() {
                defer { au_engine_free_string(ptr) }
                let d = Data(bytes: ptr, count: strlen(ptr))
                if let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: String] {
                    tags = parsed
                }
            }
        }
    }
}

struct MacrosBatchSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var steps: [MacroStepModel] = [
        MacroStepModel(command: "builtin:Normalize", displayName: "Normalize (-1 dB)"),
        MacroStepModel(command: "builtin:Compressor", displayName: "Compressor"),
        MacroStepModel(command: "builtin:Limiter", displayName: "Limiter")
    ]
    @State private var selectedToAdd: String = "builtin:Reverb"
    @State private var logLines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Macros & Batch Audio Processing", systemImage: "gearshape.2.fill")
                .font(.system(size: 14, weight: .bold))

            HStack {
                Picker("Add Step", selection: $selectedToAdd) {
                    ForEach(store.effects.filter { $0.effectType == 2 }) { fx in
                        Text(fx.name).tag(fx.id)
                    }
                    Text("Export as WAV").tag("ExportWAV")
                    Text("Export as FLAC").tag("ExportFLAC")
                    Text("Export as MP3").tag("ExportMP3")
                }
                .controlSize(.small)
                Button("Add") {
                    let name = store.effects.first(where: { $0.id == selectedToAdd })?.name ?? selectedToAdd
                    steps.append(MacroStepModel(command: selectedToAdd, displayName: name))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            List {
                ForEach(steps) { s in
                    HStack {
                        Text(s.displayName).font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(s.command).font(.system(size: 10, design: .monospaced)).foregroundStyle(StudioTheme.textMuted)
                    }
                }
                .onDelete { steps.remove(atOffsets: $0) }
                .onMove { steps.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: 150)

            if !logLines.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(logLines, id: \.self) { line in
                            Text(line).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(StudioTheme.timecodeGreen)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 80)
                .padding(6)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                Button("Close") { dismiss() }
                Spacer()
                Button("Apply to Batch Files…") {
                    let p = NSOpenPanel()
                    p.allowsMultipleSelection = true
                    p.allowedContentTypes = [.audio, .data]
                    if p.runModal() == .OK {
                        runMacro(batchPaths: p.urls.map(\.path))
                    }
                }
                Button("Run on Project") { runMacro(batchPaths: nil) }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
        .background(StudioTheme.bgPanel)
    }

    private func runMacro(batchPaths: [String]?) {
        let payload = steps.map { ["command": $0.command, "params": [String: Any]()] as [String: Any] }
        guard let mData = try? JSONSerialization.data(withJSONObject: payload),
              let mJson = String(data: mData, encoding: .utf8) else { return }
        var bJson: String? = nil
        if let paths = batchPaths, let bData = try? JSONSerialization.data(withJSONObject: paths) {
            bJson = String(data: bData, encoding: .utf8)
        }
        let ptr = mJson.withCString { mj in
            if let bj = bJson {
                return bj.withCString { au_macro_run_json(mj, $0) }
            }
            return au_macro_run_json(mj, nil)
        }
        if let ptr {
            defer { au_engine_free_string(ptr) }
            let d = Data(bytes: ptr, count: strlen(ptr))
            if let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let logs = obj["log"] as? [String] {
                logLines = logs
            }
        }
        store.refreshSnapshot(invalidateWaveforms: true)
    }
}

struct PreferencesSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var cfg = AudioDeviceConfig()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Audio Hardware & Studio Preferences", systemImage: "slider.horizontal.below.square.filled.and.square")
                .font(.system(size: 15, weight: .bold))

            Form {
                Section("CoreAudio / PortAudio Hardware") {
                    Picker("Output Device", selection: $cfg.playbackDevice) {
                        Text("System Default").tag("")
                        ForEach(store.devices.outputs) { dev in
                            Text("\(dev.name) (\(dev.channels) ch)").tag(dev.name)
                        }
                    }
                    Picker("Input Device", selection: $cfg.recordingDevice) {
                        Text("System Default").tag("")
                        ForEach(store.devices.inputs) { dev in
                            Text("\(dev.name) (\(dev.channels) ch)").tag(dev.name)
                        }
                    }
                    Stepper("Buffer Latency: \(Int(cfg.latencyMs)) ms", value: $cfg.latencyMs, in: 10...500, step: 10)
                    Stepper("Latency Correction: \(Int(cfg.latencyCorrectionMs)) ms", value: $cfg.latencyCorrectionMs, in: -500...500, step: 5)
                    Picker("Recording Channels", selection: $cfg.recordChannels) {
                        Text("1 (Mono)").tag(1); Text("2 (Stereo)").tag(2)
                    }
                }

                Section("Recording & Plugins") {
                    Toggle("Overdub (Play existing tracks while recording)", isOn: $store.recordOverdub)
                    Toggle("Always record onto a new track", isOn: $store.recordNewTrack)
                    HStack {
                        Button("Rescan Audio Devices") {
                            _ = au_devices_rescan()
                            store.reloadCatalogs()
                        }
                        Button("Rescan AU / VST3 / Nyquist Plugins") {
                            _ = au_effects_rescan_plugins()
                            store.reloadCatalogs()
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply & Save") {
                    if let data = try? JSONEncoder().encode(cfg),
                       let s = String(data: data, encoding: .utf8) {
                        _ = s.withCString { au_devices_set_config_json($0) }
                        store.reloadCatalogs()
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
        .background(StudioTheme.bgPanel)
        .onAppear { cfg = store.deviceConfig }
    }
}
