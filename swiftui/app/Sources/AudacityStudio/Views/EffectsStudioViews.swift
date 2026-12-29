import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CAudacityEngine

// ============================================================================
// Native macOS AudioUnit / VST3 Cocoa NSView Host inside SwiftUI!
// ============================================================================

final class NativePluginHandleBox {
    var handle: UnsafeMutableRawPointer? = nil
}

struct NativePluginCocoaHostView: NSViewRepresentable {
    let pluginId: String
    let trackId: Int64?
    let slotIndex: Int?
    let handleBox: NativePluginHandleBox
    @Binding var preferredSize: CGSize
    @Binding var loadFailed: Bool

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
            context.coordinator.handleBox = handleBox
            handleBox.handle = handle
            let hosted = Unmanaged<NSView>.fromOpaque(handle).takeUnretainedValue()
            hosted.autoresizingMask = [.width, .height]
            hosted.frame = container.bounds
            container.addSubview(hosted)
            let sz = CGSize(width: max(360, CGFloat(w)), height: max(220, CGFloat(h)))
            DispatchQueue.main.async {
                guard handleBox.handle == handle else { return }
                preferredSize = sz
                loadFailed = false
            }
        } else {
            handleBox.handle = nil
            DispatchQueue.main.async {
                guard handleBox.handle == nil else { return }
                loadFailed = true
            }
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let h = coordinator.pluginHandle {
            // SwiftUI can install a replacement before dismantling the old view.
            if coordinator.handleBox?.handle == h { coordinator.handleBox?.handle = nil }
            au_plugin_ui_destroy_view(h)
            coordinator.pluginHandle = nil
        }
    }

    final class Coordinator {
        var pluginHandle: UnsafeMutableRawPointer?
        weak var handleBox: NativePluginHandleBox?
    }
}

// ============================================================================
// Universal Pro-Audio Effect & Plugin Editor Sheet
// (Custom Compressor/Limiter Curve, Noise Reduction Studio, Native AU/VST3 View,
//  Factory & User Presets, Dynamic Controls for ALL 93+ Effects/Generators)
// ============================================================================

// Audacity #12225. Linked controls keep gain + weighted bass + weighted treble at zero.
enum LinkedBassTreble {
    static func adjust(_ values: inout [String: Double], changed: String) {
        func weight(_ db: Double) -> Double { db > 0 ? db / 2 : db / 4 }
        func tone(_ value: Double) -> Double { value > 0 ? value * 2 : value * 4 }
        let bass = weight(values["Bass"] ?? 0)
        let treble = weight(values["Treble"] ?? 0)
        guard changed == "Gain" else {
            values["Gain"] = -(bass + treble)
            return
        }
        let gain = min(15, max(-30, values["Gain"] ?? 0))
        // Split the change evenly. If one shelf saturates, the other
        // compensates for the remainder within its own ±30 dB range.
        let proposed = (bass - treble - gain) / 2
        let newBass = min(min(15, -gain + 7.5), max(max(-7.5, -gain - 15), proposed))
        values["Bass"] = tone(newBass)
        values["Treble"] = tone(-gain - newBass)
        values["Gain"] = gain
    }
}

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
    @State private var nativeUiFailed: Bool = false
    @State private var nativeSize: CGSize = CGSize(width: 640, height: 380)
    @State private var nativeHandleBox = NativePluginHandleBox()
    @State private var nativeViewReloadToken: Int = 0
    @State private var didCommitOnClose: Bool = false
    @State private var generatorDuration: Double = 5.0
    @State private var sheetError: String? = nil

    private static let hiddenInternalKeys: Set<String> = ["showInput", "showOutput", "showActual", "showTarget"]

    private var descriptor: EffectDescriptor? {
        store.effects.first(where: { $0.id == sheet.pluginId })
    }
    private var isRealtime: Bool { sheet.trackId != nil && sheet.slotIndex != nil }
    private var isGenerator: Bool { descriptor?.effectType == 1 }
    private var usesDurationField: Bool {
        isGenerator && descriptor?.family != "Nyquist" && !store.snapshot.selection.hasTimeRange
    }
    private var isNoiseReduction: Bool { sheet.pluginId == "builtin:Noise Reduction" }
    private var isCompressorOrLimiter: Bool {
        sheet.pluginId.contains("Compressor") || sheet.pluginId.contains("Limiter")
    }
    private var isBassTrebleEQ: Bool {
        sheet.pluginId.contains("Bass and Treble")
    }
    private var isShowingNativeUI: Bool {
        descriptor?.hasNativeUI == true && useNativeView && !nativeUiFailed
    }
    private var visibleParams: [EffectParamDescriptor] {
        (schema.params ?? []).filter { !Self.hiddenInternalKeys.contains($0.key) }
    }
    private var deduplicatedPresets: [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for p in (["Factory Defaults"] + (schema.factoryPresets ?? []) + (schema.userPresets ?? [])) {
            if !p.isEmpty && seen.insert(p).inserted {
                out.append(p)
            }
        }
        return out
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
                    Picker("", selection: Binding(get: { useNativeView }, set: switchEditor)) {
                        Text("Native UI").tag(true)
                        Text("Parameters").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                    .controlSize(.small)
                }

                Button("Close") {
                    if isRealtime && !didCommitOnClose {
                        didCommitOnClose = true
                        commitCurrentRealtimeState()
                        store.rackParamsGeneration &+= 1
                    }
                    dismiss()
                }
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

                let allPresets = deduplicatedPresets
                Picker("", selection: Binding(get: { selectedPreset }, set: loadPreset)) {
                    ForEach(allPresets, id: \.self) { p in Text(p).tag(p) }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .controlSize(.small)

                Button("Reset") { loadPreset("Factory Defaults") }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .help("Reset to Factory Defaults")

                Button("Save Preset…") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    showSavePresetPrompt = true
                }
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
                        Button("Capture Noise Print") {
                            sheetError = nil
                            store.errorMessage = nil
                            store.captureNoisePrint()
                            if let err = store.errorMessage {
                                sheetError = err
                            }
                        }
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

            if let err = sheetError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(err)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button { sheetError = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(StudioTheme.recordRed.opacity(0.28))
            }

            // Body: Native Cocoa Plugin View OR Interactive DSP + Parameter Controls (with auto-fallback!)
            if isShowingNativeUI {
                ScrollView([.horizontal, .vertical]) {
                    NativePluginCocoaHostView(
                        pluginId: sheet.pluginId,
                        trackId: sheet.trackId,
                        slotIndex: sheet.slotIndex,
                        handleBox: nativeHandleBox,
                        preferredSize: $nativeSize,
                        loadFailed: $nativeUiFailed
                    )
                    .id("\(sheet.id)_\(nativeViewReloadToken)")
                    .frame(
                        width: max(560, nativeSize.width),
                        height: max(340, nativeSize.height)
                    )
                }
                .frame(
                    minWidth: 560,
                    idealWidth: max(560, min(960, nativeSize.width)),
                    minHeight: 340,
                    idealHeight: max(340, min(680, nativeSize.height))
                )
                .background(StudioTheme.bgVoid)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if nativeUiFailed {
                            HStack(spacing: 8) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(StudioTheme.auditionCyan)
                                Text("This plugin does not expose a native NSView UI — showing calibrated parameter controls.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(StudioTheme.textSecondary)
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }

                        // Generator Duration Control (when no range selected, generates at playhead for this duration!)
                        if usesDurationField {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Duration (seconds)")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                    Spacer()
                                    TextField("Seconds", value: $generatorDuration, format: .number.precision(.fractionLength(2)))
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 90)
                                        .controlSize(.small)
                                }
                                LightroomSlider(
                                    title: "",
                                    value: $generatorDuration,
                                    range: 0.05...60.0,
                                    defaultValue: 5.0,
                                    accent: StudioTheme.auditionCyan,
                                    valueFormatter: { String(format: "%.2f s", $0) },
                                    adjustmentName: "Duration", step: 0.1
                                )
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
                        } else if isGenerator && descriptor?.family != "Nyquist" {
                            Text("The generated audio will replace the selected time range.")
                                .font(.system(size: 12))
                                .foregroundStyle(StudioTheme.textSecondary)
                        }

                        // Interactive Dynamics Transfer Curve for Compressor / Limiter
                        if isCompressorOrLimiter {
                            let isLimiter = sheet.pluginId.contains("Limiter")
                            DynamicsTransferCurveCard(
                                thresholdDb: doubleValues["Threshold"] ?? doubleValues["thresholdDb"] ?? (isLimiter ? -1.0 : -18.0),
                                ratio: isLimiter ? 100.0 : (doubleValues["Ratio"] ?? doubleValues["compressionRatio"] ?? 4.0),
                                kneeDb: doubleValues["KneeWidth"] ?? doubleValues["kneeWidthDb"] ?? (isLimiter ? 1.0 : 6.0),
                                makeupDb: doubleValues["MakeupGain"] ?? doubleValues["makeupGainDb"] ?? doubleValues["makeupTargetDb"] ?? 0.0
                            )
                        }

                        // Interactive Bass/Treble Shelf Visualizer (ONLY on Bass & Treble!)
                        if isBassTrebleEQ {
                            EQResponseVisualizerCard(
                                bassDb: doubleValues["Bass"] ?? 0.0,
                                trebleDb: doubleValues["Treble"] ?? 0.0,
                                gainDb: doubleValues["Gain"] ?? 0.0,
                                title: schema.name ?? "Bass & Treble EQ Curve"
                            )
                        }

                        let params = visibleParams
                        if params.isEmpty && !isGenerator {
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
                        guard let target = store.realtimeRackTargetId else { return }
                        store.addRealtimeEffect(trackId: target, pluginId: sheet.pluginId)
                        dismiss()
                    } label: {
                        Label(store.rackTargetMaster ? "Insert on Master Bus" : "Insert in Track FX", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.realtimeRackTargetId == nil)
                }

                Spacer()

                if isRealtime {
                    Button("Done") {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        if !didCommitOnClose {
                            didCommitOnClose = true
                            commitCurrentRealtimeState()
                            store.rackParamsGeneration &+= 1
                        }
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(descriptor?.effectType == 3 ? "Analyze" : "Apply to Audio") {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        sheetError = nil
                        if isShowingNativeUI && !commitNativeSettings() {
                            sheetError = "Couldn’t read the plug-in controls. No audio was changed."
                            return
                        }
                        if store.applyEffect(pluginId: sheet.pluginId, paramsJson: isShowingNativeUI ? nil : buildParamsJson()) {
                            dismiss()
                        } else {
                            sheetError = store.errorMessage ?? "Effect could not be applied"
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
        .frame(minWidth: 560, idealWidth: max(640, min(980, nativeSize.width)), minHeight: 420, idealHeight: max(540, min(780, nativeSize.height + 140)))
        .onAppear { loadSchema() }
        .onDisappear {
            if isRealtime {
                if !didCommitOnClose {
                    didCommitOnClose = true
                    commitCurrentRealtimeState()
                }
                store.rackParamsGeneration &+= 1
            }
        }
        .alert("Save User Preset", isPresented: $showSavePresetPrompt) {
            TextField("Preset Name", text: $newPresetName)
            Button("Save") { savePreset() }
                .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func commitNativeSettings() -> Bool {
        guard let handle = nativeHandleBox.handle else { return false }
        if let tid = sheet.trackId, let si = sheet.slotIndex {
            return au_plugin_ui_commit_realtime_view(handle, tid, Int32(si))
        }
        return sheet.pluginId.withCString { au_plugin_ui_commit_offline_view(handle, $0) }
    }

    private func switchEditor(_ native: Bool) {
        guard native != useNativeView else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        // Read the outgoing editor while it still owns its view. Build the
        // incoming editor only after the engine has the new parameters.
        if isShowingNativeUI {
            guard commitNativeSettings() else {
                sheetError = "Couldn’t read the plug-in controls."
                return
            }
            loadSchema()
        } else if native {
            guard isRealtime ? commitCurrentRealtimeState() : pushParamsToEngine() else {
                sheetError = "Couldn’t update the plug-in parameters."
                return
            }
        }
        sheetError = nil
        nativeUiFailed = false
        useNativeView = native
    }

    private func loadPreset(_ name: String) {
        guard store.loadEffectPreset(pluginId: sheet.pluginId, preset: name, trackId: sheet.trackId, slotIndex: sheet.slotIndex) else {
            sheetError = "Couldn’t load the preset “\(name)”."
            return
        }
        sheetError = nil
        selectedPreset = name
        loadSchema()
        nativeViewReloadToken &+= 1
    }

    private func savePreset() {
        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != "Factory Defaults", schema.factoryPresets?.contains(name) != true else {
            sheetError = "Choose a name without a slash (/) that isn’t used by a factory preset."
            return
        }
        let committed: Bool
        if isRealtime {
            committed = commitCurrentRealtimeState()
        } else if isShowingNativeUI {
            committed = commitNativeSettings()
        } else {
            committed = pushParamsToEngine()
        }
        guard committed, store.saveEffectPreset(pluginId: sheet.pluginId, preset: name, trackId: sheet.trackId, slotIndex: sheet.slotIndex) else {
            sheetError = "Couldn’t save “\(name)”. Check the effect settings and try again."
            return
        }
        sheetError = nil
        newPresetName = ""
        loadSchema()
        selectedPreset = name
    }

    @discardableResult
    private func commitCurrentRealtimeState() -> Bool {
        guard let tid = sheet.trackId, let si = sheet.slotIndex else { return false }
        if isShowingNativeUI {
            return commitNativeSettings()
        } else {
            return pushParamsToEngine() && store.flushRealtimeParams(trackId: tid, slotIndex: si)
        }
    }

    @ViewBuilder
    private func paramRow(_ p: EffectParamDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch p.type {
            case "bool":
                Toggle(p.displayName, isOn: Binding(
                    get: { boolValues[p.key] ?? p.value?.boolValue ?? false },
                    set: {
                        boolValues[p.key] = $0
                        if isBassTrebleEQ, p.key == "Link Sliders", $0 {
                            LinkedBassTreble.adjust(&doubleValues, changed: p.key)
                        }
                        if isRealtime {
                            pushParamsToEngine()
                            if let tid = sheet.trackId, let si = sheet.slotIndex {
                                store.flushRealtimeParams(trackId: tid, slotIndex: si)
                            }
                        }
                    }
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
                    if opts.isEmpty {
                        Text("—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(StudioTheme.textMuted)
                    } else {
                        Picker("", selection: Binding(
                            get: { intValues[p.key] ?? p.value?.intValue ?? 0 },
                            set: {
                                intValues[p.key] = $0
                                if isRealtime {
                                    pushParamsToEngine()
                                    if let tid = sheet.trackId, let si = sheet.slotIndex {
                                        store.flushRealtimeParams(trackId: tid, slotIndex: si)
                                    }
                                }
                            }
                        )) {
                            ForEach(opts.indices, id: \.self) { idx in
                                Text(opts[idx]).tag(idx)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                        .controlSize(.small)
                    }
                }

            case "int" where p.numericText == true, "double" where p.numericText == true:
                // Nyquist text controls can be unbounded. A linear slider
                // over their full range makes ordinary frequencies unreachable.
                HStack {
                    Text(p.displayName).font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Group {
                        if p.type == "int" {
                            TextField("", value: Binding(
                                get: { intValues[p.key] ?? 0 },
                                set: { intValues[p.key] = $0 }
                            ), format: .number)
                        } else {
                            TextField("", value: Binding(
                                get: { doubleValues[p.key] ?? 0 },
                                set: { doubleValues[p.key] = $0 }
                            ), format: .number)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 120)
                    if let unit = p.unit, !unit.isEmpty { Text(unit) }
                }
            case "int":
                let lo = p.min ?? 0
                let hi = max(lo + 1, min(1_000_000, p.max ?? 100))
                let val = Binding<Double>(
                    get: { Double(intValues[p.key] ?? p.value?.intValue ?? Int(lo)) },
                    set: { intValues[p.key] = Int($0.rounded()); if isRealtime { pushParamsToEngine() } }
                )
                LightroomSlider(
                    title: p.displayName,
                    value: val,
                    range: lo...hi,
                    defaultValue: Double(p.default?.intValue ?? Int(lo)),
                    accent: StudioTheme.auditionBlue,
                    valueFormatter: { "\(Int($0.rounded())) \(p.unit ?? "")".trimmingCharacters(in: .whitespaces) },
                    step: 1, onEditingEnd: {
                        if let tid = sheet.trackId, let si = sheet.slotIndex {
                            store.flushRealtimeParams(trackId: tid, slotIndex: si)
                        }
                    }
                )

            case "string":
                HStack {
                    Text(p.displayName).font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    TextField("", text: Binding(
                        get: { stringValues[p.key] ?? p.value?.stringValue ?? "" },
                        set: { stringValues[p.key] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                    .onSubmit {
                        if isRealtime {
                            pushParamsToEngine()
                            if let tid = sheet.trackId, let si = sheet.slotIndex {
                                store.flushRealtimeParams(trackId: tid, slotIndex: si)
                            }
                        }
                    }
                }

            default: // "double"
                let lo = max(-1_000_000, p.min ?? -48)
                let hi = max(lo + 0.01, min(1_000_000, p.max ?? 48))
                let val = Binding<Double>(
                    get: { doubleValues[p.key] ?? p.value?.doubleValue ?? 0 },
                    set: {
                        doubleValues[p.key] = $0
                        if isBassTrebleEQ, boolValues["Link Sliders"] == true {
                            LinkedBassTreble.adjust(&doubleValues, changed: p.key)
                        }
                        if isRealtime { pushParamsToEngine() }
                    }
                )
                LightroomSlider(
                    title: p.displayName,
                    value: val,
                    range: lo...hi,
                    defaultValue: p.default?.doubleValue ?? 0,
                    accent: StudioTheme.auditionBlue,
                    valueFormatter: { String(format: "%.2f %@", $0, p.unit ?? "").trimmingCharacters(in: .whitespaces) },
                    onEditingEnd: {
                        if let tid = sheet.trackId, let si = sheet.slotIndex {
                            store.flushRealtimeParams(trackId: tid, slotIndex: si)
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(StudioTheme.bgElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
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
        if usesDurationField {
            dict["__duration"] = generatorDuration
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    @discardableResult
    private func pushParamsToEngine() -> Bool {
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
                .foregroundStyle(StudioTheme.textPrimary)
                .scrollContentBackground(.hidden)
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
                    .keyboardShortcut(.cancelAction)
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
        .frame(width: 600)
        .frame(minHeight: 390)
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
                .overlay {
                    if (data.freqs ?? []).count <= 2 {
                        Text("No audio data in selection or project")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        let nyq = (data.sampleRate ?? 48000) * 0.5
                        let u = max(0, min(1, Double(loc.x / max(1, geo.size.width))))
                        let hz = pow(10.0, log10(20.0) + u * (log10(max(100, nyq)) - log10(20.0)))
                        let db = -100.0 * Double(loc.y / max(1, geo.size.height))
                        cursorInfo = String(format: "Cursor: %.1f Hz  |  %.1f dB", hz, db)
                    case .ended:
                        cursorInfo = "Hover over curve to inspect frequency & level"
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

            // Foreground Controls with Direct Editable Start/End Times + Selection Capture!
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Foreground (Speech)").font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Text(result.valid ? String(format: "%.1f dB RMS", result.fgRmsDb) : "—")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.timecodeGreen)
                }
                HStack(spacing: 8) {
                    Text("Start (s)").font(.system(size: 10.5)).foregroundStyle(StudioTheme.textMuted)
                    TextField("0.0", value: $fgT0, format: .number.precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder).frame(width: 72).controlSize(.small)
                    Text("End (s)").font(.system(size: 10.5)).foregroundStyle(StudioTheme.textMuted)
                    TextField("1.0", value: $fgT1, format: .number.precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder).frame(width: 72).controlSize(.small)
                    Spacer()
                    Button("Use Selection") {
                        fgT0 = store.snapshot.selection.t0
                        fgT1 = store.snapshot.selection.t1
                        measure()
                    }
                    .controlSize(.small)
                    .disabled(!store.snapshot.selection.hasTimeRange)
                }
            }
            .padding(10)
            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))

            // Background Controls with Direct Editable Start/End Times + Selection Capture!
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Background (Noise / Music)").font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Text(result.valid ? String(format: "%.1f dB RMS", result.bgRmsDb) : "—")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.auditionBlue)
                }
                HStack(spacing: 8) {
                    Text("Start (s)").font(.system(size: 10.5)).foregroundStyle(StudioTheme.textMuted)
                    TextField("1.0", value: $bgT0, format: .number.precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder).frame(width: 72).controlSize(.small)
                    Text("End (s)").font(.system(size: 10.5)).foregroundStyle(StudioTheme.textMuted)
                    TextField("2.0", value: $bgT1, format: .number.precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder).frame(width: 72).controlSize(.small)
                    Spacer()
                    Button("Use Selection") {
                        bgT0 = store.snapshot.selection.t0
                        bgT1 = store.snapshot.selection.t1
                        measure()
                    }
                    .controlSize(.small)
                    .disabled(!store.snapshot.selection.hasTimeRange)
                }
            }
            .padding(10)
            .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))

            if !result.valid {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(StudioTheme.auditionCyan)
                    Text(store.snapshot.duration > 0
                         ? "Choose two time ranges within the first selected audio track."
                         : "No audio in project to analyze. Import or generate audio first.")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textSecondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
            } else {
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
            }

            HStack {
                Button("Measure") { measure() }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 490)
        .background(StudioTheme.bgPanel)
        .onAppear {
            let dur = store.snapshot.duration
            if store.snapshot.selection.hasTimeRange {
                fgT0 = store.snapshot.selection.t0
                fgT1 = store.snapshot.selection.t1
                bgT0 = fgT1 < dur ? fgT1 : 0
                bgT1 = fgT1 < dur ? dur : fgT0
            } else {
                fgT0 = 0
                fgT1 = dur * 0.5
                bgT0 = dur * 0.5
                bgT1 = dur
            }
            measure()
        }
    }

    private func measure() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        result = ContrastResult()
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
    @State private var bitDepth = 16
    @State private var channels: Int = 2
    @State private var exportMode: Int = 0 // 0=Full Mix, 1=Selection Only, 2=Multiple by Tracks, 3=Multiple by Markers
    @State private var exportError: String? = nil
    @State private var pattern = "{project} - {scope}"
    @State private var presetName = ""
    @State private var presets = DeliveryPreset.read(DeliveryPreset.savedKey)
    @State private var setupComplete = false

    private var preset: DeliveryPreset {
        DeliveryPreset(format: selectedFormat, rate: outputRate, depth: outputDepth, channels: channels,
                       scope: exportMode, pattern: pattern)
    }

    private var name: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var problem: String? {
        if exportMode == 1 && !store.snapshot.selection.hasTimeRange { return "Select a time range for this preset." }
        if exportMode == 4 && store.selectedTrack == nil { return "Choose a track first." }
        return preset.problem(formats: store.exportFormats, projectRate: store.snapshot.sampleRate)
    }

    private func apply(_ value: DeliveryPreset) {
        exportError = value.problem(formats: store.exportFormats, projectRate: store.snapshot.sampleRate)
        guard exportError == nil, (0...4).contains(value.scope) else { return }
        selectedFormat = value.format
        bitDepth = value.depth
        sampleRate = value.rate
        channels = value.channels
        exportMode = value.scope
        pattern = value.pattern
    }

    private func remember(_ folder: URL) {
        preset.rememberLast()
        UserDefaults.standard.set(folder, forKey: DeliveryPreset.folderKey)
    }

    private func updatePreset(_ value: DeliveryPreset?) {
        do {
            presets = try DeliveryPreset.updateNamed(name, value: value)
            if value == nil { presetName = "" }
            exportError = nil
        } catch {
            exportError = "Could not update export presets. Your saved presets were left untouched."
        }
    }

    private var suggestedName: String {
        let ext = store.exportFormats.first(where: { $0.formatId == selectedFormat })?.extensions.first ?? selectedFormat
        let track = store.selectedTrack?.name ?? "Track"
        let label = exportMode == 1 ? "Selection" : (exportMode == 4 ? track : "Mix")
        return preset.filename(project: store.snapshot.projectName, track: track, label: label, ext: ext)
    }

    private var presetsRow: some View {
        HStack {
            Menu("Presets") {
                ForEach(presets.keys.sorted(), id: \.self) { key in
                    Button(key) {
                        if let value = presets[key] { presetName = key; apply(value) }
                    }
                }
            }.fixedSize().disabled(presets.isEmpty)
            TextField("Preset name", text: $presetName)
            Button(presets[name] == nil ? "Save" : "Update") {
                updatePreset(preset)
            }.disabled(name.isEmpty || problem != nil)
            Button {
                updatePreset(nil)
            } label: { Image(systemName: "trash") }.disabled(presets[name] == nil).help("Remove named preset")
        }
    }

    private var exportRates: [Double] {
        store.exportFormats.first { $0.formatId == selectedFormat }?
            .availableRates(projectRate: store.snapshot.sampleRate) ?? [store.snapshot.sampleRate]
    }

    private var outputRate: Double {
        exportRates.min { abs($0 - sampleRate) < abs($1 - sampleRate) } ?? sampleRate
    }

    private var availableDepths: [Int] {
        switch selectedFormat {
        case "WAV", "AIFF": [16, 24, 32]
        case "FLAC": [16, 24]
        default: []
        }
    }

    private var outputDepth: Int { availableDepths.contains(bitDepth) ? bitDepth : 24 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(exportMode == 4 ? "Save Edited Audio As" : "Export Audio", systemImage: "square.and.arrow.up.fill")
                .font(.system(size: 15, weight: .bold))

            if let err = exportError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(err)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer()
                }
                .padding(8)
                .background(StudioTheme.recordRed.opacity(0.28), in: RoundedRectangle(cornerRadius: 6))
            }

            presetsRow
            Form {
                Picker("Export Mode", selection: $exportMode) {
                    Text("Entire Multitrack Mixdown").tag(0)
                    Text("Edited track · \(store.selectedTrack?.name ?? "Choose track")").tag(4)
                    Text(store.snapshot.selection.hasTimeRange ? "Time Selection Only" : "Time Selection Only (No Selection)").tag(1)
                    Text("Export Multiple — One File per Audible Track").tag(2)
                    Text("Export Multiple — Split by Markers / Labels").tag(3)
                }

                Picker("Format", selection: $selectedFormat) {
                    ForEach(store.exportFormats) { format in
                        Text(format.formatId == "FFMPEG" ? "Matroska Audio (.mka)" : format.formatId)
                            .tag(format.formatId)
                    }
                }

                Picker("Sample Rate", selection: Binding(get: { outputRate }, set: { sampleRate = $0 })) {
                    ForEach(exportRates, id: \.self) { r in
                        Text("\(Int(r)) Hz").tag(r)
                    }
                }

                if !availableDepths.isEmpty {
                    Picker("Bit Depth", selection: Binding(get: { outputDepth }, set: { bitDepth = $0 })) {
                        ForEach(availableDepths, id: \.self) { depth in
                            Text(depth == 32 ? "32-bit float" : "\(depth)-bit PCM").tag(depth)
                        }
                    }
                }

                if exportMode != 2 {
                    Picker("Channels", selection: $channels) {
                        Text("Mono (1 ch)").tag(1)
                        Text("Stereo (2 ch)").tag(2)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 220)
            if exportMode != 2 && exportMode != 3 {
                TextField("File name", text: $pattern)
                Text("{project}   {track}   {scope}   {rate}    ·    \(suggestedName)").font(.caption).lineLimit(2)
                if exportMode == 4 {
                    Text("Only this track from its first to last clip, with level, pan, clip mutes, track and master effects. Track mute and solo are ignored. Your project stays open.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(StudioTheme.soloYellow) }

            if store.exportFormats.isEmpty {
                Text("No export formats are available. Restart Audacity Studio and try again.")
                    .font(.caption)
            } else if !store.exportFormats.contains(where: { $0.formatId == "FFMPEG" }) {
                Text("To export M4A, install FFmpeg and restart Studio. AAC and M4A import is built in.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Edit Metadata Tags…") {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        store.showMetadataSheet = true
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { performExport() }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(16)
        .frame(width: 490)
        .frame(minHeight: 360)
        .background(StudioTheme.bgPanel)
        .onAppear {
            guard !setupComplete else { return }
            setupComplete = true
            let intent = store.deliveryIntent
            store.deliveryIntent = .mix
            sampleRate = store.snapshot.sampleRate
            if intent == .editedCopy, let track = store.selectedTrack {
                let (value, warning) = DeliveryPreset.edited(track, formats: store.exportFormats, projectRate: sampleRate)
                apply(value)
                if let warning { exportError = warning }
                return
            }
            if intent == .repeatLast {
                if let value = DeliveryPreset.read(DeliveryPreset.lastKey)["last"] {
                    apply(value)
                    if problem == nil && exportError == nil { DispatchQueue.main.async { performExport() } }
                } else { exportError = "Export audio once to remember your settings." }
                return
            }
            if !store.exportFormats.contains(where: { $0.formatId == selectedFormat }),
               let first = store.exportFormats.first {
                selectedFormat = first.formatId
            }
        }
    }

    private func performExport() {
        exportError = nil
        let rate = outputRate
        let options = availableDepths.isEmpty ? nil : "{\"bitDepth\":\(outputDepth)}"
        if exportMode == 2 || exportMode == 3 {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Export Here"
            if panel.runModal() == .OK, let dir = panel.url {
                let ok = dir.path.withCString { d in
                    selectedFormat.withCString { f in
                        exportMode == 2
                            ? au_export_multiple_by_tracks(d, f, rate, options)
                            : au_export_multiple_by_labels_ex(d, f, rate, Int32(channels), options)
                    }
                }
                if ok {
                    remember(dir)
                    store.statusMessage = "Exported multiple \(selectedFormat) files to \(dir.lastPathComponent)"
                    dismiss()
                } else {
                    let msg = String(cString: au_engine_last_error())
                    exportError = msg.isEmpty ? "Export failed" : msg
                    store.errorMessage = exportError
                }
            }
        } else {
            let panel = NSSavePanel()
            let folder = UserDefaults.standard.url(forKey: DeliveryPreset.folderKey)
            panel.directoryURL = folder
            panel.nameFieldStringValue = folder.map { DeliveryPreset.unique(suggestedName, in: $0).lastPathComponent } ?? suggestedName
            let suffix = (suggestedName as NSString).pathExtension
            if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
            panel.message = exportMode == 1
                ? String(format: "Selected mix · %.3f to %.3f s", store.snapshot.selection.t0, store.snapshot.selection.t1)
                : exportMode == 4 ? "Edited audio · \(store.selectedTrack?.name ?? "")" : "Entire mix"
            if panel.runModal() == .OK, let url = panel.url {
                let sel = store.snapshot.selection
                let selOnly = exportMode == 1
                guard !selOnly || sel.hasTimeRange else {
                    exportError = "Select a time range to export."
                    return
                }
                let ok = url.path.withCString { p in
                    selectedFormat.withCString { f in
                        if exportMode == 4 {
                            return au_export_track(store.selectedTrack?.id ?? -1, p, f, rate, Int32(channels), false, 0, 0, options)
                        }
                        return au_export_audio(p, f, rate, Int32(channels), selOnly, sel.t0, sel.t1, options)
                    }
                }
                if ok {
                    remember(url.deletingLastPathComponent())
                    store.statusMessage = "Exported \(url.lastPathComponent)"
                    dismiss()
                } else {
                    let msg = String(cString: au_engine_last_error())
                    exportError = msg.isEmpty ? "Export failed" : msg
                    store.errorMessage = exportError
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
    @State private var encodingTag: Int = 16 // 8, 16, 24, 32 (int), 33 (float)
    @State private var bigEndian: Bool = false
    @State private var byteOffset: Int = 0
    @State private var importError: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Import Raw Audio Data", systemImage: "doc.badge.gearshape")
                .font(.system(size: 14, weight: .bold))

            if let err = importError {
                Text(err)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.recordRed.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
            }

            Form {
                Picker("Encoding", selection: $encodingTag) {
                    Text("8-bit Unsigned PCM").tag(8)
                    Text("16-bit Signed PCM").tag(16)
                    Text("24-bit Signed PCM").tag(24)
                    Text("32-bit Signed PCM").tag(32)
                    Text("32-bit Float IEEE").tag(33)
                }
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
                    .keyboardShortcut(.cancelAction)
                Button("Choose Raw File…") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    importError = nil
                    guard sampleRate >= 8000 && sampleRate <= 384000 else {
                        importError = "Sample rate must be between 8,000 and 384,000 Hz"
                        return
                    }
                    guard byteOffset >= 0 else {
                        importError = "Start byte offset cannot be negative"
                        return
                    }
                    let bits = (encodingTag == 33) ? 32 : encodingTag
                    let isFloat = (encodingTag == 33)
                    let p = NSOpenPanel()
                    if p.runModal() == .OK, let u = p.url {
                        let ok = u.path.withCString { au_import_raw($0, Int32(channels), sampleRate, Int32(bits), isFloat, bigEndian, Int64(byteOffset)) }
                        if ok {
                            store.refreshSnapshot(invalidateWaveforms: true)
                            store.statusMessage = "Imported raw audio \(u.lastPathComponent)"
                            dismiss()
                        } else {
                            let msg = String(cString: au_engine_last_error())
                            importError = msg.isEmpty ? "Raw import failed" : msg
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 450)
        .frame(minHeight: 340)
        .background(StudioTheme.bgPanel)
    }
}

struct MetadataEditorSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var tags: [String: String] = [:]
    @State private var loaded = false
    @State private var failure: String?
    private let standardKeys = ["ARTIST", "TITLE", "ALBUM", "TRACKNUMBER", "YEAR", "GENRE", "COMMENTS"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Metadata & ID3 Tags Editor", systemImage: "tag.fill")
                .font(.system(size: 14, weight: .bold))
            Form {
                ForEach(standardKeys, id: \.self) { key in
                    // The engine matches tag names case-insensitively and
                    // preserves the spelling from the original import.
                    let field = tags.keys.first { $0.uppercased() == key } ?? key
                    TextField(key.capitalized, text: Binding(
                        get: { tags[field] ?? "" },
                        set: { tags[field] = $0.isEmpty ? nil : $0 }
                    ))
                }
            }
            .formStyle(.grouped)
            .disabled(!loaded)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Metadata") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if store.saveMetadata(tags) {
                        dismiss()
                    } else {
                        failure = store.errorMessage ?? "Could not update metadata."
                    }
                }
                .disabled(!loaded)
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 460, height: 370)
        .background(StudioTheme.bgPanel)
        .onAppear {
            guard let current = store.metadataTags() else {
                failure = "Could not load metadata."
                return
            }
            tags = current
            loaded = true
        }
    }
}

struct MacrosBatchSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var steps: [MacroStepModel] = [
        MacroStepModel(command: "builtin:Normalize", displayName: "Normalize (-1 dB)",
                       paramsJson: #"{"PeakLevel":-1,"ApplyVolume":true}"#),
        MacroStepModel(command: "builtin:Compressor", displayName: "Compressor"),
        MacroStepModel(command: "builtin:Limiter", displayName: "Limiter")
    ]
    @State private var selectedToAdd: String = "builtin:Reverb"
    @State private var logLines: [String] = []
    @State private var batchTask: Task<Void, Never>?
    @State private var fileProgress = 0
    @State private var fileCount = 0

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
            .disabled(batchTask != nil)

            List {
                ForEach(steps) { s in
                    HStack {
                        Text(s.displayName).font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(s.command).font(.system(size: 10, design: .monospaced)).foregroundStyle(StudioTheme.textMuted)
                        Button {
                            steps.removeAll { $0.id == s.id }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 10.5))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                        .help("Remove Step")
                    }
                }
                .onDelete { steps.remove(atOffsets: $0) }
                .onMove { steps.move(fromOffsets: $0, toOffset: $1) }
            }
            .disabled(batchTask != nil)
            .scrollContentBackground(.hidden)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.borderSubtle, lineWidth: 0.5))
            .frame(height: 150)

            if batchTask != nil {
                ProgressView("Processed \(fileProgress) of \(fileCount) files",
                             value: Double(fileProgress), total: Double(fileCount))
            }

            if !logLines.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(logLines.indices, id: \.self) { index in
                            Text(logLines[index])
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(logLines[index].hasPrefix("FAILED") ? StudioTheme.recordRed : StudioTheme.timecodeGreen)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 80)
                .padding(6)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                Button(batchTask == nil ? "Close" : "Stop After Current File") {
                    if let batchTask { batchTask.cancel() } else { dismiss() }
                }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply to Batch Files…") {
                    let hasExport = steps.contains { $0.command.hasPrefix("Export") }
                    if !hasExport {
                        let alert = NSAlert()
                        alert.messageText = "No Export Step in Macro"
                        alert.informativeText = "Batch processing runs on isolated copies of each file. Without an Export step (WAV/FLAC/MP3), processed audio will not be written to disk. Append 'Export as WAV' automatically?"
                        alert.addButton(withTitle: "Append Export WAV & Run")
                        alert.addButton(withTitle: "Cancel")
                        if alert.runModal() == .alertFirstButtonReturn {
                            steps.append(MacroStepModel(command: "ExportWAV", displayName: "Export as WAV"))
                        } else {
                            return
                        }
                    }
                    let p = NSOpenPanel()
                    p.allowsMultipleSelection = true
                    p.allowedContentTypes = [.audio, .data]
                    if p.runModal() == .OK {
                        runMacro(batchPaths: p.urls.map(\.path))
                    }
                }
                .disabled(steps.isEmpty || batchTask != nil)

                Button("Run on Project") { runMacro(batchPaths: nil) }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.auditionCyan)
                    .disabled(steps.isEmpty || batchTask != nil)
            }
        }
        .padding(16)
        .frame(width: 560)
        .frame(minHeight: 420)
        .background(StudioTheme.bgPanel)
        .interactiveDismissDisabled(batchTask != nil)
        .onDisappear { batchTask?.cancel() }
        .onAppear {
            let validIds = Set(store.effects.filter { $0.effectType == 2 }.map(\.id) + ["ExportWAV", "ExportFLAC", "ExportMP3"])
            if !validIds.contains(selectedToAdd) {
                selectedToAdd = store.effects.first(where: { $0.effectType == 2 })?.id ?? "ExportWAV"
            }
        }
    }

    private func runMacro(batchPaths: [String]?) {
        var payload: [[String: Any]] = []
        for step in steps {
            guard let data = step.paramsJson.data(using: .utf8),
                  let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logLines = ["FAILED: Invalid parameters for \(step.displayName)."]
                return
            }
            payload.append(["command": step.command, "params": params])
        }
        guard let mData = try? JSONSerialization.data(withJSONObject: payload),
              let mJson = String(data: mData, encoding: .utf8) else {
            logLines = ["FAILED: Could not read the macro steps."]
            return
        }
        guard let paths = batchPaths else {
            logLines = store.runMacroSteps(mJson, batchFile: nil)
            store.refreshSnapshot(invalidateWaveforms: true)
            return
        }
        guard !paths.isEmpty, batchTask == nil else { return }
        fileCount = paths.count
        fileProgress = 0
        logLines = []
        batchTask = Task { @MainActor in
            // AU3 and native plug-ins require the main thread. Return to the
            // run loop between files rather than sharing a live project with
            // a background thread.
            for path in paths {
                try? await Task.sleep(for: .milliseconds(10))
                guard !Task.isCancelled else {
                    logLines.append("Stopped after \(fileProgress) of \(fileCount) files.")
                    break
                }
                logLines.append(contentsOf: autoreleasepool { store.runMacroSteps(mJson, batchFile: path) })
                fileProgress += 1
            }
            store.refreshSnapshot()
            batchTask = nil
        }
    }
}

struct PreferencesSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var cfg = AudioDeviceConfig()
    @State private var draftOverdub: Bool = true
    @State private var draftNewTrack: Bool = false
    @State private var draftSampleRate: Double = 48000.0
    @State private var scanFeedback: String? = nil
    @State private var hardwareError: String?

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
                        if !cfg.playbackDevice.isEmpty && !store.devices.outputs.contains(where: { $0.name == cfg.playbackDevice }) {
                            Text("\(cfg.playbackDevice) (Disconnected)").tag(cfg.playbackDevice)
                        }
                    }
                    Picker("Input Device", selection: $cfg.recordingDevice) {
                        Text("System Default").tag("")
                        ForEach(store.devices.inputs) { dev in
                            Text("\(dev.name) (\(dev.channels) ch)").tag(dev.name)
                        }
                        if !cfg.recordingDevice.isEmpty && !store.devices.inputs.contains(where: { $0.name == cfg.recordingDevice }) {
                            Text("\(cfg.recordingDevice) (Disconnected)").tag(cfg.recordingDevice)
                        }
                    }
                    let prefRates = Array(Set([16000.0, 22050.0, 24000.0, 32000.0, 44100.0, 48000.0, 88200.0, 96000.0, 192000.0, draftSampleRate])).sorted()
                    Picker("Project Sample Rate", selection: $draftSampleRate) {
                        ForEach(prefRates, id: \.self) { r in
                            Text("\(Int(r)) Hz").tag(r)
                        }
                    }
                    Stepper("Buffer Latency: \(Int(cfg.latencyMs)) ms", value: $cfg.latencyMs, in: 10...500, step: 10)
                    Toggle("Automatic latency compensation", isOn: $cfg.automaticLatencyCompensation)
                    Stepper("Latency Correction: \(Int(cfg.latencyCorrectionMs)) ms", value: $cfg.latencyCorrectionMs, in: -500...500, step: 5)
                        .disabled(cfg.automaticLatencyCompensation)
                    Picker("Recording Channels", selection: $cfg.recordChannels) {
                        Text("1 (Mono)").tag(1); Text("2 (Stereo)").tag(2)
                    }
                }

                Section("Recording & Plugins") {
                    Toggle("Overdub (Play existing tracks while recording)", isOn: $draftOverdub)
                    Toggle("Always record onto a new track", isOn: $draftNewTrack)
                    HStack {
                        Button("Rescan Audio Devices") {
                            guard au_devices_rescan() else {
                                hardwareError = String(cString: au_engine_last_error())
                                return
                            }
                            hardwareError = nil
                            store.reloadCatalogs()
                            scanFeedback = "Found \(store.devices.outputs.count) output, \(store.devices.inputs.count) input devices."
                        }
                        Button("Rescan AU / VST3 / Nyquist Plugins") {
                            _ = au_effects_rescan_plugins()
                            store.reloadCatalogs()
                            scanFeedback = "Loaded \(store.effects.count) effects & plugins."
                        }
                    }
                    if let hardwareError {
                        Text(hardwareError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    } else if let fb = scanFeedback {
                        Text(fb)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.meterGreen)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply & Save") {
                    guard store.saveUserPreferences(devices: cfg, overdub: draftOverdub, newTrack: draftNewTrack) else {
                        let message = String(cString: au_engine_last_error())
                        hardwareError = message.isEmpty ? "Could not save audio preferences." : message
                        return
                    }
                    if abs(draftSampleRate - store.snapshot.sampleRate) > 1.0 {
                        guard au_project_set_rate(draftSampleRate) else {
                            hardwareError = "Preferences saved. The project sample rate could not be changed."
                            return
                        }
                        store.refreshSnapshot()
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionCyan)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 530)
        .frame(minHeight: 460)
        .background(StudioTheme.bgPanel)
        .onAppear {
            cfg = store.deviceConfig
            draftOverdub = store.recordOverdub
            draftNewTrack = store.recordNewTrack
            draftSampleRate = store.snapshot.sampleRate
        }
    }
}

// ============================================================================
// Broadcast ITU-R BS.1770-4 Loudness Analyzer & 1-Click Target Normalizer
// ============================================================================

struct LoudnessAnalyzerSheetView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss

    @State private var result: LoudnessAnalysisResult? = nil
    @State private var useSelection: Bool = true
    @State private var selectedTracksOnly: Bool = false
    @State private var targetLufs: Double = -14.0
    @State private var maxTruePeak: Double = -1.0
    @State private var isBusy: Bool = false
    @State private var hasAppeared: Bool = false
    @State private var feedbackText: String? = nil
    @State private var feedbackIsError: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Broadcast Loudness & True Peak (ITU-R BS.1770-4)", systemImage: "waveform.path.ecg")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 4)
                }
                Button {
                    runMeasure()
                } label: {
                    Label("Re-Measure", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)
            }

            // Scope Toggles
            HStack(spacing: 14) {
                Toggle("Selection only", isOn: $useSelection)
                    .disabled(!store.snapshot.selection.hasTimeRange || isBusy)
                Toggle("Selected tracks only", isOn: $selectedTracksOnly)
                    .disabled(isBusy)
                Spacer()
                if let r = result {
                    Text(String(format: "%d track(s) · %.2fs @ %.0f Hz", r.trackCount, r.durationSec, r.sampleRate))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(StudioTheme.textMuted)
                }
            }
            .onChange(of: useSelection) { _, _ in
                if hasAppeared { runMeasure() }
            }
            .onChange(of: selectedTracksOnly) { _, _ in
                if hasAppeared { runMeasure() }
            }

            // Primary Telemetry Cards
            if let r = result, r.hasSignal {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    metricCard("INTEGRATED", String(format: "%+.2f", r.integratedLufs), "LUFS", accent: StudioTheme.timecodeGreen)
                    metricCard("TRUE PEAK MAX", String(format: "%+.2f", r.truePeakMaxDbtp), "dBTP",
                               accent: r.truePeakMaxDbtp > maxTruePeak ? StudioTheme.recordRed : StudioTheme.auditionCyan)
                    metricCard("LOUDNESS RANGE", String(format: "%.2f", r.loudnessRangeLu), "LU (LRA)", accent: StudioTheme.textPrimary)
                    metricCard("SAMPLE PEAK", String(format: "%+.2f", r.samplePeakMaxDbfs), "dBFS", accent: StudioTheme.textSecondary)
                    metricCard("SHORT-TERM MAX", String(format: "%+.2f", r.shortTermMaxLufs), "LUFS", accent: StudioTheme.textPrimary)
                    metricCard("MOMENTARY MAX", String(format: "%+.2f", r.momentaryMaxLufs), "LUFS", accent: StudioTheme.textPrimary)
                    metricCard("TRUE PEAK L", String(format: "%+.2f", r.truePeakL), "dBTP", accent: StudioTheme.textSecondary)
                    metricCard("TRUE PEAK R", String(format: "%+.2f", r.truePeakR), "dBTP", accent: StudioTheme.textSecondary)
                }

                // Streaming & Broadcast Spec Compliance Badges
                VStack(alignment: .leading, spacing: 6) {
                    Text("PLATFORM COMPLIANCE")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(StudioTheme.textMuted)
                    HStack(spacing: 8) {
                        compliancePill("Spotify / YouTube (-14)", pass: r.compliance.spotifyYoutubePass)
                        compliancePill("Apple / Podcasts (-16)", pass: r.compliance.applePodcastsPass)
                        compliancePill("EBU R128 (-23)", pass: r.compliance.ebuR128Pass)
                        compliancePill("ATSC A/85 (-24)", pass: r.compliance.atscA85Pass)
                    }
                }
            } else {
                Text("No audible audio found in the selected range. Import or generate audio first.")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.textMuted)
                    .frame(maxWidth: .infinity, minHeight: 96)
                    .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
            }

            Divider().overlay(StudioTheme.borderSubtle)

            // Target Normalization Controls
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("ONE-CLICK LOUDNESS NORMALIZATION")
                        .font(.system(size: 10.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    ForEach(LoudnessTargetPreset.allCases) { p in
                        Button(p.shortLabel) {
                            store.loudnessTargetPreset = p
                            targetLufs = p.targetLufs
                            maxTruePeak = p.maxTruePeakDbtp
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            abs(targetLufs - p.targetLufs) < 0.2 ? StudioTheme.auditionBlue : Color.white.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .foregroundStyle(abs(targetLufs - p.targetLufs) < 0.2 ? .white : StudioTheme.textSecondary)
                    }
                }

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Target Loudness")
                                .font(.system(size: 11.5))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Spacer()
                            Text(String(format: "%.1f LUFS", targetLufs))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.timecodeGreen)
                        }
                        Slider(value: $targetLufs, in: -30.0 ... -6.0, step: 0.5)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("True Peak Ceiling")
                                .font(.system(size: 11.5))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Spacer()
                            Text(String(format: "%.1f dBTP", maxTruePeak))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.auditionCyan)
                        }
                        Slider(value: $maxTruePeak, in: -6.0 ... -0.1, step: 0.1)
                    }
                }
            }
            .padding(12)
            .background(StudioTheme.bgVoid.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))

            if let msg = feedbackText {
                Text(msg)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(feedbackIsError ? StudioTheme.recordRed : StudioTheme.meterGreen)
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    isBusy = true
                    feedbackText = nil
                    feedbackIsError = false
                    let target = targetLufs
                    let tp = maxTruePeak
                    let useSel = useSelection
                    let selTracks = selectedTracksOnly
                    DispatchQueue.main.async {
                        let ok = store.normalizeLoudness(
                            targetLufs: target,
                            maxTruePeakDbtp: tp,
                            useSelection: useSel,
                            selectedTracksOnly: selTracks
                        )
                        result = store.analyzeLoudness(useSelection: useSel, selectedTracksOnly: selTracks)
                        if ok, let updated = result {
                            feedbackIsError = false
                            feedbackText = String(format: "Measured %+.2f LUFS · %+.2f dBTP",
                                                  updated.integratedLufs, updated.truePeakMaxDbtp)
                        } else if !ok {
                            feedbackIsError = true
                            feedbackText = store.errorMessage ?? "Loudness normalization failed."
                        }
                        isBusy = false
                    }
                } label: {
                    Label("Normalize to Target LUFS", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.auditionBlue)
                .disabled(isBusy || !(result?.hasSignal ?? false))
            }
        }
        .padding(18)
        .frame(width: 680)
        .frame(minHeight: 510)
        .background(StudioTheme.bgPanel)
        .onAppear {
            useSelection = store.snapshot.selection.hasTimeRange
            targetLufs = store.loudnessTargetPreset.targetLufs
            maxTruePeak = store.loudnessTargetPreset.maxTruePeakDbtp
            hasAppeared = true
            runMeasure()
        }
    }

    private func runMeasure() {
        isBusy = true
        let useSel = useSelection
        let selTracks = selectedTracksOnly
        DispatchQueue.main.async {
            result = store.analyzeLoudness(useSelection: useSel, selectedTracksOnly: selTracks)
            isBusy = false
        }
    }

    private func metricCard(_ label: String, _ val: String, _ unit: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(StudioTheme.textMuted)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(val)
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(accent)
                Text(unit)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
    }

    private func compliancePill(_ title: String, pass: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: pass ? "checkmark.circle.fill" : "minus.circle")
                .font(.system(size: 10.5))
                .foregroundStyle(pass ? StudioTheme.meterGreen : StudioTheme.textMuted)
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(pass ? StudioTheme.textPrimary : StudioTheme.textMuted)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            pass ? StudioTheme.meterGreen.opacity(0.14) : Color.white.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(pass ? StudioTheme.meterGreen.opacity(0.45) : StudioTheme.borderSubtle, lineWidth: 0.5)
        )
    }
}
