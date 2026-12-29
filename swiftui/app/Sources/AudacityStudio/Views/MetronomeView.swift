import SwiftUI
import CAudacityEngine

struct MetronomeSettings: Codable, Equatable {
    var enabled = false
    var recordingOnly = true
    var bars = 0
    var level = -18.0

    func countDuration(tempo: Double, beats: Int, unit: Int) -> Double {
        Double(bars * beats) * 240 / max(1, tempo) / Double(max(1, unit))
    }

    func configure() -> Bool {
        guard (0...2).contains(bars), (-48 ... -6).contains(level) else { return false }
        return au_metronome_configure(enabled, recordingOnly, Int32(bars), level)
    }
}

extension StudioStore {
    func loadMetronome() {
        if let data = workspaceDefaults.data(forKey: "Studio.metronome"),
           let value = try? JSONDecoder().decode(MetronomeSettings.self, from: data), value.configure() {
            metronome = value
        } else {
            metronome = .init()
            _ = metronome.configure()
        }
    }

    func applyMetronome(_ value: MetronomeSettings) {
        guard value.configure() else { errorMessage = "Check the count-in and click level."; return }
        metronome = value
        workspaceDefaults.set(try? JSONEncoder().encode(value), forKey: "Studio.metronome")
        activeSheet = nil
        statusMessage = "Metronome updated for the next transport start"
    }
}

struct MetronomeView: View {
    let store: StudioStore
    @State private var settings: MetronomeSettings

    init(store: StudioStore) {
        self.store = store
        _settings = State(initialValue: store.metronome)
    }

    var body: some View {
        let tempo = store.snapshot.tempo
        let beats = store.snapshot.timeSigUpper
        let unit = store.snapshot.timeSigLower
        let duration = settings.countDuration(tempo: tempo, beats: beats, unit: unit)
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("Metronome", systemImage: "metronome").font(.title2.weight(.semibold))
                Spacer()
                Text("\(tempo, specifier: "%g") BPM · \(beats)/\(unit)").monospacedDigit().foregroundStyle(.secondary)
            }
            Text("Follows the project tempo. The first beat of each bar is accented.")
                .foregroundStyle(.secondary)
            Divider()
            Toggle("Play a click", isOn: $settings.enabled)
            Picker("Listen during", selection: $settings.recordingOnly) {
                Text("Recording").tag(true)
                Text("Playback and recording").tag(false)
            }.pickerStyle(.segmented).disabled(!settings.enabled)
            Picker("Count before recording", selection: $settings.bars) {
                Text("Off").tag(0)
                Text("1 bar").tag(1)
                Text("2 bars").tag(2)
            }.pickerStyle(.segmented)
            HStack {
                Text("Click level")
                Slider(value: $settings.level, in: -48 ... -6, step: 1).accessibilityLabel("Click level")
                Text("\(Int(settings.level)) dB").monospacedDigit().frame(width: 62, alignment: .trailing)
            }
            if duration > 0 {
                Text("Recording starts after \(duration, specifier: "%.2f") seconds of clicks.")
                    .foregroundStyle(StudioTheme.auditionCyan)
            }
            Text("Applies on the next start. The click goes only to your output device. Use headphones to keep it out of the microphone.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("Reset") { settings = .init() }
                Spacer()
                Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Apply") { store.applyMetronome(settings) }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 465)
    }
}
