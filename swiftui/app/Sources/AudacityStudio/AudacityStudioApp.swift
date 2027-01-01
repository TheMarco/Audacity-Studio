import SwiftUI
#if canImport(NeuralHub)
import NeuralHub
#endif
import AppKit

// SwiftUI already owns the window delegate. Intercept Close before the
// workspace disappears, forwarding the other callbacks to SwiftUI.
private final class WorkspaceCloseDelegate: NSObject, NSWindowDelegate {
    weak var original: NSWindowDelegate?
    weak var appDelegate: StudioAppDelegate?

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard original?.windowShouldClose?(sender) != false else { return false }
        return appDelegate?.confirmWorkspaceClose(sender) ?? true
    }
}

private struct WorkspaceWindow: NSViewRepresentable {
    let appDelegate: StudioAppDelegate

    final class Anchor: NSView {
        let closeDelegate = WorkspaceCloseDelegate()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== closeDelegate else { return }
            closeDelegate.original = window.delegate
            window.delegate = closeDelegate
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window.delegate === closeDelegate {
                window.delegate = closeDelegate.original
            }
            super.viewWillMove(toWindow: newWindow)
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.closeDelegate.appDelegate = appDelegate
        return anchor
    }

    func updateNSView(_ nsView: Anchor, context: Context) {}
}

final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    var onShouldTerminate: ((String) -> Bool)?
    var onTerminate: (() -> Void)?
    var keyMonitor: Any?
    var gestureMonitor: Any?
    private var alreadyConfirmedClose: Bool = false
    private var pendingDocuments: [URL] = []
    private var openDocument: ((URL) -> Void)?

    // AppKit can send the launch documents before SwiftUI creates the first window.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL {
            if let openDocument { openDocument(url) }
            else { pendingDocuments.append(url) }
        }
    }

    func handleDocuments(with open: @escaping (URL) -> Void) {
        openDocument = open
        let documents = pendingDocuments
        pendingDocuments.removeAll()
        documents.forEach(open)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        if Bundle.main.bundleURL.pathExtension != "app" {
            // A bare SwiftPM executable has no Info.plist to supply its Dock icon.
            NSApp.applicationIconImage = StudioArtwork.pulse
        }
        DispatchQueue.main.async {
            for win in NSApp.windows {
                win.titlebarAppearsTransparent = true
                win.titleVisibility = .visible
                win.styleMask.insert(.fullSizeContentView)
                win.backgroundColor = NSColor(red: 0.082, green: 0.086, blue: 0.098, alpha: 1.0)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func confirmWorkspaceClose(_ window: NSWindow) -> Bool {
        // All workspaces share one engine. Closing an additional window
        // cannot grant permission to discard future edits on Quit.
        if NSApp.windows.contains(where: {
            $0 !== window && $0.delegate is WorkspaceCloseDelegate && ($0.isVisible || $0.isMiniaturized)
        }) {
            return true
        }
        guard onShouldTerminate?("closing this window") != false else { return false }
        alreadyConfirmedClose = true
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if alreadyConfirmedClose && !sender.windows.contains(where: {
            $0.delegate is WorkspaceCloseDelegate && ($0.isVisible || $0.isMiniaturized)
        }) {
            return .terminateNow
        }
        if onShouldTerminate?("quitting Audacity Studio") == false {
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        if let g = gestureMonitor {
            NSEvent.removeMonitor(g)
            gestureMonitor = nil
        }
        onTerminate?()
    }
}

@MainActor
func isEditingText(in window: NSWindow? = nil) -> Bool {
    guard let fr = (window ?? NSApp.keyWindow)?.firstResponder else { return false }
    if fr is NSTextView || fr is NSTextField { return true }
    if let view = fr as? NSView, view.superview is NSTextField { return true }
    return false
}

@MainActor
private func isModalOrSheetActive(_ store: StudioStore) -> Bool {
    #if canImport(NeuralHub)
    if store.help.presented { return true }
    #endif
    if store.hasOpenSheet { return true }
    if NSApp.modalWindow != nil { return true }
    if let kw = NSApp.keyWindow {
        if kw is StudioAboutPanel { return true }
        if kw.sheetParent != nil { return true }
        let cls = String(describing: type(of: kw))
        if cls.contains("Popover") || cls.contains("Panel") { return true }
    }
    return false
}

@main
enum StudioEntryPoint {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == StudioMacVoices.argument {
            StudioMacVoices.serve()
        } else {
            AudacityStudioApp.main()
        }
    }
}

struct AudacityStudioApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @State private var store = StudioStore()
    @StateObject private var updates = SoftwareUpdates()

    var body: some Scene {
        WindowGroup("Audacity Studio") {
            StudioRootWorkspaceView(store: store)
                .navigationTitle(store.documentName + (store.snapshot.dirty || store.telemetry.recordingPending ? " — Edited" : ""))
                .preferredColorScheme(.dark)
                .frame(minWidth: 1180, minHeight: 740)
                .background(WorkspaceWindow(appDelegate: appDelegate))
                .onAppear {
                    updates.start()
                    appDelegate.onShouldTerminate = { [store] action in
                        MainActor.assumeIsolated {
                            store.confirmAllDocuments(actionName: action)
                        }
                    }
                    appDelegate.onTerminate = { [store, updates] in
                        MainActor.assumeIsolated {
                            store.shutdownEngine()
                            updates.installWhenQuitting()
                        }
                    }
                    if appDelegate.keyMonitor == nil {
                        appDelegate.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [store] ev in
                            if MainActor.assumeIsolated({ store.commandBoard.capture?(ev) == true }) { return nil }
                            // Never steal DAW shortcuts while a modal sheet is open or typing in text fields!
                            let blocked: Bool = MainActor.assumeIsolated {
                                isModalOrSheetActive(store) || isEditingText(in: ev.window)
                            }
                            if blocked { return ev }
                            if MainActor.assumeIsolated({ store.commandBoard.handle(ev, store: store) }) { return nil }

                            let mods = ev.modifierFlags.intersection([.command, .control, .option])
                            let hasShift = ev.modifierFlags.contains(.shift)
                            let keyCode = ev.keyCode

                            // Command-modified Audacity shortcuts that complement menu shortcuts
                            if mods == .command {
                                let ch = ev.charactersIgnoringModifiers?.lowercased() ?? ""
                                if ch == "w" && !hasShift && MainActor.assumeIsolated({ store.documentOrder.count > 1 }) {
                                    MainActor.assumeIsolated { store.closeDocument() }
                                    return nil
                                }
                                if ch == "i" && !hasShift {
                                    // Audacity standard ⌘I = Split Clip at Playhead
                                    MainActor.assumeIsolated {
                                        if let tid = store.selectedTrackId {
                                            store.razorSplit(trackId: tid, at: store.telemetry.playhead)
                                        }
                                    }
                                    return nil
                                }
                                return ev
                            }

                            guard mods.isEmpty else { return ev }

                            if keyCode == 48, MainActor.assumeIsolated({ store.advanceRange(reverse: hasShift) }) {
                                return nil
                            }
                            if [53, 123, 124].contains(keyCode),
                               MainActor.assumeIsolated({ StudioAdjustmentFocus.current != nil }) {
                                return ev
                            }

                            // Non-character special keys (Space, Delete/Backspace, Esc, Home/End, Left/Right)
                            switch keyCode {
                            case 49: // Space -> Play / Pause (only if not activating a focused button)
                                if !hasShift {
                                    MainActor.assumeIsolated { store.togglePlayPause() }
                                    return nil
                                }
                            case 51, 117: // A spectral box takes precedence over ripple or split delete.
                                MainActor.assumeIsolated {
                                    if ev.isARepeat && store.snapshot.selection.hasSpectralRange { return }
                                    store.deleteSelectionOrSelectedClip(ripple: !hasShift)
                                }
                                return nil
                            case 53: // Escape -> Deselect selection
                                MainActor.assumeIsolated { store.deselectAll() }
                                return nil
                            case 115: // Home -> Jump to start
                                MainActor.assumeIsolated { store.jumpToStart() }
                                return nil
                            case 119: // End -> Jump to end
                                MainActor.assumeIsolated { store.jumpToEnd() }
                                return nil
                            case 123: // Left Arrow -> Nudge left (Shift extends selection)
                                MainActor.assumeIsolated {
                                    let step: Double
                                    if store.editorMode == .waveform {
                                        let visibleDur = max(0.02, (store.waveformViewEndFrac - store.waveformViewStartFrac) * store.activeTrackDuration)
                                        step = max(0.002, min(1.0, visibleDur * 0.015))
                                    } else {
                                        step = max(0.01, min(1.0, 12.0 / Double(max(1.0, store.pixelsPerSecond))))
                                    }
                                    store.nudgePlayhead(by: -step, extendSelection: hasShift)
                                }
                                return nil
                            case 124: // Right Arrow -> Nudge right (Shift extends selection)
                                MainActor.assumeIsolated {
                                    let step: Double
                                    if store.editorMode == .waveform {
                                        let visibleDur = max(0.02, (store.waveformViewEndFrac - store.waveformViewStartFrac) * store.activeTrackDuration)
                                        step = max(0.002, min(1.0, visibleDur * 0.015))
                                    } else {
                                        step = max(0.01, min(1.0, 12.0 / Double(max(1.0, store.pixelsPerSecond))))
                                    }
                                    store.nudgePlayhead(by: step, extendSelection: hasShift)
                                }
                                return nil
                            default:
                                break
                            }

                            guard let chars = ev.charactersIgnoringModifiers?.lowercased() else {
                                return ev
                            }
                            if chars == "r" {
                                MainActor.assumeIsolated { store.activeTool = hasShift ? .razorAll : .razor }
                                return nil
                            }
                            if chars == "+" || chars == "=" {
                                MainActor.assumeIsolated { store.zoom(by: 1.32) }; return nil
                            }
                            if chars == "-" && !hasShift {
                                MainActor.assumeIsolated { store.zoom(by: 0.75) }; return nil
                            }
                            guard !hasShift else { return ev }
                            if ["j","k","l"].contains(chars), MainActor.assumeIsolated({ store.shuttleKeys }) {
                                if !ev.isARepeat {
                                    MainActor.assumeIsolated { store.shuttle(chars == "k" ? 0 : chars == "j" ? -1 : 1) }
                                }
                                return nil
                            }
                            switch chars {
                            case "g":
                                MainActor.assumeIsolated { store.snapEnabled.toggle() }; return nil
                            case "v":
                                MainActor.assumeIsolated { store.activeTool = .move }; return nil
                            case "t":
                                MainActor.assumeIsolated { store.activeTool = .timeSelect }; return nil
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
                                MainActor.assumeIsolated { store.setLoopEnabled(!store.loopEnabled) }; return nil
                            case "m":
                                MainActor.assumeIsolated { store.addMarker() }; return nil
                            case "p":
                                MainActor.assumeIsolated { store.pauseOrResume() }; return nil
                            case "z":
                                MainActor.assumeIsolated { store.findZeroCrossings() }; return nil
                            case "j":
                                MainActor.assumeIsolated { store.jumpToStart() }; return nil
                            case "k":
                                MainActor.assumeIsolated { store.jumpToEnd() }; return nil
                            default:
                                return ev
                            }
                        }
                    }

                    // Trackpad Pinch-to-Zoom (.magnify) & ⌘/⌥ + Scroll-Wheel cursor-anchored zoom (strictly within canvas!)
                    if appDelegate.gestureMonitor == nil {
                        appDelegate.gestureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .scrollWheel]) { [store] ev in
                            let (blocked, canvasRect): (Bool, CGRect) = MainActor.assumeIsolated {
                                (isModalOrSheetActive(store), store.canvasWindowRect)
                            }
                            if blocked { return ev }

                            // Convert AppKit bottom-left window coords to SwiftUI top-left window coords
                            guard let win = ev.window else { return ev }
                            let winH = win.contentLayoutRect.height > 0 ? win.frame.height : win.frame.height
                            let ptTopLeft = CGPoint(x: ev.locationInWindow.x, y: winH - ev.locationInWindow.y)
                            if !canvasRect.isEmpty && !canvasRect.contains(ptTopLeft) {
                                return ev
                            }

                            let anchorFrac: CGFloat = {
                                if !canvasRect.isEmpty && canvasRect.width > 50 {
                                    return max(0.0, min(1.0, (ptTopLeft.x - canvasRect.minX) / canvasRect.width))
                                }
                                return 0.5
                            }()

                            if ev.type == .magnify {
                                let factor = CGFloat(max(0.5, min(2.0, 1.0 + ev.magnification * 1.4)))
                                MainActor.assumeIsolated {
                                    store.zoom(by: factor, anchorViewportFrac: anchorFrac)
                                }
                                return nil
                            } else if ev.type == .scrollWheel {
                                let flags = ev.modifierFlags.intersection([.command, .option])
                                if !flags.isEmpty {
                                    let dy = ev.scrollingDeltaY
                                    if abs(dy) > 0.01 {
                                        let sensitivity: CGFloat = ev.hasPreciseScrollingDeltas ? 0.008 : 0.08
                                        let factor = exp(max(-0.5, min(0.5, dy * sensitivity)))
                                        MainActor.assumeIsolated {
                                            store.zoom(by: factor, anchorViewportFrac: anchorFrac)
                                        }
                                        return nil
                                    }
                                }
                            }
                            return ev
                        }
                    }
                    store.bootEngine()
                    appDelegate.handleDocuments { [store] url in
                        MainActor.assumeIsolated { store.openFromFinder(url) }
                    }
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1460, height: 900)
        .commands {
            #if canImport(NeuralHub)
            HubConnectionCommands(manual: .audacity)
            CommandGroup(before: .help) {
                Button("Ask Audacity Studio…") { store.help.open() }
                    .disabled(store.hasOpenSheet || store.help.presented)
            }
            #endif
            CommandGroup(replacing: .appInfo) {
                Button("About Audacity Studio") { StudioAboutPanel.shared.showAbout() }
                Button(updates.menuLabel) { updates.show() }
            }

            // ================================================================
            // FILE MENU (Full Audacity Project, Import, Export, Raw, Labels, Macros)
            // ================================================================
            CommandGroup(replacing: .newItem) {
                Button("New Multitrack Session") { store.newProject(sampleRate: 48000) }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Open Audio in New Tabs…") { store.openWaveforms() }
                    .keyboardShortcut("o", modifiers: [.command, .option])
                    .disabled(store.telemetry.hasRecordingTake)
                Button("New Session Tab") { store.newDocument() }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Close Current Tab") { store.closeDocument() }
                    .disabled(store.documentOrder.count < 2 || store.telemetry.hasRecordingTake)
                Button("Templates and Versions…") { store.activeSheet = .documents }
                    .disabled(store.telemetry.hasRecordingTake)
                Button("New Demo Multitrack Session") { store.createStarterSession() }
                    .disabled(store.telemetry.hasRecordingTake)
                Divider()
                Button("Open Recent…") { store.showingRecents = true }
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Preview and Insert Audio…") { store.browseMedia() }
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Open Project (.aup3 / .aup4)…") { store.openProjectPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Save Project") { store.saveProject(saveAs: false) }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(store.telemetry.recording)
                Button("Save Project As…") { store.saveProject(saveAs: true) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(store.telemetry.recording)
                Divider()
                Menu("Import") {
                    Button("Create in Neural Hub…") { store.createHubTake() }
                        .disabled(store.telemetry.hasRecordingTake || store.creatingInHub)
                    Button("Audio Files…") { store.importAudioPanel() }
                        .keyboardShortcut("i", modifiers: [.command, .shift])
                        .disabled(store.telemetry.hasRecordingTake)
                    Button("Raw Data…") { store.showImportRawSheet = true }
                        .disabled(store.telemetry.hasRecordingTake)
                    Button("Labels / Markers…") { store.importLabelsPanel() }
                }
                Button("Save Edited Audio As…") {
                    store.deliveryIntent = .editedCopy
                    store.showExportSheet = true
                }.disabled(store.selectedTrack == nil || store.telemetry.hasRecordingTake)
                Menu("Export") {
                    Button("Export Again…") {
                        store.deliveryIntent = .repeatLast
                        store.showExportSheet = true
                    }.disabled(store.telemetry.hasRecordingTake)
                    Button("Export Audio / Export Multiple…") { store.showExportSheet = true }
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                        .disabled(store.telemetry.hasRecordingTake)
                    Button("Render Queue…") { store.activeSheet = .deliveryQueue }
                        .disabled(store.telemetry.hasRecordingTake || store.snapshot.duration <= 0)
                    Button("Export Labels / Markers…") { store.exportLabelsPanel() }
                }
                Divider()
                Button("Find Commands…") { store.commandBoard.show(store) }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                    .disabled(store.hasOpenSheet)
                Button("Edit Metadata Tags…") { store.showMetadataSheet = true }
                Button("Macros & Batch Processing…") { store.showMacrosSheet = true }
            }

            // ================================================================
            // EDIT MENU (Text-Field Aware Undo/Redo/Clipboard + Audacity/Audition Audio Ops)
            // ================================================================
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    if isEditingText() {
                        NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) && store.canUndoAudio {
                        store.undo()
                    }
                }
                .keyboardShortcut("z", modifiers: .command)

                Button("Redo") {
                    if isEditingText() {
                        NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) && store.canRedoAudio {
                        store.redo()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") {
                    if isEditingText() {
                        NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) {
                        store.cutSelection(splitCut: false)
                    }
                }
                .keyboardShortcut("x", modifiers: .command)
                Button("Duck Music Under Speech…") { store.activeSheet = .ducking }
                    .disabled(store.telemetry.hasRecordingTake || store.snapshot.tracks.filter(\.isWave).count < 2)
                Button("Sync by Waveform…") { store.activeSheet = .syncWaveforms }
                    .disabled(store.telemetry.hasRecordingTake || store.timelineParts.count < 2)
                Button("Speech Edits…") { store.activeSheet = .speechReview }
                    .disabled(store.telemetry.hasRecordingTake || store.snapshot.tracks.isEmpty)
                Button("Ripple Edit or Close Gap…") { store.showingRipple = true }
                    .disabled(store.selectedTrack == nil || store.telemetry.hasRecordingTake)
                Button("Play Through Cut") { store.previewCut() }
                    .disabled(!store.snapshot.selection.hasTimeRange || store.snapshot.selection.hasSpectralRange || store.telemetry.hasRecordingTake)
                    .keyboardShortcut(.space, modifiers: [.option, .command])
                Button("Paste to New Document") { store.pasteToNew() }
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Paste Special…") { store.activeSheet = .pasteSpecial }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Split Cut Selection") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.cutSelection(splitCut: true)
                }
                    .keyboardShortcut("x", modifiers: [.command, .option])
                Button("Copy") {
                    if isEditingText() {
                        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) {
                        store.copySelection()
                    }
                }
                .keyboardShortcut("c", modifiers: .command)
                Button("Paste") {
                    if isEditingText() {
                        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) {
                        store.pasteAtPlayhead()
                    }
                }
                .keyboardShortcut("v", modifiers: .command)
                Divider()
                Button("Select All") {
                    if isEditingText() {
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                    } else if !isModalOrSheetActive(store) {
                        store.selectAll()
                    }
                }
                .keyboardShortcut("a", modifiers: .command)
                Button("Deselect") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.deselectAll()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(store.hasOpenSheet)
                Button("Find Zero Crossings") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.findZeroCrossings()
                }
                .disabled(store.hasOpenSheet)
                Divider()
                Button(store.snapshot.selection.hasSpectralRange ? "Spectral Delete" : "Delete (Ripple)") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.deleteSelectionOrSelectedClip(ripple: true)
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(store.hasOpenSheet)
                Button("Split Delete") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.deleteSelectionOrSelectedClip(ripple: false)
                }
                .disabled(store.hasOpenSheet || store.snapshot.selection.hasSpectralRange)
                Button("Silence Audio") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.silenceSelection()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(store.hasOpenSheet)
                Button("Trim to Selection") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.trimToSelection()
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(store.hasOpenSheet)
                Divider()
                Button("Split Clip at Playhead (Razor)") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    if let tid = store.selectedTrackId {
                        store.razorSplit(trackId: tid, at: store.telemetry.playhead)
                    }
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(store.hasOpenSheet)
                Button("Split All Tracks at Playhead") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.razorSplitAll(at: store.telemetry.playhead)
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(store.hasOpenSheet)
                Button("Join Clips") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    if let tid = store.selectedTrackId { store.joinClips(trackId: tid) }
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(store.hasOpenSheet)
                Button("Equal-Power Crossfade Clips") {
                    guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                    store.crossfadeSelection(equalPower: true)
                }
                .disabled(store.hasOpenSheet)
            }

            // ================================================================
            // MULTITRACK MENU
            // ================================================================
            CommandMenu("Multitrack") {
                Button("Routing & Sends…") { store.activeSheet = .mixDesk }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Track Automation…") { store.activeSheet = .writeAutomation }
                    .disabled(store.hasOpenSheet || !store.snapshot.tracks.contains(where: \.isWave) || store.telemetry.hasRecordingTake)
                Button("Reference Picture") { store.toggleDock(.picture) }
                Button("Previous Picture Frame") { store.stepPicture(-1) }
                    .disabled(store.picture == nil || store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Next Picture Frame") { store.stepPicture(1) }
                    .disabled(store.picture == nil || store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button(store.selectedTrack?.frozenUntil == nil ? "Freeze Track…" : "Unfreeze Track") {
                    if let track = store.selectedTrack { store.toggleFreeze(track) }
                }.disabled(store.hasOpenSheet || store.selectedTrack?.clips?.isEmpty != false || store.telemetry.hasRecordingTake)
                Button("Clip Effects…") { store.activeSheet = .clipInserts }
                    .disabled(store.hasOpenSheet || store.selectedClip == nil || store.telemetry.hasRecordingTake)
                Button("Fit to Duration…") { store.activeSheet = .fitBed }
                    .disabled(store.hasOpenSheet || store.selectedClip == nil || store.telemetry.hasRecordingTake)
                Button("Loop Clip…") { store.activeSheet = .clipLoop }
                    .disabled(store.hasOpenSheet || store.selectedClip == nil || store.telemetry.hasRecordingTake)
                Button("Edit Crossfade…") {
                    if let track = store.selectedTrack { store.showTransition(track, at: store.telemetry.playhead) }
                }.disabled(store.selectedTrack == nil || store.telemetry.hasRecordingTake)
                Button("Add Stereo Audio Track") { store.addWaveTrack(channels: 2) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(store.hasOpenSheet)
                Button("Add Mono Audio Track") { store.addWaveTrack(channels: 1) }
                    .disabled(store.hasOpenSheet)
                Button("Add Marker / Label Track") { store.addLabelTrack() }
                    .disabled(store.hasOpenSheet)
                Button("Add Marker at Playhead / Selection") { store.addMarker() }
                    .keyboardShortcut("b", modifiers: .command)
                    .disabled(store.hasOpenSheet)
                Divider()
                Button("Mix and Render to New Track") { store.mixAndRender(replaceOriginals: false) }
                    .disabled(store.hasOpenSheet)
                Button("Mix and Render (Replace Audible Tracks)") { store.mixAndRender(replaceOriginals: true) }
                    .disabled(store.hasOpenSheet)
                Divider()
                Button("Waveform View") { store.switchEditorMode(.waveform) }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(store.hasOpenSheet)
                Button("Multitrack View") { store.switchEditorMode(.multitrack) }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(store.hasOpenSheet)
                Button("Toggle Spectral Frequency Display") { store.showSpectralDisplay.toggle() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(store.hasOpenSheet)
                Button("Zoom to Selection") { store.zoomToSelection() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(store.hasOpenSheet)
                Button("Zoom to Fit Session") { store.fitSessionToViewport() }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(store.hasOpenSheet)
            }

            // ================================================================
            // WORKSPACE
            WorkspaceCommands(store: store)

            // EFFECTS MENU (EVERY SINGLE Built-in, Nyquist, AudioUnit & VST3!)
            // ================================================================
            CommandMenu("Effects") {
                if let lastId = store.lastAppliedEffectId {
                    let name = store.effects.first(where: { $0.id == lastId })?.name ?? lastId
                    Button("Repeat \(name)") {
                        guard !isModalOrSheetActive(store) && !isEditingText() else { return }
                        store.repeatLastEffect()
                    }
                        .keyboardShortcut("r", modifiers: .command)
                    Divider()
                }

                Button("Spectral Brush…") { store.activeSheet = .spectralBrush }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
                Button("Review Sounds…") { store.activeSheet = .repairReview }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
                Button("Show Audio Restoration") { store.revealSidebar(.restore) }
                Button("AI Audio Tools…") { store.openAudioTools(.speech) }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
                Button("Neural Quantize…") { store.openAudioTools(.timing) }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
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
                Button("Selection Statistics…") { store.activeSheet = .selectionStatistics }
                    .disabled(store.selectedTrack == nil || store.telemetry.hasRecordingTake)
                Button("Match Loudness Across Files…") { store.activeSheet = .matchFiles }
                    .disabled(store.telemetry.hasRecordingTake)
                Button("Broadcast Loudness & True Peak (LUFS)…") { store.showLoudnessSheet = true }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Plot Spectrum (FFT Curve)…") { store.showPlotSpectrumSheet = true }
                Button("Contrast (WCAG 2.0)…") { store.showContrastSheet = true }
                Button("Quick Clipping Scan (3 Samples)") { store.findClipping() }
                Divider()
                ForEach(store.effects.filter { $0.effectType == 3 }) { an in
                    Button(an.id == "builtin:Find Clipping" ? "Find Clipping by Channel…" : an.name) {
                        store.openEffectEditor(an.id)
                    }
                }
            }

            // ================================================================
            // AI & MCP MENU (Inbound Audio Gen MCP Studio + Outbound Agent Hub)
            // ================================================================
            CommandMenu("AI & MCP") {
                Button("AI Audio Tools…") { store.openAudioTools(.speech) }
                    .disabled(store.selectedTrack?.isWave != true || store.telemetry.hasRecordingTake)
                Button("Model Manager…") { store.activeSheet = .audioModels }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Divider()
                Button("AI & MCP Studio (Audio Generation)…") { store.showMCPStudioSheet = true }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Agent Hub (Local MCP Server & Provenance)…") { store.showAgentHubSheet = true }
                    .keyboardShortcut("m", modifiers: [.command, .option])
                Divider()
                Button(store.localMCPServer.isRunning ? "Stop Local MCP Server" : "Start Local MCP Server (127.0.0.1:\(store.localMCPServer.port))") {
                    if store.localMCPServer.isRunning {
                        store.localMCPServer.stop()
                    } else {
                        store.localMCPServer.start()
                    }
                }
                Divider()
                Button("Broadcast Loudness & True Peak (LUFS)…") { store.showLoudnessSheet = true }
            }

            // ================================================================
            // TRANSPORT MENU
            // ================================================================
            CommandMenu("Transport") {
                Button(store.telemetry.playing && !store.telemetry.paused ? "Pause (Space)" : "Play (Space)") { store.togglePlayPause() }
                Button("Stop") { store.stopTransport() }
                Button("Punch Recording & Loop Takes…") { store.activeSheet = .punchRecording }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Choose Takes…") { store.activeSheet = .takeEditor }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake || (store.selectedClip?.takeFolders ?? 0) == 0)
                Button("Metronome & Count-In…") { store.activeSheet = .metronome }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Recording Inputs…") { store.activeSheet = .recordingInputs }
                    .disabled(store.hasOpenSheet || store.telemetry.hasRecordingTake)
                Button("Record") { store.toggleRecord() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Jump to Start") { store.jumpToStart() }
                Button("Jump to End") { store.jumpToEnd() }
                Button("Toggle Loop Playback") { store.setLoopEnabled(!store.loopEnabled) }
                Toggle("J / K / L Shuttle", isOn: Binding(get: { store.shuttleKeys }, set: { store.shuttleKeys = $0 }))
                if store.shuttleKeys {
                    Button("Shuttle Backward (J)") { store.shuttle(-1) }
                    Button("Stop at Playhead (K)") { store.shuttle(0) }
                    Button("Shuttle Forward (L)") { store.shuttle(1) }
                    Button("Restore Standard J / K / L Keys") { store.shuttleKeys = false }
                }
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
    @State private var availableHeight: CGFloat = 872
    @State private var sidebarStartWidth: CGFloat?
    @State private var inspectorStartWidth: CGFloat?
    @FocusState private var timelineFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Top Adobe Audition Mode + Tools + Workspace Bar
            TopToolbarView(store: store)
            if store.documentOrder.count > 1 {
                DocumentTabs(store: store)
            }

            if store.telemetry.recordingPending {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Recording stopped · Take not saved").font(StudioTheme.titleFont)
                        Text("Studio couldn’t write the take to disk. Free up space, then retry to keep the audio captured so far.")
                            .font(StudioTheme.captionFont)
                    }
                    Spacer()
                    Button("Discard Recording…") { store.confirmDiscardRecording() }
                    Button("Retry") { store.stopTransport() }.buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(StudioTheme.recordRed.opacity(0.28))
                .accessibilityElement(children: .contain)
            } else if store.telemetry.recoveryFailed {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text("Studio couldn’t update the recovery copy. Save your project to a drive with available space.")
                        .font(StudioTheme.captionFont)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Save As…") { store.saveProject(saveAs: true) }
                        .disabled(store.telemetry.recording)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(StudioTheme.soloYellow.opacity(0.15))
            }

            // Error Alert Banner if engine reports an issue
            if let err = store.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(err)
                        .font(StudioTheme.captionFont)
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(err)
                    Spacer()
                    Button {
                        store.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(StudioTheme.recordRed.opacity(0.28))
                .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.recordRed.opacity(0.6)).frame(height: 1) }
            }

            // Info Banner for Analyzer / Nyquist text output
            if let info = store.infoMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(StudioTheme.auditionBlue)
                    Text(info)
                        .font(StudioTheme.captionFont)
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        store.infoMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(StudioTheme.auditionBlue.opacity(0.18))
                .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.auditionBlue.opacity(0.5)).frame(height: 1) }
            }

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    // Middle Split: Dockable Left Sidebar + Center Main Stage (Multitrack OR Waveform+Spectral)
                    HStack(spacing: 0) {
                        if store.sidebarVisible {
                            SidebarPanelsView(store: store)
                                .frame(width: store.sidebarWidth)
                                .overlay(alignment: .trailing) {
                                    Color.clear.frame(width: 7)
                                        .contentShape(Rectangle())
                                        .studioCursor(.resizeLeftRight)
                                        .onTapGesture(count: 2) { store.sidebarWidth = 290 }
                                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                            .onChanged { drag in
                                                if sidebarStartWidth == nil { sidebarStartWidth = store.sidebarWidth }
                                                store.sidebarWidth = min(360, max(245, (sidebarStartWidth ?? store.sidebarWidth) + drag.translation.width))
                                            }
                                            .onEnded { _ in sidebarStartWidth = nil })
                                        .modifier(StudioAdjustment(
                                            name: "Sidebar width", display: "\(Int(store.sidebarWidth)) points",
                                            value: store.sidebarWidth, range: 245...360, step: 10, reset: 290,
                                            set: { store.sidebarWidth = $0 }
                                        ))
                                        .help("Resize sidebar · Double-click to reset")
                                }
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
                        .guideTarget("editor")
                        .guideTarget("split")
                        .guideTarget("remove")
                        .focusable()
                        .focusEffectDisabled()
                        .focused($timelineFocused)
                    }
                    .onAppear { timelineFocused = true }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Bottom: Audition Digital Timecode Transport + Real-Time Multitrack Mixer / Meters & Scope
                    BottomDockView(store: store, dockHeight: WorkspaceLayout.dockHeight(
                        for: availableHeight, preferred: store.preferredDockHeight
                    ))
                }
                if store.inspectorVisible {
                    StudioInspector(store: store, docked: true)
                        .frame(width: store.inspectorWidth)
                        .background(StudioTheme.bgPanel)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(StudioTheme.border).frame(width: 1)
                                .frame(width: 7, alignment: .leading)
                                .contentShape(Rectangle())
                                .studioCursor(.resizeLeftRight)
                                .onTapGesture(count: 2) { store.inspectorWidth = 288 }
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { drag in
                                        if inspectorStartWidth == nil { inspectorStartWidth = store.inspectorWidth }
                                        let start = inspectorStartWidth ?? store.inspectorWidth
                                        store.inspectorWidth = min(360, max(258, start - drag.translation.width))
                                    }
                                    .onEnded { _ in inspectorStartWidth = nil })
                                .modifier(StudioAdjustment(
                                    name: "Inspector width", display: "\(Int(store.inspectorWidth)) points",
                                    value: store.inspectorWidth, range: 258...360, step: 10, reset: 288,
                                    set: { store.inspectorWidth = $0 }
                                ))
                                .help("Resize inspector · Double-click to reset")
                        }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { availableHeight = $0 }
        .background(StudioTheme.bgVoid)
        #if canImport(NeuralHub)
        .guidedHelp(store.help, document: store.helpDocument, flags: store.helpFlags) { target in
            if target == "restore" { store.revealSidebar(.restore) }
        }
        #endif
        .sheet(isPresented: $store.showingRecents) { RecentFilesSheet(store: store) }
        .sheet(item: $store.placement) { MediaPlacementSheet(store: store, placement: $0) }
        .sheet(isPresented: $store.showingRipple) { RippleEditSheet(store: store) }
        .sheet(item: $store.arranging) { ArrangementDialog(store: store, action: $0) }
        .sheet(item: $store.activeSheet) { sheet in
            switch sheet {
            case .effect(let fx):
                if fx.pluginId == "builtin:Repair" && fx.slotIndex == nil {
                    RepairSheet(store: store)
                } else {
                    EffectStudioSheetView(store: store, sheet: fx)
                }
            case .splitStems(let source):
                SplitStemsSheet(store: store, source: source)
            case .audioTools(let target):
                AudioToolsSheet(store: store, target: target)
            case .audioModels:
                AudioModelManager { store.activeSheet = nil }
            case .nyquistPrompt:
                NyquistPromptSheetView(store: store)
            case .plotSpectrum:
                PlotSpectrumSheetView(store: store)
            case .contrast:
                ContrastAnalyzerSheetView(store: store)
            case .loudness:
                LoudnessAnalyzerSheetView(store: store)
            case .mcpStudio:
                MCPStudioSheetView(store: store, mcp: store.mcpClient)
            case .agentHub:
                AgentHubSheetView(store: store, server: store.localMCPServer)
            case .deliveryQueue:
                DeliveryQueueView(store: store)
            case .matchFiles:
                MatchFilesView()
            case .selectionStatistics:
                SelectionStatisticsView(store: store)
            case .commands:
                CommandPaletteView(store: store, board: store.commandBoard)
            case .transition(let point):
                TransitionView(store: store,point: point)
            case .pasteSpecial:
                PasteSpecialView(store: store)
            case .documents:
                DocumentLibraryView(store: store)
            case .speechReview:
                SpeechReviewView(store: store)
            case .ducking:
                MusicDuckingView(store: store)
            case .syncWaveforms:
                WaveSyncView(store: store)
            case .clipLoop:
                ClipLoopView(store: store)
            case .repairReview:
                RepairReviewView(store: store)
            case .spectralBrush:
                SpectralBrushView(store: store)
            case .fitBed:
                FitDurationView(store: store)
            case .clipInserts:
                ClipInsertsView(store: store)
            case .freezeTrack:
                FreezeTrackView(store: store)
            case .mixDesk:
                MixDeskView(store: store, automation: false)
            case .writeAutomation:
                MixDeskView(store: store, automation: true)
            case .recordingInputs:
                RecordingInputsView(store: store)
            case .metronome:
                MetronomeView(store: store)
            case .punchRecording:
                PunchRecordingView(store: store)
            case .takeEditor:
                TakeEditorView(store: store)
            case .exportAudio:
                ExportStudioSheetView(store: store)
            case .importRaw:
                ImportRawSheetView(store: store)
            case .metadata:
                MetadataEditorSheetView(store: store)
            case .macros:
                MacrosBatchSheetView(store: store)
            case .preferences:
                PreferencesSheetView(store: store)
            case .workspace(let action):
                WorkspaceDialog(store: store, action: action)
            }
        }
    }
}
