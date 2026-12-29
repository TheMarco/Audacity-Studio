import SwiftUI

struct RecordingInputsView: View {
    let store: StudioStore
    @State private var patch: [InputAssignment]
    init(store: StudioStore) {
        self.store = store
        _patch = State(initialValue: store.armedInputs)
    }
    private var capacity: Int { store.inputChannels }
    private var tracks: [TrackModel] { store.snapshot.tracks.filter(\.isWave) }
    private var valid: Bool { InputAssignment.ready(patch, inputs: capacity, tracks: tracks) }
    private var next: Int? {
        let used = Set(patch.flatMap(\.channels))
        return (0..<capacity).first { !used.contains($0) }
    }
    private var summary: String {
        let name = store.deviceConfig.recordingDevice
        return name.isEmpty ? "System input · The device must support all selected channels." :
            "\(name) · \(capacity) input channels"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("Recording Inputs", systemImage: "mic.and.signal.meter").font(.title2.bold())
            Text(summary).foregroundStyle(.secondary)
            HStack {
                Button("Dual Mono") { patch = [.init(first: 0), .init(first: 1)] }.disabled(capacity < 2)
                Button("Four Mono") { patch = (0..<4).map { InputAssignment(first: $0) } }.disabled(capacity < 4)
                Spacer()
                Button("Add Lane", systemImage: "plus") {
                    if let first = next { patch.append(.init(first: first)) }
                }.disabled(next == nil)
            }
            if patch.isEmpty {
                Text("Standard recording uses the microphone and channel settings in Audio Devices. Choose a preset or add a lane to record separate inputs.")
                    .frame(maxWidth: .infinity, minHeight: 105, alignment: .center)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach($patch) { $item in
                            row($item)
                        }
                    }.padding(.trailing, 9)
                }.frame(height: min(245, CGFloat(patch.count * 39)))
            }
            if !valid && !patch.isEmpty {
                Text("Use each input and track once. Make sure all selected channels are available on this device.")
                    .foregroundStyle(.orange)
            }
            Text("Each input uses the same clock. An occupied track or a different sample rate creates a new lane to protect the original. These assignments override the standard channel and New Track settings in this document.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("Reset to Standard") { patch = [] }
                Spacer()
                Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Apply") { store.setRecordInputs(patch); store.activeSheet = nil }
                    .disabled(!patch.isEmpty && !valid).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 585)
    }
    @ViewBuilder private func row(_ binding: Binding<InputAssignment>) -> some View {
        let item = binding.wrappedValue
        HStack {
            Picker("Input", selection: binding.first) {
                ForEach(0..<capacity, id: \.self) { ch in
                    Text(item.width == 1 ? "\(ch + 1)" : "\(ch + 1) + \(ch + 2)").tag(ch)
                        .disabled(ch + item.width > capacity)
                }
                if item.first >= capacity { Text("Unavailable").tag(item.first) }
            }.frame(width: 140)
            Picker("Channels", selection: binding.width) {
                Text("Mono").tag(1)
                Text("Stereo").tag(2).disabled(capacity < 2)
            }.labelsHidden().frame(width: 94)
                .disabled(item.track >= 0)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Picker("Destination", selection: binding.track) {
                Text("New track").tag(Int64(-1))
                ForEach(tracks) { t in Text(t.name).tag(t.id) }
            }.labelsHidden()
                .onChange(of: item.track) { _, id in
                    if let t = tracks.first(where: { $0.id == id }) { binding.wrappedValue.width = t.channels ?? 1 }
                }
            Button { patch.removeAll { $0.id == item.id } } label: { Image(systemName: "minus.circle") }
                .help("Remove assignment")
        }
    }
}
