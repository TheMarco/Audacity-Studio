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

/// Final Cut Pro / Logic Pro Unified 48pt Control Bar
/// - Clean flat architecture (no nested bezels or glowing button shadows)
/// - Truly centered Transport + 19pt OLED Timecode (isolated to `telemetry` so toolbar never re-layouts at 60Hz!)
struct TopToolbarView: View {
    @Bindable var store: StudioStore

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 1340
            ZStack {
                // Draggable titlebar background
                StudioTheme.bgHeader
                WindowDragHandle()

                // Collision-proof 3-zone Apple Pro control bar (never overlaps even at 1180px minWidth!)
                HStack(spacing: 8) {
                    // Left Cluster: Sidebar Toggle + [Waveform | Multitrack] + Undo/Redo
                    HStack(spacing: 6) {
                        ProIconButton(
                            systemName: "sidebar.left",
                            isActive: store.showSidebar,
                            activeColor: Color(white: 0.32),
                            size: 26,
                            iconSize: 12,
                            helpText: "Toggle Left Inspector & FX Rack"
                        ) {
                            withAnimation(.easeOut(duration: 0.16)) {
                                store.showSidebar.toggle()
                            }
                        }

                        // Segmented [ Waveform | Multitrack ] Mode Switcher
                        HStack(spacing: 2) {
                            modePill(mode: .waveform, icon: "waveform", compact: compact)
                            modePill(mode: .multitrack, icon: "rectangle.stack", compact: compact)
                        }
                        .padding(2)
                        .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))

                        HStack(spacing: 1) {
                            ProIconButton(systemName: "arrow.uturn.backward", size: 24, iconSize: 11, helpText: "Undo (⌘Z)") {
                                store.undo()
                            }
                            .disabled(!store.snapshot.canUndo)
                            .opacity(store.snapshot.canUndo ? 1 : 0.32)

                            ProIconButton(systemName: "arrow.uturn.forward", size: 24, iconSize: 11, helpText: "Redo (⇧⌘Z)") {
                                store.redo()
                            }
                            .disabled(!store.snapshot.canRedo)
                            .opacity(store.snapshot.canRedo ? 1 : 0.32)
                        }
                    }

                    Spacer(minLength: 6)

                    // Center Hero: Transport + 19pt OLED Timecode (isolated leaf observer!)
                    ToolbarTransportCenterView(store: store, telemetry: store.telemetry, compact: compact)

                    Spacer(minLength: 6)

                    // Right Cluster: Workspace Menu + Console + AI & MCP + Agent Hub + Import + Export
                    HStack(spacing: 5) {
                        Menu {
                            ForEach(WorkspacePreset.allCases) { preset in
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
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
                                if !compact {
                                    Text(store.workspacePreset.rawValue)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(StudioTheme.textPrimary)
                            .padding(.horizontal, compact ? 7 : 8)
                            .frame(height: 26)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Workspace Layout & Tools (\(store.workspacePreset.rawValue))")

                        ProIconButton(
                            systemName: "slider.vertical.3",
                            isActive: store.showBottomDock,
                            activeColor: Color(white: 0.32),
                            size: 26,
                            iconSize: 12,
                            helpText: "Toggle Mixing Console & Meters"
                        ) {
                            withAnimation(.easeOut(duration: 0.16)) {
                                store.showBottomDock.toggle()
                            }
                        }

                        // AI & MCP Studio (Audio Generation MCP Client)
                        Button { store.showMCPStudioSheet = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.62, green: 0.65, blue: 1.0))
                                Text(compact ? "AI" : "AI & MCP")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .lineLimit(1)
                                let running = store.mcpClient.jobs.filter { $0.status == .running }.count
                                if running > 0 {
                                    Text("\(running)")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(Color.indigo, in: Capsule())
                                }
                            }
                            .padding(.horizontal, compact ? 7 : 8.5)
                            .frame(height: 26)
                            .background(Color(red: 0.25, green: 0.24, blue: 0.45).opacity(0.42), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(red: 0.46, green: 0.48, blue: 0.96).opacity(0.45), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .help("AI & MCP Studio — Connect Any Audio Generation MCP (⇧⌘M)")

                        // Agent Hub (Local MCP Server Indicator)
                        Button { store.showAgentHubSheet = true } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(store.localMCPServer.isRunning ? StudioTheme.meterGreen : StudioTheme.textMuted.opacity(0.5))
                                    .frame(width: 6, height: 6)
                                Image(systemName: "network")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(store.localMCPServer.isRunning ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 26)
                            .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(
                                store.localMCPServer.isRunning ? StudioTheme.meterGreen.opacity(0.45) : StudioTheme.borderLight,
                                lineWidth: 0.6
                            ))
                        }
                        .buttonStyle(.plain)
                        .help(store.localMCPServer.isRunning
                              ? "Agent Hub · Local MCP Server Listening on 127.0.0.1:\(store.localMCPServer.port) (⌥⌘M)"
                              : "Agent Hub · Local MCP Server & Provenance (⌥⌘M)")

                        Button { store.importAudioPanel() } label: {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .frame(width: 28, height: 26)
                                .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .help("Import Audio Files… (⇧⌘I)")

                        Button { store.showExportSheet = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("Export")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, compact ? 9 : 11)
                            .frame(height: 26)
                            .background(StudioTheme.auditionBlue, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .help("Export Audio / Export Multiple… (⇧⌘E)")
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .frame(height: 46)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.border).frame(height: 1)
        }
    }

    private func modePill(mode: EditorMode, icon: String, compact: Bool) -> some View {
        let active = store.editorMode == mode
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                store.switchEditorMode(mode)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                if !compact {
                    Text(mode.rawValue)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 8 : 9)
            .frame(height: 22)
            .foregroundStyle(active ? .white : StudioTheme.textSecondary)
            .background(
                active ? Color(white: 0.25) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .help("\(mode.rawValue) Editor")
    }
}

/// Isolated 60Hz leaf view — ONLY this view re-renders for timecode & compact master meter ticks!
private struct ToolbarTransportCenterView: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            // Flat Transport Controls
            HStack(spacing: 2) {
                ProIconButton(systemName: "backward.end.fill", size: 26, iconSize: 11.5, helpText: "Return to Start (Home / J)") {
                    store.jumpToStart()
                }
                ProIconButton(systemName: "stop.fill", size: 26, iconSize: 11.5, helpText: "Stop") {
                    store.stopTransport()
                }
                ProIconButton(
                    systemName: (telemetry.playing && !telemetry.paused) ? "pause.fill" : "play.fill",
                    isActive: telemetry.playing && !telemetry.paused,
                    activeColor: StudioTheme.meterGreen,
                    size: 28,
                    iconSize: 12,
                    helpText: "Play / Pause (Space)"
                ) {
                    store.togglePlayPause()
                }
                ProIconButton(
                    systemName: "record.circle.fill",
                    isActive: telemetry.recording,
                    activeColor: StudioTheme.recordRed,
                    size: 26,
                    iconSize: 12,
                    helpText: "Record (⇧⌘R)"
                ) {
                    store.toggleRecord()
                }
                ProIconButton(
                    systemName: "repeat",
                    isActive: store.loopEnabled,
                    activeColor: StudioTheme.auditionBlue,
                    size: 26,
                    iconSize: 11.5,
                    helpText: "Loop Playback (L)"
                ) {
                    store.setLoopEnabled(!store.loopEnabled)
                }
                ProIconButton(
                    systemName: "mic.fill",
                    isActive: telemetry.monitoring,
                    activeColor: StudioTheme.muteOrange,
                    size: 26,
                    iconSize: 11.5,
                    helpText: "Input Monitoring"
                ) {
                    store.toggleMonitoring()
                }
            }

            // Clean Flat Recessed OLED Readout (fixed timecode width = zero horizontal jitter!)
            HStack(spacing: compact ? 8 : 11) {
                // Clickable 19pt SF Mono Timecode
                Button {
                    let all = TimeDisplayFormat.allCases
                    if let i = all.firstIndex(of: store.timeFormat) {
                        store.timeFormat = all[(i + 1) % all.count]
                    }
                } label: {
                    Text(store.formatTime(telemetry.playhead))
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(telemetry.recording ? StudioTheme.recordRed : StudioTheme.timecodeGreen)
                        .frame(width: 124, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help("Click to cycle Timecode / Bars:Beats / Samples")

                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 22)

                // Tempo & Signature
                VStack(alignment: .leading, spacing: 0) {
                    Text(String(format: "%.0f BPM", store.snapshot.tempo))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text("\(store.snapshot.timeSigUpper)/\(store.snapshot.timeSigLower) · \(String(format: "%.1fk", store.snapshot.sampleRate / 1000.0))")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .fixedSize()
                .contextMenu {
                    Menu("Project Tempo") {
                        ForEach([80, 90, 100, 110, 120, 128, 140, 160], id: \.self) { bpm in
                            Button("\(bpm) BPM") {
                                _ = au_project_set_tempo(Double(bpm))
                                store.refreshSnapshot()
                            }
                        }
                    }
                    Menu("Time Signature") {
                        ForEach([(4, 4), (3, 4), (6, 8), (5, 4), (7, 8)], id: \.0) { sig in
                            Button("\(sig.0)/\(sig.1)") {
                                _ = au_project_set_time_signature(Int32(sig.0), Int32(sig.1))
                                store.refreshSnapshot()
                            }
                        }
                    }
                }
                .help("Right-click to change Project Tempo or Time Signature")

                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 22)

                // Compact Calibrated Horizontal Stereo Meter + Generous 20x20 Resettable Clip LED
                HStack(spacing: 4) {
                    StudioLevelMeter(
                        peakL: telemetry.masterMeter.peakL,
                        peakR: telemetry.masterMeter.peakR,
                        rmsL: telemetry.masterMeter.rmsL,
                        rmsR: telemetry.masterMeter.rmsR,
                        holdL: telemetry.masterPeakHoldL,
                        holdR: telemetry.masterPeakHoldR,
                        vertical: false
                    )
                    .frame(width: compact ? 52 : 68, height: 11)

                    Button { telemetry.masterClipped = false } label: {
                        Circle()
                            .fill(telemetry.masterClipped ? StudioTheme.recordRed : Color.white.opacity(0.16))
                            .frame(width: 7, height: 7)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Master Clip LED (Click to reset)")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(StudioTheme.borderLight, lineWidth: 0.6))
        }
    }
}
