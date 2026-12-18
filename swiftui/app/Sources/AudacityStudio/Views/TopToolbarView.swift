import SwiftUI
import AppKit
import CAudacityEngine

private struct WindowDragHandle: NSViewRepresentable {
    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Final Cut Pro / Logic Pro Unified 52pt Control Bar with centered recessed Hardware LCD
struct TopToolbarView: View {
    @Bindable var store: StudioStore

    var body: some View {
        HStack(spacing: 10) {
            // Leading clearance for native macOS traffic lights (Close / Minimize / Zoom)
            Color.clear.frame(width: 66, height: 1)

            // 1. Left Workspace & Mode Controls
            HStack(spacing: 6) {
                ProIconButton(
                    systemName: "sidebar.left",
                    isActive: store.showSidebar,
                    activeColor: Color(white: 0.34),
                    helpText: "Toggle Left Inspector & FX Rack"
                ) {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        store.showSidebar.toggle()
                    }
                }

                // Segmented Glass [ Waveform | Multitrack ] Switcher
                HStack(spacing: 2) {
                    modePill(mode: .waveform, icon: "waveform")
                    modePill(mode: .multitrack, icon: "rectangle.stack")
                }
                .padding(2.5)
                .background(StudioTheme.bgVoid.opacity(0.85), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))

                // Compact Editing Tools Pill
                HStack(spacing: 1) {
                    ForEach(EditTool.allCases) { tool in
                        ProIconButton(
                            systemName: tool.systemImage,
                            isActive: store.activeTool == tool,
                            activeColor: StudioTheme.auditionBlue,
                            size: 24,
                            iconSize: 11,
                            helpText: "\(tool.rawValue) (\(tool.shortcut))"
                        ) {
                            store.activeTool = tool
                            if tool == .spectralBox {
                                store.showSpectralDisplay = true
                            }
                        }
                    }
                }
                .padding(2)
                .background(StudioTheme.bgVoid.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderSubtle, lineWidth: 0.5))
            }

            Spacer(minLength: 8)

            // 2. CENTER HERO: Logic Pro / Final Cut Pro Double-Bezel Hardware Transport & OLED LCD
            HStack(spacing: 8) {
                // Transport Buttons (machined dark glass cluster)
                HStack(spacing: 3) {
                    transportBtn(icon: "backward.end.fill", active: false, help: "Return to Start") {
                        store.seek(to: 0)
                    }
                    transportBtn(icon: "stop.fill", active: false, help: "Stop") {
                        store.stopTransport()
                    }
                    transportBtn(
                        icon: (store.transport.playing && !store.transport.paused) ? "pause.fill" : "play.fill",
                        active: store.transport.playing && !store.transport.paused,
                        activeColor: StudioTheme.meterGreen,
                        help: "Play / Pause (Space)"
                    ) {
                        store.togglePlayPause()
                    }
                    transportBtn(
                        icon: "record.circle.fill",
                        active: store.transport.recording,
                        activeColor: StudioTheme.recordRed,
                        help: "Record (⇧⌘R)"
                    ) {
                        store.toggleRecord()
                    }
                    transportBtn(
                        icon: "repeat",
                        active: store.loopEnabled,
                        activeColor: StudioTheme.auditionBlue,
                        help: "Loop Playback (L)"
                    ) {
                        store.loopEnabled.toggle()
                    }
                    transportBtn(
                        icon: "mic.fill",
                        active: store.transport.monitoring,
                        activeColor: StudioTheme.muteOrange,
                        help: "Input Monitoring"
                    ) {
                        store.toggleMonitoring()
                    }
                }

                // Recessed OLED LCD Screen (Double-Bezel Hardware Aesthetic)
                HStack(spacing: 12) {
                    // Clickable Timecode Display (cycles Timecode / Bars:Beats / Samples)
                    Button {
                        let all = TimeDisplayFormat.allCases
                        if let i = all.firstIndex(of: store.timeFormat) {
                            store.timeFormat = all[(i + 1) % all.count]
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(store.timeFormat.rawValue.uppercased())
                                .font(.system(size: 7, weight: .semibold))
                                .tracking(0.8)
                                .foregroundStyle(StudioTheme.textMuted)
                            Text(formatTimecode(store.transport.playhead, format: store.timeFormat, tempo: store.snapshot.tempo, sampleRate: store.snapshot.sampleRate))
                                .font(.system(size: 16.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(store.transport.recording ? StudioTheme.recordRed : StudioTheme.timecodeGreen)
                        }
                        .frame(minWidth: 108, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Click to cycle Timecode / Bars:Beats / Samples")

                    Rectangle().fill(Color.white.opacity(0.08)).frame(width: 0.75, height: 22)

                    // Tempo & Signature
                    VStack(alignment: .leading, spacing: 0) {
                        Text("TEMPO")
                            .font(.system(size: 7, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(StudioTheme.textMuted)
                        HStack(spacing: 4) {
                            Text("\(Int(store.snapshot.tempo))")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(StudioTheme.textPrimary)
                            Text("\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(StudioTheme.textSecondary)
                        }
                    }
                    .contextMenu {
                        ForEach([80, 90, 100, 110, 120, 128, 140, 160], id: \.self) { bpm in
                            Button("\(bpm) BPM") {
                                _ = au_project_set_tempo(Double(bpm))
                                store.refreshSnapshot()
                            }
                        }
                    }
                    .help("Right-click to change Project Tempo")

                    Rectangle().fill(Color.white.opacity(0.08)).frame(width: 0.75, height: 22)

                    // Sample Rate + Compact Master Stereo Meter + Clip Dot
                    HStack(spacing: 7) {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(String(format: "%.1f kHz", store.snapshot.sampleRate / 1000.0))
                                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(StudioTheme.textSecondary)
                            StudioLevelMeter(
                                peakL: store.meters.master.peakL,
                                peakR: store.meters.master.peakR,
                                holdL: store.masterPeakHoldL,
                                holdR: store.masterPeakHoldR,
                                vertical: false
                            )
                            .frame(width: 68, height: 9)
                        }

                        Button { store.masterClipped = false } label: {
                            Circle()
                                .fill(store.masterClipped ? StudioTheme.recordRed : Color.white.opacity(0.12))
                                .frame(width: 7, height: 7)
                                .shadow(color: store.masterClipped ? StudioTheme.recordRed : .clear, radius: 4)
                        }
                        .buttonStyle(.plain)
                        .help("Master Clip LED (Click to reset)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    LinearGradient(
                        colors: [Color(white: 0.04), Color(white: 0.075)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))

            Spacer(minLength: 8)

            // 3. Right Studio Controls (Spectral, Snap, Undo/Redo, Workspace, Dock, Import/Export)
            HStack(spacing: 5) {
                ProIconButton(
                    systemName: "waveform.path.ecg.rectangle",
                    isActive: store.showSpectralDisplay,
                    activeColor: StudioTheme.muteOrange,
                    helpText: "Toggle Spectral Frequency Display (⇧D)"
                ) {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                        store.showSpectralDisplay.toggle()
                    }
                }

                ProIconButton(
                    systemName: "magnet",
                    isActive: store.snapEnabled,
                    activeColor: StudioTheme.auditionBlue,
                    helpText: "Snap to Grid"
                ) {
                    store.snapEnabled.toggle()
                }

                HStack(spacing: 1) {
                    ProIconButton(systemName: "arrow.uturn.backward", helpText: "Undo (⌘Z)") { store.undo() }
                        .disabled(!store.snapshot.canUndo)
                        .opacity(store.snapshot.canUndo ? 1 : 0.35)
                    ProIconButton(systemName: "arrow.uturn.forward", helpText: "Redo (⇧⌘Z)") { store.redo() }
                        .disabled(!store.snapshot.canRedo)
                        .opacity(store.snapshot.canRedo ? 1 : 0.35)
                }

                Rectangle().fill(StudioTheme.borderLight).frame(width: 0.75, height: 18).padding(.horizontal, 2)

                Menu {
                    ForEach(WorkspacePreset.allCases) { preset in
                        Button {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                store.applyWorkspace(preset)
                            }
                        } label: {
                            HStack {
                                Text(preset.rawValue)
                                if store.workspacePreset == preset { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Divider()
                    Button("Load Multitrack Demo Session") { store.createStarterSession() }
                    Button("Nyquist Prompt IDE…") { store.showNyquistPromptSheet = true }
                    Button("Macros & Batch Processing…") { store.showMacrosSheet = true }
                    Button("Audio Hardware & Preferences…") { store.showPreferencesSheet = true }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.3.group")
                            .font(.system(size: 11, weight: .medium))
                        Text(store.workspacePreset.rawValue)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(StudioTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 25)
                    .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                ProIconButton(
                    systemName: "slider.vertical.3",
                    isActive: store.showBottomDock,
                    activeColor: Color(white: 0.34),
                    helpText: "Toggle Mixing Console & Meters"
                ) {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        store.showBottomDock.toggle()
                    }
                }

                Button { store.importAudioPanel() } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .frame(width: 28, height: 25)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Import Audio Files… (⇧⌘I)")

                Button { store.showExportSheet = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Export")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                    .background(
                        LinearGradient(
                            colors: [StudioTheme.auditionBlue, StudioTheme.auditionBlue.opacity(0.82)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
                    .shadow(color: StudioTheme.auditionBlue.opacity(0.3), radius: 4, y: 1)
                }
                .buttonStyle(.plain)
                .help("Export Audio / Export Multiple… (⇧⌘E)")
            }
        }
        .padding(.trailing, 12)
        .frame(height: 50)
        .background {
            ZStack {
                StudioTheme.bgHeader
                LinearGradient(
                    colors: [Color.white.opacity(0.045), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                WindowDragHandle()
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.border).frame(height: 1)
        }
    }

    private func modePill(mode: EditorMode, icon: String) -> some View {
        let active = store.editorMode == mode
        return Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                store.editorMode = mode
                if mode == .waveform { store.showSpectralDisplay = true }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                Text(mode.rawValue)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9)
            .frame(height: 22)
            .foregroundStyle(active ? .white : StudioTheme.textSecondary)
            .background(
                active ? Color(white: 0.26) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func transportBtn(icon: String, active: Bool, activeColor: Color = StudioTheme.auditionBlue, help: String, action: @escaping () -> Void) -> some View {
        ProIconButton(
            systemName: icon,
            isActive: active,
            activeColor: activeColor,
            size: 27,
            iconSize: 11.5,
            helpText: help,
            action: action
        )
    }
}
