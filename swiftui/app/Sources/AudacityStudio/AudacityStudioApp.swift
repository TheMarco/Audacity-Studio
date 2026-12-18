import SwiftUI
import AppKit

final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?
    var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        DispatchQueue.main.async {
            for win in NSApp.windows {
                win.titlebarAppearsTransparent = true
                win.titleVisibility = .hidden
                win.styleMask.insert(.fullSizeContentView)
                win.backgroundColor = NSColor(white: 0.082, alpha: 1.0)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        onTerminate?()
    }
}

@main
struct AudacityStudioApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @State private var store = StudioStore()

    var body: some Scene {
        WindowGroup("Audacity Studio") {
            StudioRootWorkspaceView(store: store)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1180, minHeight: 740)
                .onAppear {
                    appDelegate.onTerminate = { [store] in
                        MainActor.assumeIsolated {
                            store.shutdownEngine()
                        }
                    }
                    if appDelegate.keyMonitor == nil {
                        appDelegate.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [store] ev in
                            // Never steal single-key DAW shortcuts while typing in text fields or sheets
                            if let fr = NSApp.keyWindow?.firstResponder,
                               (fr is NSTextView || fr is NSTextField) {
                                return ev
                            }
                            let mods = ev.modifierFlags.intersection([.command, .control, .option])
                            guard mods.isEmpty, let chars = ev.charactersIgnoringModifiers?.lowercased() else {
                                return ev
                            }
                            let hasShift = ev.modifierFlags.contains(.shift)
                            switch chars {
                            case "v":
                                MainActor.assumeIsolated { store.activeTool = .move }; return nil
                            case "t":
                                MainActor.assumeIsolated { store.activeTool = .timeSelect }; return nil
                            case "r":
                                MainActor.assumeIsolated { store.activeTool = hasShift ? .razorAll : .razor }; return nil
                            case "y":
                                MainActor.assumeIsolated { store.activeTool = .slip }; return nil
                            case "e":
                                MainActor.assumeIsolated { store.activeTool = .envelope }; return nil
                            case "b":
                                MainActor.assumeIsolated {
                                    store.activeTool = .spectralBox
                                    store.showSpectralDisplay = true
                                }
                                return nil
                            case "s":
                                MainActor.assumeIsolated { store.activeTool = .stretch }; return nil
                            case "l":
                                MainActor.assumeIsolated { store.loopEnabled.toggle() }; return nil
                            case "m":
                                MainActor.assumeIsolated { store.addMarker() }; return nil
                            case "=", "+":
                                MainActor.assumeIsolated { store.pixelsPerSecond = min(400, store.pixelsPerSecond * 1.25) }; return nil
                            case "-":
                                MainActor.assumeIsolated { store.pixelsPerSecond = max(15, store.pixelsPerSecond * 0.8) }; return nil
                            default:
                                return ev
                            }
                        }
                    }
                    store.bootEngine()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1460, height: 900)
        .commands {
            // ================================================================
            // FILE MENU (Full Audacity Project, Import, Export, Raw, Labels, Macros)
            // ================================================================
            CommandGroup(replacing: .newItem) {
                Button("New Multitrack Session") { store.newProject(sampleRate: 48000) }
                    .keyboardShortcut("n", modifiers: .command)
                Button("New Demo Multitrack Session") { store.createStarterSession() }
                Divider()
                Button("Open Project (.aup3 / .aup4)…") { store.openProjectPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Save Project") { store.saveProject(saveAs: false) }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Save Project As…") { store.saveProject(saveAs: true) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Menu("Import") {
                    Button("Audio Files…") { store.importAudioPanel() }
                        .keyboardShortcut("i", modifiers: [.command, .shift])
                    Button("Raw Data…") { store.showImportRawSheet = true }
                    Button("Labels / Markers…") { store.importLabelsPanel() }
                }
                Menu("Export") {
                    Button("Export Audio / Export Multiple…") { store.showExportSheet = true }
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                    Button("Export Labels / Markers…") { store.exportLabelsPanel() }
                }
                Divider()
                Button("Edit Metadata Tags…") { store.showMetadataSheet = true }
                Button("Macros & Batch Processing…") { store.showMacrosSheet = true }
            }

            // ================================================================
            // EDIT MENU (Undo, Redo, Cut, Copy, Paste, Split, Join, Crossfade, Silence)
            // ================================================================
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { store.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!store.snapshot.canUndo)
                Button("Redo") { store.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!store.snapshot.canRedo)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut Selection") { store.cutSelection(splitCut: false) }
                    .keyboardShortcut("x", modifiers: .command)
                Button("Split Cut Selection") { store.cutSelection(splitCut: true) }
                    .keyboardShortcut("x", modifiers: [.command, .option])
                Button("Copy Selection") { store.copySelection() }
                    .keyboardShortcut("c", modifiers: .command)
                Button("Paste at Playhead") { store.pasteAtPlayhead() }
                    .keyboardShortcut("v", modifiers: .command)
                Divider()
                Button("Delete (Ripple)") { store.deleteSelection(ripple: true) }
                    .keyboardShortcut(.delete, modifiers: .command)
                Button("Split Delete") { store.deleteSelection(ripple: false) }
                Button("Silence Audio") { store.silenceSelection() }
                    .keyboardShortcut("l", modifiers: .command)
                Button("Trim to Selection") { store.trimToSelection() }
                    .keyboardShortcut("t", modifiers: .command)
                Divider()
                Button("Split Clip at Playhead (Razor)") {
                    if let tid = store.selectedTrackId {
                        store.razorSplit(trackId: tid, at: store.transport.playhead)
                    }
                }
                .keyboardShortcut("k", modifiers: .command)
                Button("Split All Tracks at Playhead") {
                    store.razorSplitAll(at: store.transport.playhead)
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Join Clips") {
                    if let tid = store.selectedTrackId { store.joinClips(trackId: tid) }
                }
                .keyboardShortcut("j", modifiers: .command)
                Button("Equal-Power Crossfade Clips") { store.crossfadeSelection(equalPower: true) }
            }

            // ================================================================
            // MULTITRACK MENU
            // ================================================================
            CommandMenu("Multitrack") {
                Button("Add Stereo Audio Track") { store.addWaveTrack(channels: 2) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Add Mono Audio Track") { store.addWaveTrack(channels: 1) }
                Button("Add Marker / Label Track") { store.addLabelTrack() }
                Button("Add Marker at Playhead / Selection") { store.addMarker() }
                    .keyboardShortcut("m", modifiers: .command)
                Divider()
                Button("Mix and Render to New Track") { store.mixAndRender(replaceOriginals: false) }
                Button("Mix and Render (Replace Originals)") { store.mixAndRender(replaceOriginals: true) }
                Divider()
                Button("Waveform View") { store.editorMode = .waveform; store.showSpectralDisplay = true }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Multitrack View") { store.editorMode = .multitrack }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Toggle Spectral Frequency Display") { store.showSpectralDisplay.toggle() }
                    .keyboardShortcut("d", modifiers: .shift)
            }

            // ================================================================
            // EFFECTS MENU (EVERY SINGLE Built-in, Nyquist, AudioUnit & VST3!)
            // ================================================================
            CommandMenu("Effects") {
                if let lastId = store.lastAppliedEffectId {
                    let name = store.effects.first(where: { $0.id == lastId })?.name ?? lastId
                    Button("Repeat \(name)") { store.repeatLastEffect() }
                        .keyboardShortcut("r", modifiers: .command)
                    Divider()
                }

                Button("Capture Noise Print (Selection)") { store.captureNoisePrint() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Noise Reduction…") { store.openEffectEditor("builtin:Noise Reduction") }
                Divider()

                // Categorized Built-in Audacity Effects
                let grouped = Dictionary(grouping: store.effects.filter { $0.family == "Audacity" && $0.effectType == 2 }, by: \.category)
                ForEach(grouped.keys.sorted(), id: \.self) { cat in
                    Menu(cat) {
                        ForEach(grouped[cat] ?? []) { fx in
                            Button(fx.name) { store.openEffectEditor(fx.id) }
                        }
                    }
                }

                Divider()

                // Nyquist Plugins + Prompt
                Menu("Nyquist Plugins (\(store.effects.filter { $0.family == "Nyquist" && $0.effectType == 2 }.count))") {
                    Button("Nyquist Prompt IDE…") { store.showNyquistPromptSheet = true }
                    Divider()
                    ForEach(store.effects.filter { $0.family == "Nyquist" && $0.effectType == 2 }) { fx in
                        Button(fx.name) { store.openEffectEditor(fx.id) }
                    }
                }

                // macOS Audio Units
                let auList = store.effects.filter { $0.family == "AudioUnit" }
                if !auList.isEmpty {
                    Menu("Audio Units (\(auList.count))") {
                        ForEach(auList) { fx in
                            Button(fx.name) { store.openEffectEditor(fx.id) }
                        }
                    }
                }

                // VST3 Plugins
                let vstList = store.effects.filter { $0.family == "VST3" }
                if !vstList.isEmpty {
                    Menu("VST3 Plugins (\(vstList.count))") {
                        ForEach(vstList) { fx in
                            Button(fx.name) { store.openEffectEditor(fx.id) }
                        }
                    }
                }
            }

            // ================================================================
            // GENERATE & ANALYZE MENUS
            // ================================================================
            CommandMenu("Generate") {
                ForEach(store.effects.filter { $0.effectType == 1 }) { gen in
                    Button(gen.name) { store.openEffectEditor(gen.id) }
                }
            }

            CommandMenu("Analyze") {
                Button("Plot Spectrum (FFT Curve)…") { store.showPlotSpectrumSheet = true }
                Button("Contrast (WCAG 2.0)…") { store.showContrastSheet = true }
                Button("Find Clipping") { store.findClipping() }
                Divider()
                ForEach(store.effects.filter { $0.effectType == 3 }) { an in
                    Button(an.name) { store.openEffectEditor(an.id) }
                }
            }

            // ================================================================
            // TRANSPORT MENU
            // ================================================================
            CommandMenu("Transport") {
                Button(store.transport.playing ? "Pause" : "Play") { store.togglePlayPause() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("Stop") { store.stopTransport() }
                Button("Record") { store.toggleRecord() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Toggle Loop Playback") { store.loopEnabled.toggle() }
                Button("Toggle Input Monitoring") { store.toggleMonitoring() }
                Divider()
                Button("Audio Hardware & Preferences…") { store.showPreferencesSheet = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

// ============================================================================
// Root Audition Studio Workspace Shell
// ============================================================================

struct StudioRootWorkspaceView: View {
    @Bindable var store: StudioStore

    var body: some View {
        VStack(spacing: 0) {
            // Top Adobe Audition Mode + Tools + Workspace Bar
            TopToolbarView(store: store)

            // Error Alert Banner if engine reports an issue
            if let err = store.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(err)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        store.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(StudioTheme.recordRed.opacity(0.28))
                .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.recordRed.opacity(0.6)).frame(height: 1) }
            }

            // Middle Split: Dockable Left Sidebar + Center Main Stage (Multitrack OR Waveform+Spectral)
            HSplitView {
                if store.showSidebar {
                    SidebarPanelsView(store: store)
                        .frame(minWidth: 245, idealWidth: 278, maxWidth: 360)
                }

                Group {
                    switch store.editorMode {
                    case .multitrack:
                        MultitrackEditorView(store: store)
                    case .waveform:
                        WaveformEditorView(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom: Audition Digital Timecode Transport + Real-Time Multitrack Mixer / Meters & Scope
            BottomDockView(store: store)
        }
        .background(StudioTheme.bgVoid)
        .sheet(item: $store.activeEffectSheet) { sheet in
            EffectStudioSheetView(store: store, sheet: sheet)
        }
        .sheet(isPresented: $store.showNyquistPromptSheet) {
            NyquistPromptSheetView(store: store)
        }
        .sheet(isPresented: $store.showPlotSpectrumSheet) {
            PlotSpectrumSheetView(store: store)
        }
        .sheet(isPresented: $store.showContrastSheet) {
            ContrastAnalyzerSheetView(store: store)
        }
        .sheet(isPresented: $store.showExportSheet) {
            ExportStudioSheetView(store: store)
        }
        .sheet(isPresented: $store.showImportRawSheet) {
            ImportRawSheetView(store: store)
        }
        .sheet(isPresented: $store.showMetadataSheet) {
            MetadataEditorSheetView(store: store)
        }
        .sheet(isPresented: $store.showMacrosSheet) {
            MacrosBatchSheetView(store: store)
        }
        .sheet(isPresented: $store.showPreferencesSheet) {
            PreferencesSheetView(store: store)
        }
    }
}
