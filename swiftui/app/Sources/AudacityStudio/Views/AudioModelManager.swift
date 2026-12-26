import SwiftUI

struct AudioModelManager: View {
    var close: () -> Void
    @State private var current: String?
    @State private var task: Task<Void, Never>?
    @State private var stage = ""
    @State private var fraction = 0.0
    @State private var damaged: Set<String> = []
    @State private var removal: LocalAudioModel?
    @State private var message = ""
    @State private var failed = false
    private let models = LocalAudioModel.all

    private var storage: String {
        let bytes = models.reduce(Int64(0)) { $0 + ($1.installedBytes ?? 0) }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up").font(.title).foregroundStyle(StudioTheme.timecodeGreen)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Model Manager").font(.title2.bold())
                    Text("Download once to work offline. Studio checks each file against its catalog.")
                        .font(StudioTheme.controlFont).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(storage).font(.headline.monospacedDigit())
                    Text("On this Mac").font(StudioTheme.captionFont).foregroundStyle(.secondary)
                }
            }.padding(20).background(StudioTheme.bgHeader)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    group("Speech & timing", stem: false)
                    group("Split Stems", stem: true)
                    if models.isEmpty { Text("The audio model catalog is missing. Install the full Studio app.") }
                }.padding(.horizontal, 20).padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 12) {
                if task != nil {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(stage).font(StudioTheme.controlFont)
                        ProgressView(value: fraction > 0 ? fraction : nil).progressViewStyle(.linear)
                    }
                    Button("Cancel") { task?.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Text(message.isEmpty ? "Model versions are tied to Studio updates. Remove a model to free space." : message)
                        .font(StudioTheme.controlFont).foregroundStyle(failed ? StudioTheme.muteOrange : StudioTheme.textSecondary)
                        .lineLimit(3)
                    Spacer()
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                }
            }.padding(.horizontal, 20).frame(height: 62).background(StudioTheme.bgHeader)
        }
        .frame(width: 714, height: 564)
        .background(StudioTheme.bgCanvas)
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .alert("Remove \(removal?.engine ?? "model")?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { item in
            Button("Remove", role: .destructive) { run(.remove, item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Free \(ByteCountFormatter.string(fromByteCount: item.installedBytes ?? 0, countStyle: .file)) on this Mac. Existing audio stays in your projects. You can download the model again.")
        }
    }

    private func group(_ title: String, stem: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title.uppercased()).font(StudioTheme.badgeFont).tracking(0.8)
                Spacer()
                Text(stem ? "Automatic · Apple Silicon or CPU" : "Local CPU").font(StudioTheme.captionFont)
            }.foregroundStyle(StudioTheme.textMuted).padding(.top, 18).padding(.bottom, 7)
            ForEach(models.filter { $0.isStem == stem }) { item in
                row(item)
                Divider()
            }
        }
    }

    private func row(_ item: LocalAudioModel) -> some View {
        let needsRepair = damaged.contains(item.id) || item.state == .incomplete
        let ready = !needsRepair && item.state == .installed
        return HStack(spacing: 12) {
            Image(systemName: ready ? "checkmark.circle.fill" : needsRepair ? "exclamationmark.circle" : "arrow.down.circle")
                .font(.title3).foregroundStyle(ready ? StudioTheme.timecodeGreen : needsRepair ? StudioTheme.muteOrange : StudioTheme.textMuted)
                .accessibilityLabel(ready ? "Installed" : needsRepair ? "Needs repair" : "Available")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.title).font(.headline)
                    Link(item.engine, destination: item.source).font(StudioTheme.captionFont)
                        .help("Model source · SHA-256 " + item.sha256)
                }
                Text(item.detail).font(StudioTheme.captionFont).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(item.size).font(StudioTheme.valueFont).foregroundStyle(.secondary)
            if current == item.id {
                ProgressView().controlSize(.small).frame(width: 108)
            } else if item.installedBytes != nil {
                HStack(spacing: 7) {
                    Button(ready ? "Verify" : "Repair") { run(ready ? .verify : .install, item) }
                    Button { removal = item } label: { Image(systemName: "trash") }
                        .help("Remove \(item.engine)").accessibilityLabel("Remove \(item.engine)")
                }.frame(width: 108, alignment: .trailing)
            } else {
                Button("Download") { run(.install, item) }
                    .frame(width: 108, alignment: .trailing)
            }
        }
        .padding(.vertical, 11)
        .disabled(task != nil)
    }

    private func run(_ action: LocalAudioModel.Action, _ item: LocalAudioModel) {
        guard task == nil else { return }
        failed = false
        stage = "Preparing \(item.engine)…"
        fraction = 0
        current = item.id
        task = Task { @MainActor in
            defer { current = nil; task = nil }
            do {
                try await item.perform(action) { title, amount in stage = title; fraction = amount }
                damaged.remove(item.id)
                switch action {
                case .install: message = "\(item.engine) is ready to use offline."
                case .verify: message = "\(item.engine) matches this version of Studio."
                case .remove: message = "Removed \(item.engine) from this Mac."
                }
            } catch is CancellationError { message = "Cancelled." }
            catch {
                if action == .verify { damaged.insert(item.id) }
                message = error.localizedDescription
                failed = true
            }
        }
    }
}
