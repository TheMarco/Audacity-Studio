import SwiftUI

struct RepairRange {
    let samples: Double
    let rate: Double
    let hasAudio: Bool
    var canRepair: Bool { hasAudio && (1...128).contains(samples) }

    init(_ project: ProjectSnapshot) {
        let selection = project.selection
        let waves = project.tracks.filter(\.isWave)
        let selected = waves.filter(\.selected)
        let targets = selected.isEmpty ? waves : selected
        let affected = targets.filter { track in
            track.clips?.contains { $0.start < selection.t1 && $0.end > selection.t0 } == true
        }
        hasAudio = !affected.isEmpty
        rate = max(1, (hasAudio ? affected : targets).compactMap(\.sampleRate).max() ?? project.sampleRate)
        // AU3 rounds the endpoints independently when converting times to samples.
        samples = (selection.t1 * rate).rounded() - (selection.t0 * rate).rounded()
    }

    var advice: String {
        if samples < 1 { return "Zoom in, then drag across just the click or glitch." }
        if !hasAudio { return "Select a damaged spot inside an audio clip." }
        if samples > 128 { return "The selection is too long. Zoom in and select just the damaged samples." }
        return "Leave clean audio beside the selection so Repair can reconstruct it."
    }
}

struct RepairSheet: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        let range = RepairRange(store.snapshot)
        VStack(alignment: .leading, spacing: 14) {
            Label("Repair", systemImage: "waveform").font(.title2.bold())
            Text("Rebuild a short click or glitch from the surrounding audio.")
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(range.samples < 1 ? "No samples selected" :
                         range.samples == 1 ? "1 sample selected" : "\(range.samples.formatted()) samples selected")
                        .fontWeight(.semibold).monospacedDigit()
                    Spacer()
                    Text("128 maximum").foregroundStyle(.secondary)
                }
                Text("At \(range.rate.formatted()) Hz, 128 samples last \(128000 / range.rate, specifier: "%.2f") ms.")
                    .foregroundStyle(.secondary)
            }.padding(12).background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 8))
            Text(range.advice).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Zoom In on Waveform") {
                    let selection = store.snapshot.selection
                    let center = selection.hasTimeRange ? selection.t0 + selection.duration / 2 : store.telemetry.playhead
                    store.inspectWaveform(at: center, span: 1024 / range.rate)
                    dismiss()
                }.disabled(store.selectedTrack?.clips?.isEmpty != false)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Repair Selection") {
                    if store.applyEffect(pluginId: "builtin:Repair") {
                        dismiss()
                    } else {
                        error = store.errorMessage
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!range.canRepair || store.telemetry.hasRecordingTake)
            }
        }
        .padding(20).frame(width: 470).background(StudioTheme.bgPanel)
    }
}
