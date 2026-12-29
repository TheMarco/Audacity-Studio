import SwiftUI

/// Keep the audio and its selection editable while choosing a restoration tool.
struct RestorationPanel: View {
    @Bindable var store: StudioStore
    private enum Tool { case clipping, noise, clicks, spectral }
    @State private var tool: Tool = .clipping
    @State private var report: ClippingReport?
    @State private var peak = 0
    @State private var threshold = 95.0
    @State private var headroom = 9.0
    @State private var reduction = 6.0
    @State private var sensitivity = 6.0
    @State private var smoothing = 6.0
    @State private var clickThreshold = 200.0
    @State private var clickWidth = 20.0
    @State private var bandGain = -6.0
    @State private var appliedEdit: (generation: Int, history: Int)?

    var body: some View {
        let range = store.restorationRange
        VStack(spacing: 0) {
            targetHeader(range)
            if let range {
                ScrollView {
                    VStack(spacing: 0) {
                        Button { store.openAudioTools(.speech) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "sparkles").foregroundStyle(StudioTheme.timecodeGreen)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("AI Audio Tools").font(StudioTheme.titleFont)
                                    Text("Clean speech without a noise print")
                                        .font(StudioTheme.captionFont).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.padding(12).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(!range.canProcess || store.telemetry.hasRecordingTake)
                        Divider()
                        Button { store.activeSheet = .repairReview } label: {
                            Label("Review Sounds…", systemImage:"list.bullet.rectangle")
                                .frame(maxWidth:.infinity,alignment:.leading)
                        }.help("Scan this track for defects or find similar noises from a selection")
                            .disabled(store.telemetry.hasRecordingTake).padding(10)
                        Divider()
                        group(.clipping, "Clipping", "Rebuild flattened peaks", "waveform.badge.magnifyingglass") {
                            clipping(range)
                        }
                        group(.noise, "Noise Reduction", "Reduce steady hiss or hum", "waveform") {
                            noise(range)
                        }
                        group(.clicks, "Clicks & Pops", "Clean up crackle or repair one glitch", "bandage") {
                            clicks(range)
                        }
                        group(.spectral, "Spectral Repair", "Isolate a sound by frequency", "rectangle.dashed") {
                            spectral(range)
                        }
                    }
                }
                if store.snapshot.canUndo && appliedEdit?.generation == store.waveformCacheGeneration
                    && appliedEdit?.history == store.snapshot.historyIndex {
                    HStack {
                        Label("Edit applied", systemImage: "checkmark.circle")
                            .foregroundStyle(StudioTheme.timecodeGreen)
                        Spacer()
                        Button("Undo") { store.undo() }
                    }
                    .padding(10).background(StudioTheme.bgHeader)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "waveform").font(.title)
                    Text("Choose a track with audio or import a recording.")
                        .multilineTextAlignment(.center)
                    Button("Import Audio…") { store.importAudioPanel() }
                }
                .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(StudioTheme.captionFont).controlSize(.small)
        .foregroundStyle(StudioTheme.textPrimary)
        .disabled(store.telemetry.hasRecordingTake)
        .onChange(of: range, initial: true) { old, new in
            report = nil
            peak = 0
            if new?.isBand == true && old?.isBand != true { tool = .spectral }
        }
    }

    private func targetHeader(_ range: RestorationRange?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AUDIO RESTORATION").font(StudioTheme.badgeFont)
                .tracking(0.6).foregroundStyle(StudioTheme.textMuted)
            if let track = store.selectedTrack {
                Menu {
                    ForEach(store.snapshot.tracks.filter(\.isWave)) { item in
                        Button(item.name) { store.selectOnlyWaveTrack(item.id) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(StudioTheme.trackColor(track.colorIndex)).frame(width: 7, height: 7)
                        Text(track.name).font(StudioTheme.titleFont).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                }.menuStyle(.borderlessButton).help("Choose the track to restore")
            }
            if let range {
                HStack(spacing: 4) {
                    Text(range.isBand ? "Frequency band" : range.isSelection ? "Selection" : "Entire track")
                    if range.hasAudio {
                        Text("·").foregroundStyle(StudioTheme.textMuted)
                        Text(store.formatTime(range.end - range.start, duration: true))
                            .font(StudioTheme.valueFont)
                    }
                    Spacer(minLength: 0)
                    if range.isSelection {
                        Button("Clear") { store.deselectAll() }
                            .buttonStyle(.link).help("Clear the selection to work on this entire track")
                    }
                }.foregroundStyle(StudioTheme.textSecondary)
                if store.telemetry.recordingPending {
                    hint("Retry or discard the unsaved take before restoring audio.")
                } else if store.telemetry.recording {
                    hint("Stop recording to restore audio.")
                } else if !range.hasAudio || range.samples == 0 {
                    hint("Select audio on this track or clear the selection.")
                } else if range.isBand && tool != .spectral {
                    Button("Use the full frequency range") {
                        let sel = store.snapshot.selection
                        store.setSelection(t0: sel.t0, t1: sel.t1)
                    }.buttonStyle(.link)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.bgHeader)
    }

    private func group<Content: View>(_ kind: Tool, _ title: String, _ detail: String, _ icon: String,
                                      @ViewBuilder controls: () -> Content) -> some View {
        let active = tool == kind
        return VStack(spacing: 0) {
            Divider()
            Button {
                tool = kind
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 18)
                        .foregroundStyle(active ? StudioTheme.timecodeGreen : StudioTheme.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(StudioTheme.titleFont)
                        Text(detail).foregroundStyle(StudioTheme.textMuted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: active ? "chevron.down" : "chevron.right")
                        .font(StudioTheme.badgeFont).foregroundStyle(StudioTheme.textMuted)
                }
                .padding(12).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            if active {
                VStack(alignment: .leading, spacing: 10) { controls() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 14)
            }
        }.background(active ? StudioTheme.bgElevated : StudioTheme.bgPanel)
    }

    @ViewBuilder private func clipping(_ range: RestorationRange) -> some View {
        Button {
            peak = 0
            report = store.scanRestorationRange()
        } label: {
            Label(report == nil ? "Scan for Clipping" : "Scan Again", systemImage: "waveform.path.ecg")
                .frame(maxWidth: .infinity)
        }
        .disabled(!range.canProcess)
        .help("Look for three or more consecutive full-scale samples without changing audio or adding markers.")
        if let report {
            if report.regions.isEmpty {
                hint("No runs of three or more full-scale samples found. Previously lowered audio can still sound clipped.")
            } else {
                peakNavigator(report)
            }
        }
        Divider()
        control("Clip threshold", $threshold, 1...100, unit: "%")
            .help("Start at 95% of the peak level. Lower values treat more of the signal as clipped.")
        control("Headroom", $headroom, 0...30, unit: " dB")
            .help("Lower the whole edit range before rebuilding the peaks. Listen across both ends of the edit.")
        if range.samples < 9 {
            hint("Include clean audio on both sides of the clipped peak.")
        } else {
            hint("Clip Fix lowers the entire \(range.isSelection ? "selection" : "track") by \(Int(headroom)) dB to make room for rebuilt peaks.")
        }
        applyButton("Apply Clip Fix", .clipFix(threshold: Int(threshold), headroom: Int(headroom)),
                    enabled: range.canProcess && range.samples >= 9)
    }

    private func peakNavigator(_ report: ClippingReport) -> some View {
        let regions = report.regions
        let current = min(peak, regions.count - 1)
        func inspect(_ index: Int) {
            peak = index
            store.inspectClipping(regions[index])
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(report.count == 1 ? "1 clipped region" : "\(report.count.formatted()) clipped regions")
                .font(StudioTheme.labelFont).foregroundStyle(StudioTheme.muteOrange)
            if report.count > regions.count { hint("Showing the first \(regions.count). Select a shorter range to scan further.") }
            HStack {
                Button { inspect(current - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(current == 0).accessibilityLabel("Previous clipped region")
                Button {
                    inspect(current)
                } label: {
                    Label(store.formatTime(regions[current].t0), systemImage: "magnifyingglass")
                        .monospacedDigit().frame(maxWidth: .infinity)
                }
                .help("Zoom to this peak without changing the edit range")
                .accessibilityLabel("Inspect clipped region \(current + 1) at \(store.formatTime(regions[current].t0))")
                Button { inspect(current + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(current + 1 >= regions.count).accessibilityLabel("Next clipped region")
            }
        }.padding(8).background(StudioTheme.bgCanvas, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private func noise(_ range: RestorationRange) -> some View {
        let ready = store.snapshot.hasNoiseProfile
        hint("Select a short stretch of background noise with no voice or music.")
        Button(ready ? "Replace Noise Print" : "Capture Noise Print") {
            store.captureNoisePrint(trackID: range.trackID)
        }.disabled(!range.canProcess || !range.isSelection)
        .help("Learn the background noise without changing the recording. Use a print from the same sample rate.")
        if ready {
            Label("Noise print ready", systemImage: "checkmark.circle").foregroundStyle(StudioTheme.timecodeGreen)
            hint("Now select the passage to clean up, or clear the selection for the entire track.")
        }
        Divider()
        control("Reduction", $reduction, 1...48, unit: " dB")
        control("Sensitivity", $sensitivity, 0.1...24, step: 0.1)
            .help("Lower this if words or musical notes start to disappear.")
        control("Smoothing", $smoothing, 0...12, unit: " bands")
            .help("Spread the reduction across neighboring frequency bands to soften isolated tones.")
        applyButton("Reduce Noise", .noiseReduction(amount: Int(reduction), sensitivity: sensitivity,
                                                    smoothing: Int(smoothing)), enabled: ready && range.canProcess)
    }

    @ViewBuilder private func clicks(_ range: RestorationRange) -> some View {
        hint("For repeated clicks, select a passage longer than 4,096 samples. Lower the threshold to catch more clicks.")
        control("Threshold", $clickThreshold, 1...900)
        control("Maximum width", $clickWidth, 4...40, unit: " samples")
            .help("Set the longest click to remove. Try a smaller width if drum hits lose their attack.")
        applyButton("Remove Clicks", .clickRemoval(threshold: Int(clickThreshold), width: Int(clickWidth)),
                    enabled: range.canProcess && range.samples > 4096)
        Divider()
        Text("Repair a single click").font(StudioTheme.titleFont)
        hint(range.isSelection ? "\(range.samples.formatted()) samples selected · 128 maximum" :
                "Zoom in and drag over just the damaged samples. Leave clean audio on at least one side.")
        HStack {
            Button("Zoom In") {
                let center = range.isSelection ? (range.start + range.end) / 2 : store.telemetry.playhead
                store.inspectWaveform(at: min(range.end, max(range.start, center)), span: 1024 / range.rate)
            }
            applyButton("Repair", .repair, enabled: range.canRepair)
        }
    }

    @ViewBuilder private func spectral(_ range: RestorationRange) -> some View {
        Button("Spectral Brush…") { store.activeSheet = .spectralBrush }
            .disabled(!range.hasAudio || store.telemetry.hasRecordingTake)
        let selection = store.snapshot.selection
        let ready = range.isBand && range.hasAudio && range.samples > 0 && selection.f0 < range.rate / 2
        if store.editorMode != .waveform || !store.showSpectralDisplay {
            Button("Show Spectrogram") {
                store.switchEditorMode(.waveform)
                store.showSpectralDisplay = true
            }
        }
        if ready {
            Text(String(format: "%.0f–%.0f Hz", selection.f0, selection.f1))
                .font(StudioTheme.valueFont).foregroundStyle(StudioTheme.timecodeGreen)
        } else {
            hint("Drag a box around the unwanted sound in the spectrogram below the waveform.")
        }
        control("Band gain", $bandGain, -24 ... -1, unit: " dB")
        Button {
            if store.editSpectralBand(gainDB: bandGain) { noteEdit() }
        } label: { Text("Reduce Band").frame(maxWidth: .infinity) }
        .buttonStyle(.borderedProminent).disabled(!ready)
        Button {
            if store.editSpectralBand() { noteEdit() }
        } label: { Text("Spectral Delete").frame(maxWidth: .infinity) }
        .disabled(!ready)
        hint("Only the selected frequencies change. The rest of the track stays in time.")
    }

    private func noteEdit() {
        appliedEdit = (store.waveformCacheGeneration, store.snapshot.historyIndex)
    }

    private func applyButton(_ title: String, _ edit: RestorationEdit, enabled: Bool) -> some View {
        let installed = store.effects.contains { $0.id == edit.plugin }
        return Button {
            if store.restoreAudio(edit) { noteEdit() }
        } label: {
            Text(installed ? title : "\(title) unavailable").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).disabled(!enabled || !installed)
    }

    private func control(_ title: String, _ value: Binding<Double>, _ bounds: ClosedRange<Double>,
                         step: Double = 1, unit: String = "") -> some View {
        let display = String(format: step < 1 ? "%.1f" : "%.0f", value.wrappedValue) + unit
        return VStack(spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(display).font(StudioTheme.valueFont).foregroundStyle(StudioTheme.timecodeGreen)
            }
            // A native stepped slider would draw up to 900 tick marks.
            Slider(value: Binding(get: { value.wrappedValue }, set: {
                value.wrappedValue = ($0 / step).rounded() * step
            }), in: bounds)
                .accessibilityLabel(title).accessibilityValue(display)
        }
    }

    private func hint(_ message: String) -> some View {
        Text(message).foregroundStyle(StudioTheme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}
