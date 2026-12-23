import SwiftUI

struct SunoSongRow: View {
    let clip: SunoClip
    let jobID: String
    let number: Int
    let server: MCPServerConfig
    let mcp: MCPClientManager
    let store: StudioStore
    let download: () -> Void
    @State private var embedFailed = false
    @State private var expanded = false

    private var key: SunoStemKey { .init(server: server.id, clip: clip.id) }
    private var player: SunoPlayer { mcp.sunoPlayer }
    private var active: Bool { player.key == key && (player.embeddedJob == nil || player.embeddedJob == jobID) }
    private var showingPlayer: Bool { active && player.embeddedJob == jobID }
    private var title: String { clip.title.isEmpty ? "Version \(number)" : "\(number) · \(clip.title)" }
    private var action: String {
        if active && player.loading { return "Cancel preview" }
        return active && player.playing ? "Pause" : "Play"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if clip.isReady && clip.failure == nil && clip.playerURL != nil {
                    Button {
                        let close = showingPlayer
                        mcp.stopAudition()
                        embedFailed = false
                        if !close { player.showEmbed(key, job: jobID) }
                    } label: {
                        Label(showingPlayer ? "Close player" : "Listen",
                              systemImage: showingPlayer ? "xmark" : "play.fill")
                    }
                    .accessibilityLabel(showingPlayer ? "Close player for \(title)" : "Listen to \(title)")
                } else if clip.isReady && clip.failure == nil {
                    Button { mcp.toggleSunoPreview(clip, server: server) } label: {
                        ZStack {
                            Circle().fill(StudioTheme.auditionBlue)
                            if active && player.loading {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: active && player.playing ? "pause.fill" : "play.fill")
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            }
                        }.frame(width: 30, height: 30).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(action).accessibilityLabel("\(action) \(title)")
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(StudioTheme.titleFont).lineLimit(1)
                    if let message = clip.failure ?? clip.notice ?? (active ? player.error : nil) {
                        Text(message).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.soloYellow)
                    } else if clip.pending || (active && player.loading) {
                        Text(active ? "Loading preview…" : "Preparing audio…")
                            .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                    }
                }
                Spacer()
                if clip.isReady && clip.failure == nil {
                    if server.offersSunoStems {
                        Button {
                            if mcp.stemSessions[key] == nil { mcp.stemSessions[key] = SunoStemSession(key: key) }
                            expanded.toggle()
                        } label: {
                            Label(expanded ? "Hide stems" : "Get stems", systemImage: "waveform.badge.plus")
                        }
                        .disabled(mcp.stemSessions[key]?.busy == true && expanded)
                    }
                    if server.cachedTools.contains(where: { $0.name == "audio-download" }) {
                        Button("Get MP3", action: download).help("Check download availability before using a credit.")
                    }
                }
                if let url = clip.url {
                    Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                        .help("Open in Suno").accessibilityLabel("Open \(title) in Suno")
                }
            }
            if showingPlayer, let url = clip.playerURL {
                if embedFailed {
                    Text("Suno couldn’t load this player. Use the arrow above to open the song in Suno.")
                        .font(StudioTheme.controlFont).foregroundStyle(StudioTheme.soloYellow)
                } else {
                    SunoEmbeddedPlayer(url: url, failed: $embedFailed)
                        .id(url).frame(height: 155).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            if active && player.duration > 0 {
                HStack(spacing: 9) {
                    Text(clock(player.position))
                    Slider(value: Binding(get: { player.position }, set: player.seek), in: 0...max(0.1, player.duration))
                        .accessibilityLabel("Preview position").controlSize(.small)
                    Text(clock(player.duration))
                    Button { player.stop() } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Stop preview")
                }
                .font(StudioTheme.captionFont.monospacedDigit()).foregroundStyle(StudioTheme.textSecondary)
            }
            if expanded, let session = mcp.stemSessions[key] {
                Divider()
                SunoStemControls(clip: clip, session: session, store: store, mcp: mcp)
            }
        }
        .padding(12).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? StudioTheme.auditionBlue.opacity(0.6) : .clear))
    }

    private func clock(_ seconds: Double) -> String {
        let n = Int(seconds)
        return String(format: "%d:%02d", n / 60, n % 60)
    }
}

private struct SunoStemControls: View {
    let clip: SunoClip
    @Bindable var session: SunoStemSession
    let store: StudioStore
    let mcp: MCPClientManager
    @State private var split = SunoSplit.two
    @State private var confirmSplit = false
    @State private var confirmCredit = false

    private var call: SunoStemSession.Call {
        { tool, args in try await mcp.sunoCall(serverId: session.key.server, tool: tool, arguments: args) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if session.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(session.progress.isEmpty ? "Preparing…" : session.progress)
                    Spacer()
                    Button("Stop waiting") { session.cancel() }
                }
                if session.takes.isEmpty { hint("Stopping here won’t cancel a split already started in Suno.") }
            } else if let take = session.current {
                HStack(spacing: 10) {
                    Picker("Take", selection: $session.selectedTake) {
                        ForEach(session.takes) { item in
                            Text("Take \(item.id) · \(item.stems.count) parts").tag(item.id)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 330)
                    Picker("Format", selection: $session.format) {
                        Text("MP3").tag("mp3")
                        Text("WAV").tag("wav")
                    }
                    .labelsHidden().frame(width: 90)
                    Spacer()
                    Button(session.needsCredit ? "Unlock and import…" : "Open in Multitrack") {
                        if session.needsCredit { confirmCredit = true } else { prepare(take, confirmed: false) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.telemetry.hasRecordingTake)
                    .alert("Use one Suno download credit?", isPresented: $confirmCredit) {
                        Button("Cancel", role: .cancel) {}
                        Button("Unlock and import") { prepare(take, confirmed: true) }
                    } message: {
                        Text("This unlocks the song and all its stems. Only the selected take will be added to this session.")
                    }
                }
                hint(take.stems.map(\.name).joined(separator: "  ·  "))
                if let mode = session.mode, take.stems.count < mode.count {
                    Text("Only \(take.stems.count) of \(mode.count) parts are available for this take.")
                        .foregroundStyle(StudioTheme.soloYellow)
                }
                if session.imported.contains(take.id) {
                    hint("This take was already imported. Opening it again adds another copy.")
                } else {
                    hint("Each part starts at 0:00 on its own new track. WAV requires a compatible Suno plan.")
                }
                if store.telemetry.recordingPending { hint("Retry or discard the unsaved take before importing.") }
                else if store.telemetry.recording { hint("Stop recording before importing.") }
            } else {
                HStack {
                    if let mode = session.mode {
                        Text(mode.label).font(StudioTheme.titleFont)
                    } else {
                        Picker("Parts", selection: $split) {
                            ForEach(SunoSplit.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 350)
                    }
                    Spacer()
                    Button(session.groupID != nil ? "Check progress" : session.mode == nil ? "Separate…" : "Retry separation…") {
                        if session.groupID != nil { separate() } else { confirmSplit = true }
                    }
                    .buttonStyle(.borderedProminent)
                    .alert("Separate into \((session.mode ?? split).count) parts?", isPresented: $confirmSplit) {
                        Button("Cancel", role: .cancel) {}
                        Button("Use Suno credits") { separate() }
                    } message: {
                        Text("Suno charges song credits to create two takes. Choose one take to open as separate tracks. Studio will ask before using a download credit.")
                    }
                }
                hint("Suno creates two takes using song credits. Choose a take, then open it in Multitrack.")
            }
            if let message = session.error {
                Text(message).foregroundStyle(StudioTheme.soloYellow).textSelection(.enabled)
            }
        }
        .controlSize(.small)
    }

    private func hint(_ value: String) -> some View {
        Text(value).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
    }

    private func separate() {
        session.run { try await session.separate(session.mode ?? split, clip: clip, call: call) }
    }

    private func prepare(_ take: SunoTake, confirmed: Bool) {
        session.run {
            try await session.prepare(take, confirmed: confirmed, call: call, fetch: SunoStemSession.fetch) { files in
                try store.insertGeneratedTracks(files, title: clip.title.isEmpty ? "Suno" : clip.title,
                                                provider: "Suno", action: "audio-stems-create")
            }
        }
    }
}
