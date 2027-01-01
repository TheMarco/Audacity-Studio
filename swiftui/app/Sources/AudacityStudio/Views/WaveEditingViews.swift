import SwiftUI
#if canImport(NeuralHub)
import NeuralHub
#endif
import CAudacityEngine

struct WaveSelectionActions: View {
    @Bindable var store: StudioStore
    var body: some View {
        let count = store.waveformSelections.count
        HStack(spacing: 6) {
            if store.selectedTrack?.channels == 2 {
                Picker("Edit channels", selection: $store.editingChannel) {
                    ForEach(WaveChannel.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize().controlSize(.small)
                    .help("Channel for waveform gain, silence, repair and spectral edits. Both channels stay aligned.")
            }
            Menu {
                Button("Play selected ranges") { store.previewSelections() }.disabled(count == 0)
                Button("Next range  ⇥") { _ = store.advanceRange() }.disabled(count < 2)
                Divider()
                ForEach([-24,-12,-6,-3,3,6], id: \.self) { amount in
                    Button(String(format: "Gain %+.0f dB",Double(amount))) {
                        store.changeRangeGain(pow(10,Double(amount)/20), ranges: store.waveformSelections)
                    }.disabled(count == 0 || store.telemetry.hasRecordingTake)
                }
                Button("Silence selected ranges") { store.silenceSelection() }.disabled(count == 0)
                Button("Keep active range only") { store.collectedRanges = [] }.disabled(count < 2)
                Divider()
                Button("Selection Statistics…") { store.activeSheet = .selectionStatistics }
            } label: {
                Label(count > 1 ? "\(count) ranges" : "Ranges", systemImage: "rectangle.split.3x1")
            }.fixedSize().controlSize(.small).guideTarget("silence").help("Command-drag to collect time ranges. Tab cycles through them.")
        }
    }
}

struct OtherRanges: View {
    let ranges: [Range<Double>]
    let start: Double
    let span: Double
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        Canvas { context, _ in
            for range in ranges {
                let lo = max(0, (range.lowerBound-start)/span)
                let hi = min(1, (range.upperBound-start)/span)
                if hi <= lo { continue }
                let path = Path(CGRect(x: lo*width, y: 0, width: max(1,(hi-lo)*width), height: height))
                context.fill(path, with: .color(StudioTheme.auditionCyan.opacity(0.16)))
                context.stroke(path, with: .color(StudioTheme.auditionCyan.opacity(0.54)), lineWidth: 1)
            }
        }.frame(width: width, height: height).allowsHitTesting(false)
    }
}

struct PasteSpecialView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Int32 = 2
    @State private var sourceDB = 0.0
    @State private var bedDB = 0.0
    @State private var convert = false
    @State private var info = AUClipboardInfo()
    @State private var error = ""

    private func fader(_ name: String, _ db: Binding<Double>) -> some View {
        HStack {
            Text(name).frame(width: 90, alignment: .leading)
            Slider(value: db, in: -60...12, step: 0.5)
            Text(db.wrappedValue == -60 ? "Muted" : String(format: "%+.1f dB",db.wrappedValue))
                .monospacedDigit().frame(width: 77, alignment: .trailing)
        }
    }
    private func gain(_ db: Double) -> Double { db == -60 ? 0 : pow(10,db/20) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Paste Special", systemImage: "doc.on.clipboard").font(.title2.bold())
            if info.tracks == 1, let track = store.selectedTrack {
                let rate = track.sampleRate ?? store.snapshot.sampleRate
                let different = rate != info.rate || Int(info.channels) != track.channels
                let selection = store.snapshot.selection
                let start = selection.hasTimeRange ? selection.t0 : store.telemetry.playhead
                let current = store.trackEndTime(track)
                let end = max(current, start) + info.duration
                let after = mode == 0 ? end : max(current,start + info.duration)
                Text("\(track.name) · \(store.formatTime(start))").lineLimit(1)
                Picker("Behavior", selection: $mode) {
                    Text("Insert").tag(Int32(0))
                    Text("Overwrite").tag(Int32(1))
                    Text("Mix").tag(Int32(2))
                }.pickerStyle(.segmented).labelsHidden()
                Text(mode == 0 ? "Shift later audio to make room." : mode == 1 ? "Replace the clipboard duration. Later clips stay in place." : "Blend with the destination. Later clips stay in place.")
                    .foregroundStyle(.secondary)
                fader("Clipboard", $sourceDB)
                if mode == 2 { fader("Destination", $bedDB) }
                Text(String(format: "Clipboard %.3f s    ·    Track end %.3f → %.3f s",info.duration,current,after)).monospacedDigit()
                if different {
                    Toggle("Convert \(Int(info.rate)) Hz, \(info.channels) ch to \(Int(rate)) Hz, \(track.channels ?? 1) ch", isOn: $convert)
                }
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Paste") {
                        if au_paste_special(track.id, start, mode, gain(sourceDB), gain(bedDB), convert) {
                            store.refreshSnapshot(invalidateWaveforms: true)
                            store.seek(to: start + info.duration)
                            dismiss()
                        } else { error = String(cString: au_engine_last_error()) }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled((different && !convert) || store.telemetry.hasRecordingTake)
                }
            } else {
                Text("Copy a range from one audio track and select the destination. Use regular Paste for multiple tracks.")
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 460).onAppear { _ = au_clipboard_info(&info) }
    }
}
