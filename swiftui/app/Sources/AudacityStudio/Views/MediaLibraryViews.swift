import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

struct RecentFilesSheet: View {
    @Bindable var store: StudioStore
    @State private var query = ""
    @State private var project = true
    @State private var notice: String?

    private func locate(_ item: RecentItem) {
        let picker = NSOpenPanel()
        picker.title = "Locate \(item.name)"
        if item.project {
            picker.allowedContentTypes = StudioStore.projectExtensions.compactMap { UTType(filenameExtension: $0) }
        }
        guard picker.runModal() == .OK, let url = picker.url else { return }
        guard store.recents.relocate(item, to: url) else {
            notice = item.project ? "Choose an Audacity project." : "Choose an audio file."
            return
        }
        notice = "Updated location. Open the file when you’re ready."
    }

    private func open(_ item: RecentItem, inTab: Bool = false) {
        guard FileManager.default.fileExists(atPath: item.url.path) else { locate(item); return }
        store.showingRecents = false
        Task { @MainActor in
            await Task.yield()
            if inTab { store.openInTab(item.url) }
            else { store.openFromFinder(item.url) }
        }
    }

    var body: some View {
        let files = store.recents.matches(query, projects: project)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Open Recent", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                Spacer()
                Picker("Show", selection: $project) {
                    Text("Projects").tag(true)
                    Text("Audio").tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 210)
            }
            TextField("Search name or folder", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(files) { item in
                        HStack(spacing: 10) {
                            Button { store.recents.pin(item) } label: {
                                Image(systemName: item.pinned ? "pin.fill" : "pin").foregroundStyle(item.pinned ? Color.yellow : .secondary)
                            }
                            .buttonStyle(.plain).help(item.pinned ? "Unpin" : "Pin")
                            Button { open(item) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).font(.headline).lineLimit(1)
                                    Text(item.folder).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Button { open(item, inTab: true) } label: {
                                Image(systemName: "plus.square.on.square")
                            }.help("Open in New Tab").accessibilityLabel("Open \(item.name) in New Tab")
                            Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                            Menu {
                                Button("Locate…") { locate(item) }
                                Button("Remove from Recent") { store.recents.remove(item) }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More options for \(item.name)")
                        }.padding(10).background(StudioTheme.bgPanel, in: RoundedRectangle(cornerRadius: 6))
                    }
                    if files.isEmpty {
                        Text(query.isEmpty ? "Files you open will appear here." : "No matching files.")
                            .foregroundStyle(.secondary).padding(.top, 90)
                    }
                }
            }.frame(height: 292)
            if let notice { Text(notice).foregroundStyle(.secondary) }
            HStack {
                Button("Clear Unpinned") { store.recents.clear() }
                Spacer()
                Button("Done") { store.showingRecents = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 600)
            .onAppear {
                if !store.recents.items.contains(where: { $0.project }) { project = false }
            }
    }
}

// An AVAudioPlayer owns only the file preview. Setting the source cursor
// never seeks the session transport or creates a project history item.
@MainActor @Observable
private final class SourcePlayer {
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?
    var running = false
    var repeatRange = false
    var cursor = 0.0
    var duration = 0.0
    var markIn = 0.0
    var markOut = 0.0
    var warning: String?

    func load(_ url: URL) {
        stop()
        player = nil
        duration = 0
        markIn = 0
        cursor = 0
        markOut = 0
        warning = nil
        do {
            let file = try AVAudioPlayer(contentsOf: url)
            guard file.duration.isFinite, file.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
            duration = file.duration
            markOut = duration
            player = file
        } catch {
            warning = "Preview unavailable for this format. You can still insert the whole file with Studio’s importer."
        }
    }
    func seek(_ time: Double) {
        cursor = max(0, min(time, duration))
        player?.currentTime = cursor
    }
    func stop() {
        timer?.cancel()
        timer = nil
        player?.pause()
        running = false
    }
    func toggle() {
        guard let player else { return }
        if running { stop(); return }
        if cursor < markIn || cursor >= markOut - 0.001 { seek(markIn) }
        guard player.play() else { warning = "Unable to start audio preview."; return }
        running = true
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { break }
                guard let self else { return }
                cursor = player.currentTime
                if !player.isPlaying || cursor >= markOut {
                    if repeatRange {
                        seek(markIn)
                        if !player.play() { stop(); break }
                    } else {
                        stop()
                        seek(markIn)
                        break
                    }
                }
            }
        }
    }
}

struct MediaPlacementSheet: View {
    @Bindable var store: StudioStore
    let placement: MediaPlacement
    @State private var source = SourcePlayer()
    @State private var index = 0
    @State private var mode = "one"
    @State private var lane: Int64 = -1
    @State private var start = ""
    @State private var problem: String?
    private var files: [URL] { placement.files }
    private var target: Double { Double(start.replacingOccurrences(of: ",", with: ".")) ?? -1 }

    var body: some View {
        @Bindable var preview = source
        VStack(alignment: .leading, spacing: 14) {
            Label("Preview & Insert", systemImage: "waveform.badge.plus").font(.title2.bold())
            if files.count > 1 {
                Picker("Source", selection: $index) {
                    ForEach(files.indices, id: \.self) { n in Text("\(n+1) · \(files[n].lastPathComponent)").tag(n) }
                }.onChange(of: index) { _, n in source.load(files[n]); problem = nil }
            } else {
                Text(files[index].lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
            if source.duration > 0 {
                HStack {
                    Button { source.toggle() } label: { Image(systemName: source.running ? "pause.fill" : "play.fill") }
                        .keyboardShortcut(.space, modifiers: []).accessibilityLabel(source.running ? "Pause file" : "Play file")
                    Slider(value: Binding(get: { source.cursor }, set: { source.seek($0) }), in: 0...source.duration)
                        .accessibilityLabel("Source position")
                    Text(store.formatTime(source.cursor)).monospacedDigit()
                    Toggle("Loop", isOn: $preview.repeatRange).toggleStyle(.button)
                }
                HStack {
                    Button("Set In") { source.markIn = source.cursor; mode = "one" }
                        .disabled(source.cursor >= source.markOut)
                    Text(store.formatTime(source.markIn)).monospacedDigit()
                    Button("Set Out") { source.markOut = source.cursor; mode = "one" }
                        .disabled(source.cursor <= source.markIn)
                    Text(store.formatTime(source.markOut)).monospacedDigit()
                    Spacer()
                    Button("Full File") { source.markIn = 0; source.markOut = source.duration }
                }
            }
            if let warning = source.warning { Text(warning).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Divider()
            if files.count > 1 {
                Picker("Placement", selection: $mode) {
                    Text("Selected File").tag("one")
                    Text("Stack Aligned").tag("stack")
                    Text("In Sequence").tag("sequence")
                }.pickerStyle(.segmented).labelsHidden()
                if mode != "one" { Text("Uses all \(files.count) full files in the order shown.").foregroundStyle(.secondary) }
            }
            Picker("Destination", selection: $lane) {
                Text(mode == "stack" ? "New tracks" : "New track").tag(Int64(-1))
                ForEach(store.snapshot.tracks.filter(\.isWave)) { t in
                    Text((mode == "stack" ? "First file on " : "") + t.name).tag(t.id)
                }
            }
            HStack {
                TextField("Start (seconds)", text: $start).monospacedDigit()
                Button("Playhead") { start = String(store.telemetry.playhead) }
                Button("Start") { start = "0" }
            }
            if let problem { Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { store.placement = nil }.keyboardShortcut(.cancelAction)
                Button(mode == "one" && (source.markIn > 0 || source.markOut < source.duration) ? "Insert Range" : "Insert") {
                    source.stop()
                    let end = mode == "one" && source.markOut < source.duration ? source.markOut : -1
                    problem = store.placeMedia(mode == "one" ? [files[index]] : files, at: target,
                                               on: lane < 0 ? nil : lane, sequence: mode == "sequence",
                                               from: mode == "one" ? source.markIn : 0, to: end)
                    if problem == nil { store.placement = nil }
                }.disabled(!target.isFinite || target < 0 || target >= 86400 || store.telemetry.hasRecordingTake)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 520)
        .onAppear {
            lane = placement.lane ?? -1
            start = String(placement.at)
            mode = placement.preview || files.count == 1 ? "one" : "stack"
            source.load(files[0])
        }
        .onDisappear { source.stop() }
    }
}

struct TimelineFileTarget: DropDelegate {
    var update: (CGPoint?) -> Void
    var accept: ([NSItemProvider], CGPoint) -> Bool

    func dropEntered(info: DropInfo) { update(info.location) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info.location)
        return DropProposal(operation: .copy)
    }
    func dropExited(info: DropInfo) { update(nil) }
    func performDrop(info: DropInfo) -> Bool {
        update(nil)
        return accept(info.itemProviders(for: [.fileURL]), info.location)
    }
}

struct FileLanding: View {
    let label: String
    let height: CGFloat
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle().fill(StudioTheme.timecodeGreen).frame(width: 2, height: height)
            Label(label, systemImage: "waveform").font(StudioTheme.valueFont)
                .lineLimit(1).padding(7).foregroundStyle(.white)
                .background(StudioTheme.auditionBlue.opacity(0.85), in: RoundedRectangle(cornerRadius: 5))
        }.allowsHitTesting(false)
    }
}
