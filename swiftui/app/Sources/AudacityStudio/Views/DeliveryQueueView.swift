import SwiftUI
import AppKit

struct DeliveryQueueView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [DeliverySource] = []
    @State private var presets = DeliveryPreset.read(DeliveryPreset.savedKey)
    @State private var selected: Set<String> = ["mix"]
    @State private var outputs: Set<String> = []
    @State private var items: [DeliveryItem] = []
    @State private var folder: URL?
    @State private var revision = 0
    @State private var initial = ProjectSnapshot()
    @State private var running = false
    @State private var stop = false
    @State private var status = ""

    private var changed: Bool {
        initial.path != store.snapshot.path || revision != store.waveformCacheGeneration ||
        initial.historyIndex != store.snapshot.historyIndex || initial.tracks != store.snapshot.tracks ||
        initial.masterRack != store.snapshot.masterRack || initial.masterGainDb != store.snapshot.masterGainDb ||
        initial.buses != store.snapshot.buses || initial.sampleRate != store.snapshot.sampleRate
    }
    private var failed: Bool { items.contains { $0.error != nil } }
    private func checked(_ id: String, _ ids: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { ids.wrappedValue.contains(id) }, set: { enabled in
            if enabled { ids.wrappedValue.insert(id) } else { ids.wrappedValue.remove(id) }
            items = []
        })
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
            var used = Set<String>()
            for i in items.indices where !items[i].complete {
                items[i].url = DeliveryPreset.unique(items[i].url.lastPathComponent, in: url, used: used)
                used.insert(items[i].url.lastPathComponent.lowercased())
            }
        }
    }
    private func prepare() {
        if folder == nil { chooseFolder() }
        guard let folder else { return }
        let recipes = outputs.sorted().compactMap { presets[$0] }
        for preset in recipes {
            if let problem = preset.problem(formats: store.exportFormats, projectRate: initial.sampleRate) {
                status = problem
                return
            }
        }
        items = DeliveryItem.plan(sources: sources.filter { selected.contains($0.id) },
                                  presets: recipes, project: initial.projectName, folder: folder, formats: store.exportFormats)
        status = "Check names before rendering. Existing files get a new version."
    }
    private func render(failedOnly: Bool) {
        running = true
        stop = false
        Task { @MainActor in
            defer { running = false }
            for i in items.indices where !items[i].complete && (!failedOnly || items[i].error != nil) {
                if stop || changed { break }
                status = "Rendering \(i + 1) of \(items.count) · \(items[i].url.lastPathComponent)"
                await Task.yield()
                if stop || changed { break }
                // The Audacity export registry runs on the main thread. Yield between files.
                var current = items[i]
                current.render()
                items[i] = current
                try? await Task.sleep(for: .milliseconds(20))
            }
            status = "\(items.filter(\.complete).count) of \(items.count) saved"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Render Queue", systemImage: "square.stack.3d.up").font(.title2.bold())
            Text("Each source uses each checked preset. The source sets the range. Stems include muted tracks, pad to a common length and include track and master effects. Mix and chapters follow solo and mute.")
                .font(.callout).foregroundStyle(.secondary)
            if items.isEmpty {
                HStack(alignment: .top) {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Sources").bold()
                            Spacer()
                            Button("All") { selected = Set(sources.map(\.id)) }
                            Button("None") { selected = [] }
                        }
                        List(sources) { row in
                            Toggle(isOn: checked(row.id, $selected)) {
                                Text((row.track != nil ? "Stem · " : row.id.hasPrefix("chapter") ? "Chapter · " : "") + row.label)
                                Text(String(format: "%.3f to %.3f s", row.start, row.end)).font(.caption.monospacedDigit())
                            }
                        }
                    }
                    VStack(alignment: .leading) {
                        Text("Output presets").bold()
                        List(presets.keys.sorted(), id: \.self) { key in
                            if let recipe = presets[key] {
                                Toggle(isOn: checked(key, $outputs)) {
                                    Text(key)
                                    Text("\(recipe.format) · \(Int(recipe.rate)) Hz · \(recipe.channels) ch").font(.caption)
                                }
                            }
                        }
                    }
                }
            } else {
                List(items) { item in
                    HStack {
                        Image(systemName: item.complete ? "checkmark.circle.fill" : item.error == nil ? "circle" : "exclamationmark.triangle")
                        VStack(alignment: .leading) {
                            Text(item.url.lastPathComponent)
                            if let error = item.error { Text(error).foregroundStyle(.orange) }
                        }.help(item.url.path)
                        Spacer()
                        Text(item.source.label)
                        Text(String(format: "%.3f s", item.source.end - item.source.start)).monospacedDigit()
                    }
                }
            }
            Text(changed ? "The session changed. Open a fresh queue to avoid mixing revisions." : status)
                .lineLimit(3).foregroundStyle(changed ? Color.orange : .secondary)
            HStack {
                Button("Folder…") { chooseFolder() }.disabled(running)
                Text(folder?.path ?? "No destination chosen").truncationMode(.middle).lineLimit(1)
                Spacer()
                if running {
                    Button("Stop after file") { stop = true }
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    if items.isEmpty {
                        let count = selected.count * outputs.count
                        Button(count == 1 ? "Review 1 file" : "Review \(count) files") { prepare() }
                            .disabled(changed || selected.isEmpty || outputs.isEmpty).buttonStyle(.borderedProminent)
                    } else {
                        Button("New queue") { items = []; status = "" }.disabled(changed)
                        if failed { Button("Retry failed") { render(failedOnly: true) }.disabled(changed) }
                        Button("Render pending") { render(failedOnly: false) }
                            .disabled(changed || items.allSatisfy(\.complete)).buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .frame(width: 700, height: 500).padding(20)
        .interactiveDismissDisabled(running)
        .onAppear {
            initial = store.snapshot
            revision = store.waveformCacheGeneration
            sources = DeliverySource.sources(in: initial)
            selected = Set(sources.prefix(1).map(\.id))
            var key = "Studio WAV 24"
            while presets[key] != nil { key += " ·" }
            presets[key] = DeliveryPreset(rate: store.snapshot.sampleRate)
            outputs = [key]
        }
    }
}
