import SwiftUI
#if canImport(NeuralHub)
import NeuralHub
#endif
import AppKit

private struct WindowDragHandle: NSViewRepresentable {
    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Keep the transport centered independently of the variable-width side groups.
struct TopToolbarView: View {
    @Bindable var store: StudioStore

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 1330
            ZStack {
                StudioTheme.bgHeader
                WindowDragHandle()
                HStack(spacing: 0) {
                    editorControls
                    Spacer(minLength: 0)
                    utilities(compact: compact)
                }
                .padding(.horizontal, 12)
                ToolbarTransportCenterView(store: store, telemetry: store.telemetry, compact: compact)
                    .fixedSize()
            }
        }
        .frame(height: 56)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private var editorControls: some View {
        HStack(spacing: 7) {
            ProIconButton(systemName: "square.and.arrow.down", size: 30, iconSize: 14,
                          helpText: "Import Audio (⇧⌘I)") { store.importAudioPanel() }
                .guideTarget("import")
                .disabled(store.telemetry.hasRecordingTake)
            HStack(spacing: 1) {
                modeButton(.waveform, icon: "waveform", shortcut: "⌘1").guideTarget("waveform")
                modeButton(.multitrack, icon: "rectangle.stack", shortcut: "⌘2").guideTarget("multi")
            }
            .padding(2)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
            HStack(spacing: 0) {
                ProIconButton(systemName: "arrow.uturn.backward", helpText: "Undo (⌘Z)") { store.undo() }.guideTarget("undo")
                    .disabled(!store.canUndoAudio)
                ProIconButton(systemName: "arrow.uturn.forward", helpText: "Redo (⇧⌘Z)") { store.redo() }.guideTarget("redo")
                    .disabled(!store.canRedoAudio)
            }
        }
    }

    private func modeButton(_ mode: EditorMode, icon: String, shortcut: String) -> some View {
        let selected = store.editorMode == mode
        return Button { store.switchEditorMode(mode) } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(mode.rawValue)
            }
            .font(StudioTheme.controlFont)
            .foregroundStyle(selected ? .white : StudioTheme.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(selected ? Color(white: 0.27) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(mode.rawValue) Editor (\(shortcut))")
    }

    private func panel(_ icon: String, _ active: Bool, _ help: String, action: @escaping () -> Void) -> some View {
        ProIconButton(systemName: icon, isActive: active, activeColor: StudioTheme.bgControl,
                      size: 28, iconSize: 14, helpText: help, action: action)
    }

    private func utilities(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Menu {
                WorkspaceMenuItems(store: store)
                Divider()
                Button(store.panelsHidden ? "Restore Panels" : "Focus Editor") { store.toggleEditorFocus() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.3.group")
                    if !compact { Text("Workspace") }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Workspaces")
            .help("Workspace · \(store.workspaceName)")

            HStack(spacing: 1) {
                panel("sidebar.left", store.sidebarVisible, "Toggle Sidebar (⌥⌘S)") { store.toggleSidebar() }
                panel("rectangle.bottomthird.inset.filled", store.dockVisible, "Toggle Bottom Panel") { store.toggleDock() }
                panel("sidebar.right", store.inspectorVisible, "Toggle Inspector (⌥⌘I)") { store.toggleInspector() }
            }
            .padding(2)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))

            let running = store.mcpClient.jobs.filter { $0.status == .running }.count
            let listening = store.localMCPServer.isRunning
            Menu {
                Button("Load Multitrack Demo Session") { store.createStarterSession() }
                Button("Nyquist Prompt IDE…") { store.showNyquistPromptSheet = true }
                Button("Macros & Batch Processing…") { store.showMacrosSheet = true }
                Button("Audio Hardware & Preferences…") { store.showPreferencesSheet = true }
                Divider()
                Button("AI Audio Tools…") { store.openAudioTools(.speech) }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
                Button("Model Manager…") { store.activeSheet = .audioModels }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("AI & MCP Studio…") { store.showMCPStudioSheet = true }
                Button("Agent Hub…") { store.showAgentHubSheet = true }
                if listening || running > 0 {
                    Divider()
                    if listening { Text("Listening on port \(store.localMCPServer.port)") }
                    if running > 0 { Text("Running jobs: \(running)") }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 27, height: 26)
                    .overlay(alignment: .topTrailing) {
                        if listening || running > 0 {
                            Circle().fill(running > 0 ? StudioTheme.auditionBlue : StudioTheme.meterGreen)
                                .frame(width: 6, height: 6)
                        }
                    }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More tools").guideTarget("tools")
            .accessibilityValue("\(running) running jobs\(listening ? ", listening" : "")")
            .help("More tools · Audio preferences, macros, AI and Agent Hub")
            #if canImport(NeuralHub)
            ProIconButton(systemName: "questionmark.circle", size: 28, iconSize: 15,
                          helpText: "Ask Audacity Studio") { store.help.open() }
                .guideTarget("help")
                .accessibilityLabel("Ask Audacity Studio")
                .disabled(store.hasOpenSheet)
            #endif
            Button { store.showExportSheet = true } label: {
                Label("Export", systemImage: "square.and.arrow.up")
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .foregroundStyle(.white)
                    .background(StudioTheme.actionBlue, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(store.telemetry.hasRecordingTake)
            .opacity(store.telemetry.hasRecordingTake ? 0.5 : 1)
            .help("Export Audio (⇧⌘E)").guideTarget("export")
        }
        .font(StudioTheme.controlFont)
        .foregroundStyle(StudioTheme.textPrimary)
    }
}

/// Transport buttons observe playback state independently of the live display.
private struct ToolbarTransportCenterView: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            // Flat Transport Controls
            HStack(spacing: 2) {
                ProIconButton(systemName: "backward.end.fill", size: 30, iconSize: 13, helpText: "Return to Start (Home / J)") {
                    store.jumpToStart()
                }
                .guideTarget("home")
                ProIconButton(systemName: "stop.fill", size: 30, iconSize: 13, helpText: "Stop") {
                    store.stopTransport()
                }
                .guideTarget("stop")
                ProIconButton(
                    systemName: (telemetry.playing && !telemetry.paused) ? "pause.fill" : "play.fill",
                    isActive: telemetry.playing && !telemetry.paused,
                    activeColor: StudioTheme.meterGreen,
                    size: 32,
                    iconSize: 15,
                    helpText: "Play / Pause (Space)"
                ) {
                    store.togglePlayPause()
                }
                .guideTarget("play")
                .disabled(telemetry.recordingPending)
                ProIconButton(
                    systemName: "record.circle.fill",
                    isActive: telemetry.recording && telemetry.countInSeconds == 0,
                    activeColor: StudioTheme.recordRed,
                    inactiveColor: StudioTheme.recordRed,
                    size: 30,
                    iconSize: 15,
                    helpText: "Record (⇧⌘R) · Right-click for inputs and metronome"
                ) {
                    store.toggleRecord()
                }
                .guideTarget("record")
                .disabled(telemetry.recordingPending)
                .contextMenu {
                    Button("Punch Recording & Loop Takes…") { store.activeSheet = .punchRecording }
                        .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                    Button("Choose Takes…") { store.activeSheet = .takeEditor }
                        .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake || (store.selectedClip?.takeFolders ?? 0) == 0)
                    Button("Metronome & Count-In…") { store.activeSheet = .metronome }
                        .disabled(telemetry.hasRecordingTake)
                    Button("Recording Inputs…") { store.activeSheet = .recordingInputs }
                        .disabled(telemetry.hasRecordingTake)
                }
                ProIconButton(
                    systemName: "repeat",
                    isActive: store.loopEnabled,
                    activeColor: StudioTheme.auditionBlue,
                    size: 30,
                    iconSize: 13,
                    helpText: "Loop Playback (L)"
                ) {
                    store.setLoopEnabled(!store.loopEnabled)
                }
                .guideTarget("loop")
                ProIconButton(
                    systemName: "mic.fill",
                    isActive: telemetry.monitoring,
                    activeColor: StudioTheme.muteOrange,
                    size: 30,
                    iconSize: 13,
                    helpText: "Input Monitoring"
                ) {
                    store.toggleMonitoring()
                }
            }

            TransportDisplay(store: store, compact: compact)
        }
    }
}

struct WorkspaceCommands: Commands {
    let store: StudioStore

    var body: some Commands {
        CommandMenu("Workspace") {
            Group {
                Button(store.panelsHidden ? "Restore Panels" : "Focus Editor") { store.toggleEditorFocus() }
                    .keyboardShortcut("0", modifiers: [.command, .option])
                Button(store.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { store.toggleSidebar() }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                Button(store.inspectorVisible ? "Hide Inspector" : "Show Inspector") { store.toggleInspector() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                Button("Show Effects Rack") { store.revealSidebar(.effects) }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                Button("Toggle Mixer") { store.toggleDock(.mixer) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Toggle Meters & Scope") { store.toggleDock(.analysis) }
                    .keyboardShortcut("4", modifiers: .command)
                Divider()
                Menu("Navigate") {
                    Button("Previous Audio Track") { store.navigateTrack(by: -1) }
                        .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    Button("Next Audio Track") { store.navigateTrack(by: 1) }
                        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    Divider()
                    Button("Previous Clip") { store.navigateClip(by: -1) }
                        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                    Button("Next Clip") { store.navigateClip(by: 1) }
                        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                }
                .disabled(store.telemetry.hasRecordingTake)
                Divider()
                WorkspaceMenuItems(store: store)
            }
            .disabled(store.hasOpenSheet)
        }
    }
}

struct WorkspaceMenuItems: View {
    let store: StudioStore

    var body: some View {
        ForEach(WorkspacePreset.allCases) { preset in
            Button { store.applyWorkspace(preset) } label: {
                workspaceLabel(preset.rawValue)
            }
        }
        if !store.customWorkspaces.isEmpty {
            Divider()
            ForEach(store.customWorkspaces, id: \.self) { name in
                Button { store.applyCustomWorkspace(name) } label: { workspaceLabel(name) }
            }
        }
        Divider()
        Group {
            Button("Save Workspace As…") { store.activeSheet = .workspace(.create) }
            Button("Update “\(store.workspaceName)”") { store.saveWorkspace(startup: false) }
            Button("Save “\(store.workspaceName)” as Startup") { store.saveWorkspace() }
        }
        .disabled(store.isEditorFocused || store.showingStartPage)
        if store.customWorkspace != nil {
            Button("Rename Workspace…") { store.activeSheet = .workspace(.rename) }
            Button("Delete Workspace…") { store.activeSheet = .workspace(.delete) }
        } else {
            Button("Reset \(store.workspaceName) Layout") { store.resetWorkspace() }
        }
    }

    @ViewBuilder
    private func workspaceLabel(_ name: String) -> some View {
        if store.workspaceName == name { Label(name, systemImage: "checkmark") }
        else { Text(name) }
    }
}

struct WorkspaceDialog: View {
    let store: StudioStore
    let action: WorkspaceAction
    @State private var draft = ""
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let deleting = action == .delete
        let renaming = action == .rename
        let valid = store.validWorkspaceName(draft, renaming: renaming) != nil
        VStack(alignment: .leading, spacing: 14) {
            Text(deleting ? "Delete “\(store.workspaceName)”?" : (renaming ? "Rename Workspace" : "Save Workspace As"))
                .font(.headline)
            if deleting {
                Text("The current panels and project will stay open.")
            } else {
                TextField("Workspace name", text: $draft)
                    .focused($editing)
                    .onAppear {
                        if renaming { draft = store.workspaceName }
                        editing = true
                    }
                Text(!draft.isEmpty && !valid && draft != store.customWorkspace
                     ? "Choose a unique name of up to 48 characters."
                     : "Saves your panels, grid, time format and spectral display on this Mac.")
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(deleting ? "Delete" : (renaming ? "Rename" : "Save"),
                       role: deleting ? .destructive : nil) {
                    switch action {
                    case .create: store.createWorkspace(draft)
                    case .rename: store.renameWorkspace(draft)
                    case .delete: store.resetWorkspace()
                    }
                    dismiss()
                }
                .disabled(!deleting && !valid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 376)
    }
}
