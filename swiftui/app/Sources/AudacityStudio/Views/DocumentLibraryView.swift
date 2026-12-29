import SwiftUI
import AVFoundation
import CAudacityEngine

struct DocumentTabs: View {
    @Bindable var store: StudioStore
    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(store.documentOrder, id: \.self) { id in
                            let previous = store.inactiveDocuments[id]
                            let title = previous?.title ?? store.documentName
                            let active = id == store.currentDocument
                            HStack(spacing: 6) {
                                Button { store.activateDocument(id) } label: {
                                    HStack(spacing: 6) {
                                        if previous?.dirty ?? store.snapshot.dirty {
                                            Circle().fill(.orange).frame(width: 6, height: 6).accessibilityLabel("Unsaved")
                                        }
                                        Text(title).lineLimit(1).truncationMode(.middle)
                                    }
                                    .frame(minWidth: 80, maxWidth: 220, alignment: .leading)
                                    .frame(height: 27).contentShape(Rectangle())
                                }.disabled(active).help(title)
                                if active {
                                    Button { store.closeDocument() } label: { Image(systemName: "xmark") }
                                        .help("Close tab (⌘W)").accessibilityLabel("Close \(title)")
                                }
                            }
                            .padding(.horizontal, 10)
                            .background(active ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.04))
                            .overlay(alignment: .bottom) {
                                if active { Rectangle().fill(Color.accentColor).frame(height: 2) }
                            }.id(id)
                        }
                    }
                }.onChange(of: store.currentDocument) { _, id in reader.scrollTo(id) }
            }
            Button { store.openWaveforms() } label: { Image(systemName: "plus") }
                .help("Open recordings in new tabs")
        }
        .padding(.horizontal, 10).buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        .disabled(store.telemetry.hasRecordingTake)
    }
}

struct MatchedPlayer {
    static func end(start: Double, selectionEnd: Double?, current: Double, saved: Double) -> Double {
        min(start + 12, selectionEnd ?? .infinity, current, saved)
    }
    static func levels(_ current: Double, _ saved: Double, dim: Bool) -> (Float,Float) {
        let target = min(current,saved)
        let level: Float = dim ? 0.1 : 1
        guard target > 0.000001 else { return (level,level) }
        return (Float(target/current)*level,Float(target/saved)*level)
    }
    let player: AVAudioPlayer
    let rms: Double
    @MainActor init(start: Double, end: Double, mono: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        guard au_export_audio_ex(url.path, "WAV", 48000, 2, true, false, start, end, "{\"bitDepth\":32}") else {
            throw NSError(domain: "Studio", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: au_engine_last_error())])
        }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.length <= 48000 * 16,
              let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try file.read(into: audio)
        guard let samples = audio.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        var sum = 0.0
        for ch in 0..<Int(audio.format.channelCount) {
            for i in 0..<Int(audio.frameLength) {
                let value = Double(samples[ch][i])
                sum += value * value
            }
        }
        rms = sqrt(sum / Double(max(1, Int(audio.frameLength) * Int(audio.format.channelCount))))
        // Measure the stereo mix before monitor-only changes. Both versions
        // follow the live monitor, including cancellation of opposite polarity.
        if mono && audio.format.channelCount == 2 {
            for i in 0..<Int(audio.frameLength) {
                let value = (samples[0][i]+samples[1][i])*0.5
                samples[0][i] = value
                samples[1][i] = value
            }
            let folded = url.deletingPathExtension().appendingPathExtension("caf")
            defer { try? FileManager.default.removeItem(at: folded) }
            do {
                let output = try AVAudioFile(forWriting:folded,settings:audio.format.settings)
                try output.write(from:audio)
            }
            player = try AVAudioPlayer(data: Data(contentsOf: folded))
        } else {
            player = try AVAudioPlayer(data: Data(contentsOf: url))
        }
        player.numberOfLoops = -1
        player.prepareToPlay()
    }
}

struct DocumentLibraryView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) var dismiss
    @State private var template = true
    @State private var title = ""
    @State private var intro: Int64 = -1
    @State private var entries: [DocumentShelf.Entry] = []
    @State private var query = ""
    @State private var notice = ""
    @State private var confirming: DocumentShelf.Entry?
    @State private var compared: UUID?
    @State private var playingCopy = false
    @State private var a: AVAudioPlayer?
    @State private var b: AVAudioPlayer?
    @State private var levels: (Float,Float) = (1,1)

    private func read() {
        do { entries = try store.documentShelf.entries() }
        catch { notice = error.localizedDescription }
    }
    private func save() {
        stop()
        do {
            try store.documentShelf.save(store, name: title, template: template, intro: intro >= 0 ? intro : nil)
            notice = "Saved “\(title)” on this Mac."
            title = ""
            intro = -1
            query = ""
            read()
        } catch { notice = error.localizedDescription }
    }
    private func stop() {
        if compared != nil { notice = "" }
        a?.stop()
        b?.stop()
        a = nil
        b = nil
        compared = nil
    }
    private func audition(_ copy: Bool) {
        a?.setVolume(copy ? 0 : levels.0,fadeDuration:0.006)
        b?.setVolume(copy ? levels.1 : 0,fadeDuration:0.006)
        playingCopy = copy
    }
    private func open(_ entry: DocumentShelf.Entry, compare: Bool = false) {
        stop()
        let selection = store.snapshot.selection
        let start = selection.hasTimeRange ? selection.t0 : store.telemetry.playhead
        let end = MatchedPlayer.end(start:start,selectionEnd:selection.hasTimeRange ? selection.t1 : nil,
                                    current:store.snapshot.duration,saved:entry.duration)
        guard !compare || end > start else { notice = "Place the playhead inside both versions."; return }
        let original = au_document_current()
        let before = store.snapshot.tracks.count
        let path = store.documentShelf.url(entry)
        do {
            if store.telemetry.playing { store.stopTransport() }
            let current = compare ? try MatchedPlayer(start: start, end: end, mono:store.monitorMono) : nil
            guard store.withNewDocument(title: entry.name, load: { au_document_open_copy(path.path) }) else {
                notice = store.errorMessage ?? "Couldn’t load this copy."
                return
            }
            if let current {
                let result = Result { try MatchedPlayer(start: start, end: end, mono:store.monitorMono) }
                guard store.activateDocument(original, discard: true) else { notice = "Return to the original tab."; return }
                let saved = try result.get()
                let target = min(saved.rms, current.rms)
                levels = MatchedPlayer.levels(current.rms,saved.rms,dim:store.monitorDim)
                current.player.volume = levels.0
                saved.player.volume = 0
                // Start both loops together and crossfade the monitor when
                // switching. Seeking the other file on each press drifts.
                let when = max(current.player.deviceCurrentTime,saved.player.deviceCurrentTime) + 0.08
                guard current.player.play(atTime:when), saved.player.play(atTime:when) else {
                    current.player.stop()
                    saved.player.stop()
                    notice = "Check the playback device, then try again."
                    return
                }
                a = current.player
                b = saved.player
                compared = entry.id
                playingCopy = false
                notice = String(format: "%.3f to %.3f s · %d vs %d tracks · ", start, end, before, entry.tracks)
                    + (target > 0.000001 ? "RMS matched" : "One side silent")
            } else {
                let warnings = missing(entry)
                if !warnings.isEmpty { store.errorMessage = warnings }
                dismiss()
            }
        } catch { notice = error.localizedDescription }
    }

    private func missing(_ entry: DocumentShelf.Entry) -> String {
        let effects = Set(store.effects.map(\.id))
        var items = entry.effects.filter { !effects.contains($0.key) }.values.sorted()
        if !entry.input.isEmpty && !store.devices.inputs.contains(where: { $0.name == entry.input }) {
            items.append(entry.input)
        }
        return items.isEmpty ? "" : "Unavailable on this Mac · " + items.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Session Library").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("Collection", selection: $template) {
                Text("Templates").tag(true)
                Text("Versions").tag(false)
            }.labelsHidden().pickerStyle(.segmented)
                .onChange(of: template) { _, _ in stop(); notice = ""; title = ""; intro = -1 }
            Text(template ? "Keep tracks, levels, markers and effects. Leave out transcripts, video and all audio except the track you choose."
                 : "Open an independent copy or compare the same selection in both versions, up to 12 seconds.")
                .foregroundStyle(.secondary)
            if template {
                Picker("Include audio", selection: $intro) {
                    Text("None").tag(Int64(-1))
                    ForEach(store.snapshot.tracks.filter { $0.isWave && $0.clips?.isEmpty == false }) { t in
                        Text("All audio on \(t.name)").tag(t.id)
                    }
                }
            }
            HStack {
                TextField(template ? "Template name" : "Version name", text: $title)
                Button(template ? "Save Template" : "Save Version", action: save)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Divider()
            TextField("Search this Mac", text: $query)
            let shown = entries.filter { $0.template == template && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if shown.isEmpty {
                        if query.isEmpty {
                            ContentUnavailableView(template ? "No templates yet" : "No versions yet",
                                systemImage:template ? "rectangle.on.rectangle" : "clock.arrow.circlepath",
                                description:Text(template ? "Name this setup above to reuse it in a new session."
                                                          : "Save this mix to compare it with a later edit."))
                        } else {
                            ContentUnavailableView.search(text:query)
                        }
                    }
                    ForEach(shown) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(item.name).font(.headline).lineLimit(1)
                                Spacer()
                                if !template {
                                    Button("Compare") { open(item, compare: true) }
                                }
                                Button(template ? "Use Template" : "Open Copy") { open(item) }
                                Button { confirming = item } label: { Image(systemName: "trash") }
                                    .accessibilityLabel("Delete \(item.name)")
                            }
                            Text(item.summary + " · " + item.date.formatted()).foregroundStyle(.secondary)
                            if !missing(item).isEmpty { Text(missing(item)).foregroundStyle(.orange) }
                            if compared == item.id {
                                HStack {
                                    Button("A · Current") { audition(false) }.disabled(!playingCopy)
                                    Button("B · Saved") { audition(true) }.disabled(playingCopy)
                                    Button("Stop") { stop() }
                                }
                            }
                        }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.frame(height: 260)
            Text(notice).foregroundStyle(.secondary).lineLimit(3)
        }
        .padding(22).frame(width: 610)
        .onAppear { read() }.onDisappear { stop() }
        .onChange(of:query) { _,_ in stop() }
        .alert(item: $confirming) { item in
            Alert(title: Text("Delete “\(item.name)” from this Mac?"),
                  primaryButton: .destructive(Text("Delete")) {
                      stop()
                      do { try store.documentShelf.remove(item); read() }
                      catch { notice = error.localizedDescription }
                  }, secondaryButton: .cancel())
        }
    }
}
