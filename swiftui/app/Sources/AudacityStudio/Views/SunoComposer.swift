import SwiftUI

private extension SunoKind {
    var icon: String {
        switch self {
        case .song: "music.mic"
        case .instrumental: "pianokeys"
        case .sound: "waveform"
        case .loop: "repeat"
        }
    }

    var subtitle: String {
        switch self {
        case .song: "Music with vocals"
        case .instrumental: "Music without vocals"
        case .sound: "A short, single sound"
        case .loop: "A repeating beat"
        }
    }

    var heading: String {
        switch self {
        case .song: "Create a song"
        case .instrumental: "Create an instrumental"
        case .sound: "Create a sound effect"
        case .loop: "Create a loop"
        }
    }

    var examples: [(String, String)] {
        switch self {
        case .song: [
            ("Indie pop", "Upbeat indie pop about driving home at sunrise, with bright guitars, a warm lead vocal and a big singalong chorus."),
            ("Acoustic", "A gentle folk song about growing up by the sea. Fingerpicked acoustic guitar, close harmonies and a quiet ending."),
            ("Disco", "A joyful disco track about a last dance, with a bouncing bassline, string stabs and a soulful vocal.")
        ]
        case .instrumental: [
            ("Piano", "Quiet felt piano with soft cello and a slow, reflective melody. Leave space for a voice-over."),
            ("Cinematic", "A tense orchestral build with low strings, distant drums and a soaring brass finale."),
            ("Jazz", "Late-night jazz trio with brushed drums, upright bass and mellow electric piano.")
        ]
        case .sound: [
            ("Rain", "Heavy rain hitting a tin roof, recorded from inside a quiet cabin."),
            ("Footsteps", "Three slow footsteps crunching on fresh snow, close and dry."),
            ("Transition", "A short rising whoosh ending in a soft glassy chime.")
        ]
        case .loop: [
            ("Drums", "A tight breakbeat with a dry snare, punchy kick and slightly swung hats."),
            ("Bass", "A syncopated bass guitar riff with a rounded vintage tone."),
            ("Synth", "A bright pulsing analog synth arpeggio with a subtle echo.")
        ]
        }
    }
}

struct SunoComposer: View {
    let server: MCPServerConfig
    let servers: [MCPServerConfig]
    @Binding var kind: SunoKind
    @Binding var drafts: [SunoKind: SunoDraft]
    let busy: Bool
    let selectServer: (MCPServerConfig) -> Void
    let showTools: () -> Void
    let showResults: () -> Void
    let recentSongs: () -> Void
    let generate: (SunoKind, SunoDraft) -> Void

    @FocusState private var editing: Bool
    private let accent = Color(red: 1, green: 0.56, blue: 0.33)
    private var draft: Binding<SunoDraft> {
        let current = kind
        return Binding(get: { drafts[current] ?? SunoDraft() }, set: { drafts[current] = $0 })
    }
    private var custom: Bool { kind == .song && draft.wrappedValue.customLyrics }
    private var text: Binding<String> { custom ? draft.lyrics : draft.prompt }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .center) {
                            Text(kind.heading).font(.system(size: 23, weight: .semibold))
                            Spacer()
                            if kind == .song {
                                Picker("Lyrics", selection: draft.customLyrics) {
                                    Text("Auto lyrics").tag(false)
                                    Text("My lyrics").tag(true)
                                }
                                .labelsHidden().pickerStyle(.segmented).frame(width: 220)
                            }
                        }
                        promptEditor
                        if custom {
                            field("Music style", hint: "Genre, instruments and vocal style", value: draft.style)
                        } else {
                            examples
                        }
                        Divider()
                        HStack(spacing: 18) {
                            field("Title", hint: "Optional", value: draft.title)
                            if !kind.isShort {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("Target length").font(StudioTheme.titleFont)
                                    Picker("Target length", selection: draft.duration) {
                                        Text("Automatic").tag(Int?.none)
                                        ForEach([15, 30, 60, 90, 120, 180, 240, 300, 360], id: \.self) { seconds in
                                            Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).tag(Optional(seconds))
                                        }
                                    }
                                    .labelsHidden().frame(width: 155, height: 30)
                                }
                            } else if kind == .loop {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("Tempo").font(StudioTheme.titleFont)
                                    Picker("Tempo", selection: draft.tempo) {
                                        Text("Automatic").tag(Int?.none)
                                        ForEach([70, 80, 90, 100, 110, 120, 125, 128, 130, 140, 160, 174], id: \.self) { bpm in
                                            Text("\(bpm) BPM").tag(Optional(bpm))
                                        }
                                    }
                                    .labelsHidden().frame(width: 155, height: 30)
                                }
                            }
                        }
                        Label(kind.isShort ? "Sound effects and loops require Suno Pro or higher."
                              : "Suno uses your default model and saves both versions to your library.",
                              systemImage: kind.isShort ? "info.circle" : "music.note.list")
                            .font(StudioTheme.controlFont)
                            .foregroundStyle(StudioTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30).padding(.vertical, 25)
                }
                Divider()
                footer
            }
        }
        .foregroundStyle(StudioTheme.textPrimary)
        .onChange(of: kind) { _, _ in editing = true }
        .onChange(of: custom) { _, _ in editing = true }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(accent).frame(width: 36, height: 36)
                    .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    if servers.count > 1 {
                        Menu(server.name) {
                            ForEach(servers) { option in
                                Button(option.name) { selectServer(option) }
                            }
                        }
                        .menuStyle(.borderlessButton)
                    } else {
                        Text(server.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        Circle().fill(server.isConnected ? StudioTheme.meterGreen : StudioTheme.soloYellow)
                            .frame(width: 6, height: 6)
                        Text(server.isConnected ? "Connected" : "Check connection")
                            .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 9).padding(.vertical, 14)
            Divider().padding(.bottom, 11)
            Text("CREATE").font(StudioTheme.badgeFont).tracking(0.7)
                .foregroundStyle(StudioTheme.textMuted).padding(.horizontal, 11).padding(.bottom, 3)
            ForEach(SunoKind.allCases, id: \.self) { item in
                if server.cachedTools.contains(where: { $0.name == item.tool }) {
                    Button { kind = item } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon).frame(width: 23)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(kind == item ? accent : StudioTheme.textSecondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.rawValue).font(.system(size: 13, weight: .semibold))
                                Text(item.subtitle).font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).frame(height: 54).contentShape(Rectangle())
                        .background(kind == item ? accent.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(kind == item ? .isSelected : [])
                }
            }
            Spacer()
            if server.cachedTools.contains(where: { $0.name == "library-list" }) {
                Button(action: recentSongs) {
                    Label("Recent songs", systemImage: "music.note.list")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 8)
            } else if let url = URL(string: "https://suno.com/library") {
                Link(destination: url) {
                    Label("Open Suno library", systemImage: "arrow.up.right.square")
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
            Divider()
            Button(action: showTools) {
                HStack {
                    Label("All Suno tools", systemImage: "slider.horizontal.3")
                    Spacer()
                    Image(systemName: "chevron.right").font(StudioTheme.detailFont)
                }
                .padding(10).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(StudioTheme.textSecondary)
        }
        .font(StudioTheme.controlFont)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(width: 228)
        .background(StudioTheme.bgPanel)
    }

    private var promptEditor: some View {
        let value = text
        let limit = custom ? 5000 : (kind.isShort ? 500 : 3000)
        let label = custom ? "Your lyrics" : (kind == .song ? "What should your song sound like?" : "Describe the sound")
        return VStack(alignment: .leading, spacing: 9) {
            Text(label).font(.system(size: 14, weight: .medium))
            VStack(spacing: 2) {
                ZStack(alignment: .topLeading) {
                    if value.wrappedValue.isEmpty {
                        Text(custom ? "Paste or write your verses and chorus here." : "For example, \(kind.examples[0].1.prefix(1).lowercased())\(kind.examples[0].1.dropFirst())")
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 5).allowsHitTesting(false)
                    }
                    TextEditor(text: value)
                        .scrollContentBackground(.hidden).focused($editing)
                        .accessibilityLabel(label)
                }
                .font(.system(size: 15)).lineSpacing(3)
                .frame(height: custom ? 138 : 134)
                HStack {
                    Spacer()
                    Text("\(value.wrappedValue.count) / \(limit)")
                        .font(StudioTheme.detailFont).monospacedDigit()
                        .foregroundStyle(value.wrappedValue.count > limit ? StudioTheme.recordRed : StudioTheme.textMuted)
                }
                .padding(.trailing, 4)
            }
            .padding(12)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(editing ? StudioTheme.auditionBlue : StudioTheme.borderLight))
            .onTapGesture { editing = true }
        }
    }

    private var examples: some View {
        HStack(spacing: 8) {
            Text("Try an idea").font(StudioTheme.controlFont).foregroundStyle(StudioTheme.textSecondary)
            ForEach(kind.examples, id: \.0) { example in
                Button(example.0) {
                    let previous = draft.wrappedValue.prompt
                    if previous.isEmpty || kind.examples.contains(where: { $0.1 == previous }) {
                        draft.wrappedValue.prompt = example.1
                    } else {
                        draft.wrappedValue.prompt = previous + " " + example.1
                    }
                    editing = true
                }
                .help(example.1)
                .controlSize(.regular)
            }
        }
    }

    private func field(_ label: String, hint: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(StudioTheme.titleFont)
            TextField(hint, text: value).textFieldStyle(.plain)
                .accessibilityLabel(label)
                .padding(.horizontal, 9).frame(height: 30)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioTheme.borderLight))
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        let problem = draft.wrappedValue.problem(for: kind)
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("2 versions · Uses Suno credits").font(StudioTheme.titleFont)
                Text(busy ? "Your last request is still in progress." : (problem ?? "Your versions will appear in Results."))
                    .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
            }
            Spacer()
            if busy {
                Button("View progress", action: showResults)
            } else {
                Button {
                    generate(kind, draft.wrappedValue)
                } label: {
                    Label(kind.action, systemImage: "waveform")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.9))
                        .padding(.horizontal, 19).frame(height: 35)
                        .background(accent, in: RoundedRectangle(cornerRadius: 8))

                }
                .buttonStyle(.plain).disabled(problem != nil)
            }
        }
        .padding(.horizontal, 28).frame(height: 75)
        .background(StudioTheme.bgHeader)
    }
}

struct SunoResultActions: View {
    let job: MCPRunJob
    let request: SunoRequest
    let server: MCPServerConfig
    let mcp: MCPClientManager
    let store: StudioStore
    let run: (SunoRequest) -> Void
    @State private var confirmDownload = false

    private var canCheck: Bool {
        job.status != .running && job.sunoClips.contains(where: \.pending) &&
            server.cachedTools.contains { $0.name == "audio-wait" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(job.sunoClips.enumerated()), id: \.element.id) { index, clip in
                SunoSongRow(clip: clip, jobID: job.id, number: index + 1, server: server, mcp: mcp, store: store) {
                    run(.download(clip, confirmed: false))
                }
            }

            if case .download(let clip, _) = request, job.status != .running && job.audioAssets.isEmpty {
                if job.needsDownloadCredit {
                    Button("Use a download credit…") { confirmDownload = true }
                        .alert("Use one Suno download credit?", isPresented: $confirmDownload) {
                            Button("Cancel", role: .cancel) {}
                            Button("Use 1 credit") { run(.download(clip, confirmed: true)) }
                        } message: {
                            Text("This unlocks the song and downloads an MP3 for preview and timeline editing.")
                        }
                } else {
                    Button("Retry download") { run(.download(clip, confirmed: false)) }
                }
            } else if job.status != .running {
                HStack(spacing: 14) {
                    if canCheck {
                        Button("Check progress") { run(.check(job.sunoClips)) }
                    }
                    if let url = URL(string: "https://suno.com/library") {
                        Link("Open Suno library", destination: url)
                    }
                }
            }
        }
        .font(StudioTheme.controlFont)
    }
}
