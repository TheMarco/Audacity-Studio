import SwiftUI
import CAudacityEngine

struct TopToolbarView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 10) {
            // 1. Adobe Audition iconic [ Waveform | Multitrack ] mode switcher
            HStack(spacing: 2) {
                modePill(mode: .waveform, icon: "waveform")
                modePill(mode: .multitrack, icon: "rectangle.stack.fill")
            }
            .padding(3)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))

            toolbarDivider

            // 2. Audition Editing Tool Palette
            HStack(spacing: 2) {
                ForEach(EditTool.allCases) { tool in
                    Button {
                        store.activeTool = tool
                        if tool == .spectralBox {
                            store.showSpectralDisplay = true
                        }
                    } label: {
                        Image(systemName: tool.systemImage)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 26, height: 24)
                            .foregroundStyle(store.activeTool == tool ? StudioTheme.bgVoid : StudioTheme.textSecondary)
                            .background(
                                store.activeTool == tool ? StudioTheme.auditionCyan : Color.clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(tool.rawValue) (\(tool.shortcut))")
                }
            }
            .padding(2)
            .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.borderSubtle, lineWidth: 1))

            toolbarDivider

            // 3. Spectral Display Toggle + Crossfade + Quick Track Actions
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        store.showSpectralDisplay.toggle()
                    }
                } label: {
                    Label("Spectral", systemImage: "waveform.path.ecg.rectangle")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .foregroundStyle(store.showSpectralDisplay ? StudioTheme.bgVoid : StudioTheme.textPrimary)
                        .background(
                            store.showSpectralDisplay ? Color(red: 0.96, green: 0.56, blue: 0.16) : StudioTheme.bgElevated,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Toggle Spectral Frequency Display (⇧D)")

                Button {
                    store.crossfadeSelection(equalPower: true)
                } label: {
                    Label("Crossfade", systemImage: "line.diagonal.arrow")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .foregroundStyle(StudioTheme.textPrimary)
                        .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Equal-Power Crossfade Selection / Playhead Boundary")

                Button {
                    store.addWaveTrack(channels: 2)
                } label: {
                    Label("Track", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .foregroundStyle(StudioTheme.textPrimary)
                        .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Add New Stereo Audio Track")
            }

            toolbarDivider

            // 4. Snap, BPM & Time Signature (Pro DAW Grid Controls)
            HStack(spacing: 6) {
                Button {
                    store.snapEnabled.toggle()
                } label: {
                    Image(systemName: "magnet")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(store.snapEnabled ? StudioTheme.auditionCyan : StudioTheme.textMuted)
                        .background(
                            store.snapEnabled ? StudioTheme.auditionCyan.opacity(0.15) : StudioTheme.bgElevated,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(store.snapEnabled ? StudioTheme.auditionCyan.opacity(0.5) : StudioTheme.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Snap to Grid")

                HStack(spacing: 3) {
                    Text("\(Int(store.snapshot.tempo))")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.timecodeGreen)
                    Text("BPM")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(StudioTheme.border, lineWidth: 0.75))
                .contextMenu {
                    ForEach([80, 90, 100, 110, 120, 128, 140, 160], id: \.self) { bpm in
                        Button("\(bpm) BPM") {
                            _ = au_project_set_tempo(Double(bpm))
                            store.refreshSnapshot()
                        }
                    }
                }
                .help("Right-click to change Project Tempo")

                Picker("", selection: $store.timeFormat) {
                    ForEach(TimeDisplayFormat.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 88)
                .controlSize(.small)
            }

            Spacer(minLength: 8)

            // 5. Undo / Redo + Import / Export + Workspace Switcher + Dock Toggles
            HStack(spacing: 6) {
                Button { store.undo() } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.snapshot.canUndo ? StudioTheme.textPrimary : StudioTheme.textMuted)
                .disabled(!store.snapshot.canUndo)
                .help("Undo (⌘Z)")

                Button { store.redo() } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.snapshot.canRedo ? StudioTheme.textPrimary : StudioTheme.textMuted)
                .disabled(!store.snapshot.canRedo)
                .help("Redo (⇧⌘Z)")

                toolbarDivider

                Button { store.importAudioPanel() } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)

                Button { store.showExportSheet = true } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .foregroundStyle(StudioTheme.bgVoid)
                        .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)

                Menu {
                    ForEach(WorkspacePreset.allCases) { preset in
                        Button {
                            store.applyWorkspace(preset)
                        } label: {
                            HStack {
                                Text(preset.rawValue)
                                if store.workspacePreset == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Load Multitrack Demo Session") { store.createStarterSession() }
                    Button("Nyquist Prompt IDE…") { store.showNyquistPromptSheet = true }
                    Button("Macros / Batch Processing…") { store.showMacrosSheet = true }
                    Button("Audio Hardware & Preferences…") { store.showPreferencesSheet = true }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.3.group")
                            .font(.system(size: 11))
                        Text(store.workspacePreset.rawValue)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(StudioTheme.bgElevated, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(StudioTheme.border, lineWidth: 0.75))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { store.showSidebar.toggle() }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(store.showSidebar ? StudioTheme.auditionCyan : StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help("Toggle Left Panels")

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { store.showBottomDock.toggle() }
                } label: {
                    Image(systemName: "rectangle.bottomthird.inset.filled")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(store.showBottomDock ? StudioTheme.auditionCyan : StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help("Toggle Mixer & Meters Dock")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(StudioTheme.bgHeader)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.border).frame(height: 1)
        }
    }

    private func modePill(mode: EditorMode, icon: String) -> some View {
        let active = store.editorMode == mode
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                store.editorMode = mode
                if mode == .waveform { store.showSpectralDisplay = true }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .bold))
                Text(mode.rawValue)
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .foregroundStyle(active ? StudioTheme.bgVoid : StudioTheme.textSecondary)
            .background(active ? StudioTheme.auditionCyan : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(StudioTheme.border)
            .frame(width: 1, height: 20)
    }
}
