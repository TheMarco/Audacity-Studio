import SwiftUI
#if canImport(NeuralHub)
import NeuralHub
#endif
import AppKit
import UniformTypeIdentifiers

// ============================================================================
// NSScrollView Horizontal Scroll Synchronizer & Playback-Follow Bridge
// ============================================================================

private final class ScrollFollowerController: NSObject {
    weak var scrollView: NSScrollView? {
        didSet {
            if oldValue !== scrollView {
                attachNotifications()
            }
        }
    }
    var onScrollOffsetChanged: ((CGFloat) -> Void)?
    var isUserScrolling: Bool = false
    var isScrubbingRuler: Bool = false
    var lastUserScrollEnd: Date = .distantPast
    private var observers: [NSObjectProtocol] = []

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    private func attachNotifications() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        guard let sv = scrollView else { return }
        sv.contentView.postsBoundsChangedNotifications = true
        let startObs = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: sv,
            queue: .main
        ) { [weak self] _ in
            self?.isUserScrolling = true
        }
        let endObs = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: sv,
            queue: .main
        ) { [weak self] _ in
            self?.isUserScrolling = false
            self?.lastUserScrollEnd = Date()
        }
        let boundsObs = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: sv.contentView,
            queue: .main
        ) { [weak self, weak sv] _ in
            guard let self, let sv else { return }
            let actualX = max(0, sv.contentView.bounds.origin.x)
            self.onScrollOffsetChanged?(actualX)
        }
        observers = [startObs, endObs, boundsObs]
    }

    var shouldSuppressAutoFollow: Bool {
        isUserScrolling || isScrubbingRuler || Date().timeIntervalSince(lastUserScrollEnd) < 1.8
    }

    @discardableResult
    func scrollHorizontally(to x: CGFloat, animated: Bool = false) -> CGFloat {
        guard let sv = scrollView, let doc = sv.documentView else { return max(0, x) }
        let maxX = max(0, doc.bounds.width - sv.contentView.bounds.width)
        let targetX = max(0, min(maxX, x))
        let curY = sv.contentView.bounds.origin.y
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                sv.contentView.animator().setBoundsOrigin(NSPoint(x: targetX, y: curY))
            }
        } else {
            sv.contentView.scroll(to: NSPoint(x: targetX, y: curY))
            sv.reflectScrolledClipView(sv.contentView)
        }
        return targetX
    }
}

private struct HorizontalScrollBridge: NSViewRepresentable {
    let controller: ScrollFollowerController

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async {
            if let sv = v.enclosingScrollView {
                controller.scrollView = sv
            }
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if controller.scrollView == nil, let sv = nsView.enclosingScrollView {
            controller.scrollView = sv
        }
    }
}

// ============================================================================
// Multitrack Timeline Workspace (Apple Pro / Logic Pro + Adobe Audition)
// ============================================================================

private struct TimelineGuide: Equatable {
    let time: Double
    let title: String
    let value: String
    var grid: String?
    var blocked = false
}

private struct TimelineGuideKey: PreferenceKey {
    static let defaultValue: TimelineGuide? = nil
    static func reduce(value: inout TimelineGuide?, nextValue: () -> TimelineGuide?) {
        if value == nil { value = nextValue() }
    }
}

/// Pinned to the visible ruler so the time never scrolls away with the clip.
private struct TimelineGuideView: View {
    let guide: TimelineGuide
    let x: CGFloat
    let rulerHeight: CGFloat

    var body: some View {
        GeometryReader { geo in
            let available = geo.size.width
            let anchor = min(available, max(0, x))
            let width = min(available - 4, guide.grid == nil ? 154 : 196)
            let accent = guide.blocked ? StudioTheme.recordRed :
                (guide.grid == nil ? StudioTheme.timecodeGreen : StudioTheme.soloYellow)
            if x >= 0 && x <= available {
                Rectangle().fill(accent.opacity(0.9))
                    .frame(width: 1)
                    .offset(x: x)
                Circle().fill(accent)
                    .frame(width: 6, height: 6)
                    .offset(x: x - 3, y: rulerHeight - 3)
            }
            HStack(spacing: 6) {
                Text(guide.title).font(StudioTheme.labelFont)
                if let grid = guide.grid {
                    Label(grid, systemImage: "grid").font(StudioTheme.badgeFont)
                }
                Text(guide.value).font(StudioTheme.valueFont)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .foregroundStyle(accent)
            .padding(.horizontal, 6)
            .frame(width: max(1, width), height: 23)
            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(accent.opacity(0.55)))
            .offset(x: max(2, min(available - width - 2, anchor - width / 2)), y: 2)
        }
    }
}

struct MultitrackEditorView: View {
    @Bindable var store: StudioStore
    @State private var hoverTimeSec: Double? = nil
    @State private var isDropTargeted: Bool = false
    @State private var fileLanding: CGPoint?
    @State private var hScrollOffset: CGFloat = 0
    @State private var timelineViewportWidth: CGFloat = 1040
    @State private var dragTargetTrackId: Int64? = nil
    @State private var draggingSourceTrackId: Int64? = nil
    @State private var scrollController = ScrollFollowerController()

    private let headerWidth: CGFloat = 246
    private let rulerHeight: CGFloat = 30

    private var timelineWidth: CGFloat {
        max(timelineViewportWidth + 160, CGFloat(store.totalTimelineDuration) * store.pixelsPerSecond)
    }

    var body: some View {
        if store.showingStartPage {
            emptySessionStage
        } else {
            timeline
        }
    }

    private var timeline: some View {
        let lanes = trackLanes
        let totalLanesHeight = max(340, (lanes.last?.bottom ?? 0) + 68)
        return VStack(spacing: 0) {
            // 1. Contextual 32pt Multitrack Tool Strip (Tools, Snap, Follow Playhead, Crossfade, Track Controls)
            GeometryReader { bar in
                multitrackContextualStrip(width: bar.size.width)
            }
            .frame(height: 36)

            // 2. Track Header Index Corner + Pixel-Locked Time Ruler
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("TRACKS")
                        .font(StudioTheme.badgeFont)
                        .foregroundStyle(StudioTheme.textMuted)
                        .tracking(0.6)
                    Spacer()

                    ProIconButton(systemName: "minus", size: 22, iconSize: 10, helpText: "Decrease Track Height") {
                        withAnimation(.easeOut(duration: 0.14)) {
                            store.trackHeight = max(96, store.trackHeight - 16)
                        }
                    }
                    ProIconButton(systemName: "plus", size: 22, iconSize: 10, helpText: "Increase Track Height") {
                        withAnimation(.easeOut(duration: 0.14)) {
                            store.trackHeight = min(200, store.trackHeight + 16)
                        }
                    }

                    Rectangle().fill(StudioTheme.borderSubtle).frame(width: 1, height: 14)

                    ProIconButton(systemName: "plus.circle.fill", size: 22, iconSize: 12, helpText: "Add Stereo Audio Track") {
                        store.addWaveTrack(channels: 2)
                    }
                    ProIconButton(systemName: "bookmark", size: 22, iconSize: 11, helpText: "Add Marker Track") {
                        store.addLabelTrack()
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: headerWidth, height: rulerHeight)
                .background(StudioTheme.bgPanel)
                .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.border).frame(width: 1) }

                GeometryReader { rulerGeo in
                    TimeRulerCanvas(
                        store: store,
                        viewportWidth: max(200, rulerGeo.size.width),
                        hScrollOffset: store.snapshot.tracks.isEmpty ? 0 : hScrollOffset,
                        height: rulerHeight,
                        scrollController: scrollController
                    )
                }
                .frame(height: rulerHeight)
                .clipped()
                .background(StudioTheme.bgVoid)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(StudioTheme.border).frame(height: 1)
            }

            // 3. Main Vertically Scrollable Multitrack Lanes OR Clean Empty Session Canvas
            if store.snapshot.tracks.isEmpty {
                emptySessionStage
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 0) {
                            // Left Track Headers Column
                            VStack(spacing: 0) {
                                ForEach(lanes) { lane in
                                    let track = lane.track
                                    TrackHeaderView(
                                        store: store,
                                        track: track,
                                        height: lane.height,
                                        isDragHighlighted: dragTargetTrackId == track.id
                                    )
                                    .id(track.id)
                                    Rectangle().fill(StudioTheme.border).frame(height: 1)
                                }

                                Button { store.addWaveTrack(channels: 2) } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 12))
                                        Text("Add Audio Track")
                                            .font(StudioTheme.controlFont)
                                    }
                                    .foregroundStyle(StudioTheme.textMuted)
                                    .frame(width: headerWidth, height: 68)
                                }
                                .buttonStyle(.plain)
                                .background(StudioTheme.bgPanel.opacity(0.45))
                            }
                            .frame(width: headerWidth)
                            .overlay(alignment: .trailing) { Rectangle().fill(StudioTheme.border).frame(width: 1) }

                            // Right Multitrack Timeline Lanes (Fixed Tile-Cached Metal Rendering!)
                            GeometryReader { vpGeo in
                                let vpW = max(1, vpGeo.size.width)
                                let visX0 = max(0, hScrollOffset - 200)
                                let visX1 = hScrollOffset + vpW + 200

                                ScrollView(.horizontal, showsIndicators: true) {
                                    ZStack(alignment: .topLeading) {
                                        // Scroll offset tracker + NSScrollView playback-follow bridge
                                        GeometryReader { g in
                                            let offset = max(0, -g.frame(in: .named("mtHScroll")).minX)
                                            HorizontalScrollBridge(controller: scrollController)
                                                .onAppear {
                                                    scrollController.onScrollOffsetChanged = { actualX in
                                                        if abs(actualX - hScrollOffset) > 0.25 {
                                                            hScrollOffset = actualX
                                                            store.multitrackScrollOffset = actualX
                                                        }
                                                    }
                                                }
                                                .onChange(of: offset, initial: true) { _, next in
                                                    if abs(next - hScrollOffset) > 0.25 {
                                                        hScrollOffset = next
                                                        store.multitrackScrollOffset = next
                                                    }
                                                }
                                                .onChange(of: store.scrollRequestToken) { _, _ in
                                                    let target = store.requestedScrollX
                                                    DispatchQueue.main.async {
                                                        let clamped = scrollController.scrollHorizontally(to: target, animated: false)
                                                        hScrollOffset = clamped
                                                        store.multitrackScrollOffset = clamped
                                                    }
                                                }
                                        }
                                        .frame(width: 1, height: 1)

                                        // Viewport-sized grid canvas (never exceeds Metal's 16,384px limit at extreme zoom!)
                                        TimelineGridBackground(
                                            store: store,
                                            duration: store.totalTimelineDuration,
                                            pps: store.pixelsPerSecond,
                                            viewportWidth: vpW,
                                            hScrollOffset: hScrollOffset,
                                            totalHeight: totalLanesHeight
                                        )
                                        .frame(width: vpW, height: totalLanesHeight)
                                        .offset(x: hScrollOffset)

                                        // Track Lanes Stack
                                        VStack(spacing: 0) {
                                            let selectedClips = store.linkedClipIDs
                                            let anySolo = store.snapshot.tracks.contains { $0.isWave && ($0.solo ?? false) }
                                            ForEach(lanes) { lane in
                                                let track = lane.track
                                                if track.isWave {
                                                    let isAudiblyMuted = !track.passesMuteAndSolo(anySolo: anySolo)
                                                    WaveTrackLaneView(
                                                        store: store,
                                                        track: track,
                                                        selectedClips: selectedClips,
                                                        laneYOrigin: lane.top,
                                                        isAlternate: lane.alternate,
                                                        isAudiblyMuted: isAudiblyMuted,
                                                        isDragTarget: dragTargetTrackId == track.id,
                                                        timelineWidth: timelineWidth,
                                                        visibleX0: visX0,
                                                        visibleX1: visX1,
                                                        height: lane.height,
                                                        hoverTimeSec: $hoverTimeSec,
                                                        dragTargetTrackId: $dragTargetTrackId,
                                                        draggingSourceTrackId: $draggingSourceTrackId,
                                                        resolveTrackAtY: { y in
                                                            lanes.first { $0.track.isWave && y >= $0.top && y < $0.bottom }?.id
                                                        }
                                                    )
                                                    .zIndex(draggingSourceTrackId == track.id ? 25 : 0)
                                                } else if track.isLabel {
                                                    LabelTrackLaneView(
                                                        store: store,
                                                        track: track,
                                                        timelineWidth: timelineWidth,
                                                        viewport: hScrollOffset...(hScrollOffset+vpW),
                                                        height: lane.height
                                                    )
                                                }
                                                Rectangle().fill(StudioTheme.border).frame(height: 1)
                                            }
                                            Color.clear.frame(width: timelineWidth, height: 68)
                                        }

                                        // Time Selection Overlay with Draggable Left/Right Boundary Handles
                                        if store.snapshot.selection.hasTimeRange {
                                            MultitrackSelectionOverlay(
                                                store: store,
                                                pps: store.pixelsPerSecond,
                                                totalHeight: totalLanesHeight,
                                                visibleX: visX0...visX1
                                            )
                                        }

                                        // Razor Skimmer Guide
                                        if (store.activeTool == .razor || store.activeTool == .razorAll),
                                           let ht = hoverTimeSec {
                                            let rx = CGFloat(store.snappedTime(ht, bypass: NSEvent.modifierFlags.contains(.option))) * store.pixelsPerSecond
                                            Rectangle()
                                                .fill(StudioTheme.recordRed.opacity(0.88))
                                                .frame(width: 1, height: totalLanesHeight)
                                                .offset(x: rx)
                                                .allowsHitTesting(false)
                                        }

                                        // Isolated 60Hz Playhead Overlay + Playback-Follow Trigger!
                                        MultitrackPlayheadOverlay(
                                            telemetry: store.telemetry,
                                            pps: store.pixelsPerSecond,
                                            totalHeight: totalLanesHeight,
                                            followMode: store.followMode,
                                            hScrollOffset: hScrollOffset,
                                            viewportWidth: vpW,
                                            scrollController: scrollController
                                        )
                                    }
                                    .frame(width: timelineWidth, height: totalLanesHeight, alignment: .topLeading)
                                    .overlay(alignment: .topLeading) {
                                        if let point = fileLanding {
                                            let lane = lanes.first { $0.track.isWave && point.y >= $0.top && point.y < $0.bottom }
                                            let time = dropTime(point.x)
                                            let label = (lane?.track.name ?? "New track") + " · " + store.formatTime(time)
                                            FileLanding(label: label, height: lane?.height ?? 60)
                                                .offset(x: time * store.pixelsPerSecond, y: lane?.top ?? max(0, totalLanesHeight - 64))
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .onDrop(of: [.fileURL], delegate: TimelineFileTarget(
                                        update: { fileLanding = $0 },
                                        accept: { providers, point in
                                            let lane = lanes.first { $0.track.isWave && point.y >= $0.top && point.y < $0.bottom }
                                            return handleFileDrop(providers, at: dropTime(point.x), on: lane?.id)
                                        }
                                    ))
                                }
                                .coordinateSpace(name: "mtHScroll")
                                .background(StudioTheme.bgCanvas)
                                .onChange(of: vpGeo.size.width, initial: true) { _, w in
                                    if w > 100 {
                                        timelineViewportWidth = w
                                        store.updateTimelineWidth(w)
                                    }
                                }
                                .onChange(of: vpGeo.frame(in: .global), initial: true) { _, rect in
                                    if rect.width > 100 {
                                        store.canvasWindowRect = rect
                                    }
                                }
                            }
                            .frame(height: totalLanesHeight)
                        }
                    }
                    .onChange(of: store.revealTrackToken) { _, _ in
                        if let id = store.selectedTrackId { proxy.scrollTo(id) }
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleFileDrop(providers)
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(StudioTheme.auditionBlue, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                            .background(StudioTheme.auditionBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .background(StudioTheme.bgCanvas)
        .overlayPreferenceValue(TimelineGuideKey.self) { guide in
            if let guide {
                TimelineGuideView(
                    guide: guide,
                    x: CGFloat(guide.time) * store.pixelsPerSecond - hScrollOffset,
                    rulerHeight: rulerHeight
                )
                .padding(.leading, headerWidth)
                .padding(.top, 36)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: store.activeTool) { _, _ in hoverTimeSec = nil }
        .onChange(of: store.snapshot.tracks.isEmpty) { _, empty in
            if empty {
                hScrollOffset = 0
                store.multitrackScrollOffset = 0
            }
        }
    }

    // MARK: - Contextual Editor Tool Strip

    private func multitrackContextualStrip(width: CGFloat) -> some View {
        let compact = width < 720
        let narrow = width < 560
        let tools: [EditTool] = narrow ? [.move, .timeSelect, .razor] : EditTool.allCases
        return HStack(spacing: compact ? 4 : 6) {
            // Editing Tools (V, T, R, ⇧R, Y, E, S, B) moved cleanly out of global toolbar!
            HStack(spacing: 2) {
                ForEach(tools) { tool in
                    ProIconButton(
                        systemName: tool.systemImage,
                        isActive: store.activeTool == tool,
                        activeColor: StudioTheme.auditionBlue,
                        size: 27,
                        iconSize: 12.5,
                        helpText: "\(tool.rawValue) (\(tool.shortcut))"
                    ) {
                        activate(tool)
                    }
                }
                if narrow {
                    Menu {
                        ForEach(EditTool.allCases) { tool in
                            Button { activate(tool) } label: {
                                Label("\(tool.rawValue)  \(tool.shortcut)", systemImage: tool.systemImage)
                            }
                        }
                    } label: {
                        Image(systemName: tools.contains(store.activeTool) ? "ellipsis" : store.activeTool.systemImage)
                            .frame(width: 25, height: 24)
                            .background(tools.contains(store.activeTool) ? Color.clear : StudioTheme.actionBlue, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain).menuStyle(.button).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Editing tools")
                    .help("Editing tools · \(store.activeTool.rawValue)")
                }
            }

            Rectangle().fill(StudioTheme.borderSubtle).frame(width: 1, height: 16)

            HStack(spacing: 2) {
                ProIconButton(systemName: "grid", isActive: store.snapEnabled, size: 27,
                              helpText: "Snap (G) · Hold Option to bypass when moving or trimming") { store.snapEnabled.toggle() }
                Menu {
                    Toggle("Clip Edges", isOn: $store.snapToEdges)
                    Toggle("Markers", isOn: $store.snapToCues)
                    Toggle("Playhead", isOn: $store.snapToPlayhead)
                    Toggle("Grid", isOn: $store.snapToGrid)
                    Divider()
                    ForEach(SnapDivision.allCases, id: \.rawValue) { division in
                        Button {
                            store.snapToGrid = true
                            store.snapDivision = division
                            store.snapEnabled = true
                        } label: {
                            if store.snapEnabled && store.snapDivision == division {
                                Label(division.label, systemImage: "checkmark")
                            } else {
                                Text(division.label)
                            }
                        }
                    }
                } label: {
                    Text(store.snapToGrid ? store.snapDivision.label : "Snap")
                        .monospacedDigit()
                        .foregroundStyle(store.snapEnabled ? StudioTheme.textPrimary : StudioTheme.textMuted)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Grid spacing")
                .help("Choose snap targets and musical grid")
            }
            ClearSoloButton(store: store)

            ProIconButton(
                systemName: "waveform.path.ecg.rectangle",
                isActive: store.showSpectralDisplay,
                activeColor: StudioTheme.muteOrange,
                size: 25,
                iconSize: 11.5,
                helpText: "Show Inline Spectral Display on All Tracks (⌘⇧D)"
            ) {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.showSpectralDisplay.toggle()
                }
            }

            if (store.selectedTrack?.clips?.count ?? 0) > 1 {
                ProIconButton(systemName: "line.diagonal.arrow", size: 25, iconSize: 11,
                              helpText: "Edit crossfade across adjacent clips") {
                    if let track = store.selectedTrack {
                        let s = store.snapshot.selection
                        store.showTransition(track, at: s.hasTimeRange ? (s.t0+s.t1)/2 : store.telemetry.playhead)
                    }
                }
            }
            if store.snapshot.selection.hasTimeRange {
                ProIconButton(systemName: "plus.magnifyingglass", size: 26,
                              helpText: "Zoom to Selection (⌘E)") { store.zoomToSelection() }
            }
            Spacer(minLength: 2)

            if store.snapshot.selection.hasSpectralRange && store.snapshot.selection.hasTimeRange {
                SpectralBandActions(store: store, compact: width < 850)
            } else if width >= 835 {
                HStack(spacing: 6) {
                    Text(store.activeTool.rawValue)
                    Text(store.activeTool.shortcut)
                        .font(StudioTheme.badgeFont)
                        .padding(.vertical, 2).padding(.horizontal, 5)
                        .background(StudioTheme.bgControl, in: RoundedRectangle(cornerRadius: 4))
                }
                .font(StudioTheme.captionFont)
                .foregroundStyle(StudioTheme.textSecondary)
                .lineLimit(1)
                Divider().frame(height: 16)
            }
            if !store.snapshot.selection.hasSpectralRange && compact {
                Menu {
                    Picker("Playback follow", selection: $store.followMode) {
                        ForEach(FollowMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                } label: {
                    Image(systemName: "arrow.right.to.line")
                        .frame(width: 23, height: 23)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Playback follow")
                .accessibilityValue(store.followMode.rawValue)
                .help("Playback follow · \(store.followMode.rawValue)")
            } else if !store.snapshot.selection.hasSpectralRange {
                Text("Follow").font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textMuted)
                Picker("Playback follow", selection: $store.followMode) {
                    ForEach(FollowMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small)
                .frame(width: 156)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(StudioTheme.bgPanel)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.border).frame(height: 1) }
    }

    private func activate(_ tool: EditTool) {
        store.activeTool = tool
        if tool == .spectralBox { store.showSpectralDisplay = true }
    }

    // MARK: - Empty session

    private var emptySessionStage: some View {
        VStack(spacing: 0) {
            if store.showingStartPage {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 112, height: 112)
                    .accessibilityHidden(true)
                    .padding(.bottom, 9)
            }
            Text(isDropTargeted ? "Drop audio to import" : (store.showingStartPage ? "Audacity Studio" : "New multitrack session"))
                .font(.system(size: store.showingStartPage ? 26 : 19, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)
            Text("Drop audio here or press ⇧⌘R to record.")
                .font(.system(size: 13))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.top, 7)
            HStack(spacing: 10) {
                Button { store.importAudioPanel() } label: {
                    Label("Import Audio…", systemImage: "square.and.arrow.down")
                        .frame(minWidth: 125)
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.actionBlue)
                .help("Import Audio (⇧⌘I)")

                Button { store.openProjectPanel() } label: {
                    Label("Open Project…", systemImage: "folder")
                        .frame(minWidth: 125)
                }
                .help("Open Project (⌘O)")
            }
            .controlSize(.large)
            .padding(.top, 24)

            HStack(spacing: 13) {
                Button("Open Recent…") { store.showingRecents = true }
                Divider().frame(height: 13)
                Button("New Stereo Track") { store.addWaveTrack(channels: 2) }
                Divider().frame(height: 13)
                Button("Load Demo Session") { store.createStarterSession() }
            }
            .font(StudioTheme.controlFont)
            .buttonStyle(.link)
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.bgCanvas)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(StudioTheme.auditionBlue, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    .background(StudioTheme.auditionBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Geometry Helpers

    private func laneHeight(for track: TrackModel) -> CGFloat {
        if track.isLabel { return 34 }
        var h = store.trackHeight
        if store.showSpectralDisplay || store.expandedSpectralTracks.contains(track.id) {
            h += 76
        }
        if store.expandedAutomationTracks.contains(track.id) {
            h += 24
        }
        return h
    }

    private struct Lane: Identifiable {
        let track: TrackModel
        let top: CGFloat
        let height: CGFloat
        let alternate: Bool
        var id: Int64 { track.id }
        var bottom: CGFloat { top + height + 1 } // Include the separator.
    }

    /// Compute every origin once. The header, waveform and drop target all
    /// share the same geometry, including expanded and marker lanes.
    private var trackLanes: [Lane] {
        var top: CGFloat = 0
        return store.snapshot.tracks.enumerated().map { index, track in
            let lane = Lane(track: track, top: top, height: laneHeight(for: track), alternate: index % 2 == 1)
            top = lane.bottom
            return lane
        }
    }

    private func dropTime(_ x: CGFloat) -> Double {
        store.snappedTime(max(0, x / max(0.001, store.pixelsPerSecond)), bypass: NSEvent.modifierFlags.contains(.option))
    }

    private func handleFileDrop(_ providers: [NSItemProvider], at position: Double? = nil, on lane: Int64? = nil) -> Bool {
        guard !providers.isEmpty, !store.telemetry.hasRecordingTake else { return false }
        let start = position ?? (store.snapshot.tracks.isEmpty ? 0 : store.telemetry.playhead)
        Task { @MainActor in
            var urls: [URL] = []
            // Read in drag order, independent of file provider completion time.
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data {
                            continuation.resume(returning: URL(dataRepresentation: data, relativeTo: nil))
                        } else { continuation.resume(returning: item as? URL) }
                    }
                }
                guard let url, url.isFileURL else {
                    store.errorMessage = "A dropped file is unavailable. No audio was inserted."
                    return
                }
                urls.append(url)
            }
            store.placement = MediaPlacement(files: urls, at: start, lane: lane)
        }
        return true
    }
}

// ============================================================================
// Isolated 60Hz Playhead Overlay + Playback-Follow Scroll Logic
// ONLY this tiny view observes `telemetry.playhead` during playback!
// ============================================================================

private struct MultitrackPlayheadOverlay: View {
    let telemetry: PlaybackTelemetryStore
    let pps: CGFloat
    let totalHeight: CGFloat
    let followMode: FollowMode
    let hScrollOffset: CGFloat
    let viewportWidth: CGFloat
    let scrollController: ScrollFollowerController

    var body: some View {
        let px = CGFloat(telemetry.playhead) * pps
        Rectangle()
            .fill(StudioTheme.recordRed)
            .frame(width: 1.5, height: totalHeight)
            .offset(x: px)
            .allowsHitTesting(false)
            .onChange(of: telemetry.playhead) { _, newTime in
                guard telemetry.playing && !telemetry.paused && followMode != .off else { return }
                guard !scrollController.shouldSuppressAutoFollow else { return }
                let headX = CGFloat(newTime) * pps
                switch followMode {
                case .off:
                    break
                case .page:
                    if headX > hScrollOffset + viewportWidth * 0.92 || headX < hScrollOffset {
                        scrollController.scrollHorizontally(to: max(0, headX - viewportWidth * 0.12), animated: false)
                    }
                case .smooth:
                    let desired = max(0, headX - viewportWidth * 0.5)
                    if abs(desired - hScrollOffset) > 1.5 {
                        scrollController.scrollHorizontally(to: desired, animated: false)
                    }
                }
            }
    }
}

// ============================================================================
// Adaptive Time Ruler with Coalesced Scrubbing & Isolated 60Hz Playhead Cap
// ============================================================================

@MainActor
private func adaptiveMajorTickSeconds(pps: CGFloat, store: StudioStore) -> (majorSec: Double, minorDivs: Int) {
    if store.timeFormat == .bars {
        let beatsPerBar = max(1, store.snapshot.timeSigUpper)
        let beatUnitScale = Double(max(1, store.snapshot.timeSigLower)) / 4.0
        let beatSec = 60.0 / (max(20.0, store.snapshot.tempo) * beatUnitScale)
        let barSec = beatSec * Double(beatsPerBar)
        let barCandidates: [(Double, Int)] = [
            (beatSec * 0.25, 4), (beatSec * 0.5, 2), (beatSec, 4),
            (barSec, beatsPerBar), (barSec * 2, 4), (barSec * 4, 4),
            (barSec * 8, 4), (barSec * 16, 4), (barSec * 32, 4)
        ]
        for (sec, divs) in barCandidates {
            if CGFloat(sec) * pps >= 88.0 { return (sec, divs) }
        }
        return (barSec * 64, 4)
    }
    let candidates: [Double] = [0.01, 0.02, 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800]
    for sec in candidates {
        if CGFloat(sec) * pps >= 88.0 {
            return (sec, 4)
        }
    }
    return (1800.0, 4)
}

private struct MultitrackSelectionOverlay: View {
    @Bindable var store: StudioStore
    let pps: CGFloat
    let totalHeight: CGFloat
    let visibleX: ClosedRange<CGFloat>

    @State private var dragStartT0: Double? = nil
    @State private var dragStartT1: Double? = nil
    @State private var edgeGuide: TimelineGuide?

    var body: some View {
        let sel = store.snapshot.selection
        let x0 = CGFloat(sel.t0) * pps
        let x1 = CGFloat(sel.t1) * pps
        let left = max(x0, visibleX.lowerBound)
        let right = min(x1, visibleX.upperBound)

        ZStack(alignment: .topLeading) {
            // A full-width selection at sample zoom can be millions of points
            // wide. Keep it out of the scroll view's layout and hit testing.
            if right > left {
                Rectangle()
                    .fill(StudioTheme.auditionBlue.opacity(0.16))
                    .frame(width: max(2, right - left), height: totalHeight)
                    .offset(x: left)
                    .allowsHitTesting(false)
            }

            // Left draggable selection edge handle (.global coordinate space = zero oscillation!)
            if visibleX.contains(x0) || dragStartT0 != nil {
                Rectangle()
                    .fill(StudioTheme.auditionBlue.opacity(0.88))
                    .frame(width: 1.5, height: totalHeight)
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .studioCursor(.resizeLeftRight)
                    .offset(x: x0 - 4.5)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { val in
                                if dragStartT0 == nil { dragStartT0 = sel.t0; dragStartT1 = sel.t1 }
                                let baseT0 = dragStartT0 ?? sel.t0
                                let fixedT1 = dragStartT1 ?? sel.t1
                                let rawT = max(0, baseT0 + Double(val.translation.width / max(0.01, pps)))
                                let bypass = NSEvent.modifierFlags.contains(.option)
                                let nextT = store.snappedTime(rawT, bypass: bypass)
                                edgeGuide = TimelineGuide(time: nextT, title: "Selection", value: store.formatTime(nextT),
                                                          grid: store.snapEnabled && !bypass ? store.snapDivision.label : nil)
                                let lo = min(nextT, fixedT1)
                                var hi = max(nextT, fixedT1)
                                if hi - lo < 0.002 { hi = lo + 0.002 }
                                store.setSelection(t0: lo, t1: hi, f0: sel.f0, f1: sel.f1)
                            }
                            .onEnded { _ in
                                edgeGuide = nil
                                dragStartT0 = nil
                                dragStartT1 = nil
                            }
                    )
            }

            // Right draggable selection edge handle
            if visibleX.contains(x1) || dragStartT0 != nil {
                Rectangle()
                    .fill(StudioTheme.auditionBlue.opacity(0.88))
                    .frame(width: 1.5, height: totalHeight)
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .studioCursor(.resizeLeftRight)
                    .offset(x: x1 - 4.5)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { val in
                                if dragStartT0 == nil { dragStartT0 = sel.t0; dragStartT1 = sel.t1 }
                                let fixedT0 = dragStartT0 ?? sel.t0
                                let baseT1 = dragStartT1 ?? sel.t1
                                let rawT = max(0, baseT1 + Double(val.translation.width / max(0.01, pps)))
                                let bypass = NSEvent.modifierFlags.contains(.option)
                                let nextT = store.snappedTime(rawT, bypass: bypass)
                                edgeGuide = TimelineGuide(time: nextT, title: "Selection", value: store.formatTime(nextT),
                                                          grid: store.snapEnabled && !bypass ? store.snapDivision.label : nil)
                                let lo = min(fixedT0, nextT)
                                var hi = max(fixedT0, nextT)
                                if hi - lo < 0.002 { hi = lo + 0.002 }
                                store.setSelection(t0: lo, t1: hi, f0: sel.f0, f1: sel.f1)
                            }
                            .onEnded { _ in
                                edgeGuide = nil
                                dragStartT0 = nil
                                dragStartT1 = nil
                            }
                    )
            }
        }
        .frame(width: 0, height: totalHeight, alignment: .topLeading)
        .preference(key: TimelineGuideKey.self, value: edgeGuide)
    }
}

private struct TimeRulerCanvas: View {
    @Bindable var store: StudioStore
    let viewportWidth: CGFloat
    let hScrollOffset: CGFloat
    let height: CGFloat
    let scrollController: ScrollFollowerController

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                let pps = max(0.01, store.pixelsPerSecond)
                let (majorSec, minorDivs) = adaptiveMajorTickSeconds(pps: pps, store: store)
                let visT0 = max(0.0, Double(hScrollOffset / pps))
                let visT1 = Double((hScrollOffset + size.width) / pps)

                let selection = store.snapshot.selection
                if selection.hasTimeRange {
                    let x0 = CGFloat(selection.t0) * pps - hScrollOffset
                    let x1 = CGFloat(selection.t1) * pps - hScrollOffset
                    let left = max(0, x0), right = min(size.width, x1)
                    if right > left {
                        let band = CGRect(x: left, y: size.height - 3, width: right - left, height: 3)
                        ctx.fill(Path(band), with: .color(StudioTheme.auditionBlue.opacity(0.72)))
                        for x in [x0, x1] where x >= 0 && x <= size.width {
                            let handle = CGRect(x: x - 2, y: size.height - 7, width: 4, height: 7)
                            ctx.fill(Path(roundedRect: handle, cornerRadius: 1), with: .color(StudioTheme.auditionBlue))
                        }
                    }
                }

                // Draw active loop region from true telemetry loop bounds (NOT stale selection!)
                if store.telemetry.loopEnabled && store.telemetry.loopEnd > store.telemetry.loopStart + 0.01 {
                    let lx0 = CGFloat(store.telemetry.loopStart) * pps - hScrollOffset
                    let lx1 = CGFloat(store.telemetry.loopEnd) * pps - hScrollOffset
                    let c0 = max(0, lx0)
                    let c1 = min(size.width, lx1)
                    if c1 > c0 {
                        let rect = CGRect(x: c0, y: 0, width: c1 - c0, height: 6)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(StudioTheme.soloYellow.opacity(0.9)))
                    }
                }

                // Draw ticks ONLY within the visible viewport window using exact integer tick index (zero float drift!)
                let firstIdx = max(0, Int(floor(visT0 / majorSec)))
                let lastIdx = Int(ceil(visT1 / majorSec)) + 1
                for tickIdx in firstIdx...lastIdx {
                    let t = Double(tickIdx) * majorSec
                    let x = CGFloat(t) * pps - hScrollOffset
                    if x >= -80 && x <= size.width + 80 {
                        var majorPath = Path()
                        majorPath.move(to: CGPoint(x: x, y: size.height - 10))
                        majorPath.addLine(to: CGPoint(x: x, y: size.height))
                        ctx.stroke(majorPath, with: .color(Color.white.opacity(0.24)), lineWidth: 0.75)

                        let label = store.formatTime(t)
                        ctx.draw(
                            Text(label)
                                .font(StudioTheme.scaleFont)
                                .foregroundStyle(StudioTheme.textSecondary),
                            at: CGPoint(x: x + 4, y: 6),
                            anchor: .topLeading
                        )

                        for m in 1..<minorDivs {
                            let mx = CGFloat(t + majorSec * Double(m) / Double(minorDivs)) * pps - hScrollOffset
                            if mx >= 0 && mx <= size.width {
                                var mp = Path()
                                mp.move(to: CGPoint(x: mx, y: size.height - 4.5))
                                mp.addLine(to: CGPoint(x: mx, y: size.height))
                                ctx.stroke(mp, with: .color(Color.white.opacity(0.11)), lineWidth: 0.6)
                            }
                        }
                    }
                }
            }

            TimeRulerPlayheadCap(
                telemetry: store.telemetry,
                pps: store.pixelsPerSecond,
                hScrollOffset: hScrollOffset
            )
        }
        .frame(width: viewportWidth, height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    scrollController.isScrubbingRuler = true
                    let sec = max(0, Double((val.location.x + hScrollOffset) / max(0.01, store.pixelsPerSecond)))
                    let target = store.snappedTime(sec, bypass: NSEvent.modifierFlags.contains(.option))
                    store.seek(to: target, coalesced: true)
                }
                .onEnded { val in
                    let sec = max(0, Double((val.location.x + hScrollOffset) / max(0.01, store.pixelsPerSecond)))
                    let target = store.snappedTime(sec, bypass: NSEvent.modifierFlags.contains(.option))
                    store.seek(to: target, coalesced: false)
                    scrollController.isScrubbingRuler = false
                }
        )
    }
}

private struct TimeRulerPlayheadCap: View {
    let telemetry: PlaybackTelemetryStore
    let pps: CGFloat
    let hScrollOffset: CGFloat

    var body: some View {
        let px = CGFloat(telemetry.playhead) * pps - hScrollOffset
        Path { p in
            p.move(to: CGPoint(x: px - 5.5, y: 1))
            p.addLine(to: CGPoint(x: px + 5.5, y: 1))
            p.addLine(to: CGPoint(x: px + 5.5, y: 9))
            p.addLine(to: CGPoint(x: px, y: 15))
            p.addLine(to: CGPoint(x: px - 5.5, y: 9))
            p.closeSubpath()
        }
        .fill(StudioTheme.recordRed)
        .allowsHitTesting(false)
    }
}

private struct TimelineGridBackground: View {
    @Bindable var store: StudioStore
    let duration: Double
    let pps: CGFloat
    let viewportWidth: CGFloat
    let hScrollOffset: CGFloat
    let totalHeight: CGFloat

    var body: some View {
        Canvas { ctx, size in
            let safePps = max(0.01, pps)
            let (rulerStep, _) = adaptiveMajorTickSeconds(pps: safePps, store: store)
            let gridStep = store.snapStepSeconds
            let showGrid = store.snapEnabled && gridStep * safePps >= 12
            let majorSec = showGrid ? gridStep : rulerStep
            let visT0 = max(0.0, Double(hScrollOffset / safePps))
            let visT1 = min(duration, Double((hScrollOffset + size.width) / safePps))
            let firstIdx = max(0, Int(floor(visT0 / majorSec)))
            let lastIdx = Int(ceil(visT1 / majorSec)) + 1
            guard firstIdx <= lastIdx else { return }
            for tickIdx in firstIdx...lastIdx {
                let t = Double(tickIdx) * majorSec
                let x = CGFloat(t) * safePps - hScrollOffset
                if x >= 0 && x <= size.width {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(path, with: .color(Color.white.opacity(showGrid && tickIdx % 4 != 0 ? 0.045 : 0.09)), lineWidth: 0.75)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// ============================================================================
// Logic Pro Track Header (Isolated Mini-Meter Leaf Observer!)
// ============================================================================

private struct TrackHeaderView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let height: CGFloat
    let isDragHighlighted: Bool

    @State private var isEditingName = false
    @State private var draftName = ""
    @FocusState private var isNameFieldFocused: Bool

    private var accent: Color { StudioTheme.trackColor(track.colorIndex) }
    private var isSelected: Bool { store.selectedTrackId == track.id }

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(accent)
                .frame(width: 3.5)
                .padding(.vertical, 6)
                .padding(.leading, 5)

            if track.isWave {
                VStack(alignment: .leading, spacing: 6) {
                    // Row 1: Track Name + Channel Badge + FX Pill
                    HStack(spacing: 5) {
                        if isEditingName {
                            TextField("Track Name", text: $draftName, onCommit: {
                                store.renameTrack(track.id, name: draftName)
                                isEditingName = false
                            })
                            .textFieldStyle(.plain)
                            .font(StudioTheme.titleFont)
                            .focused($isNameFieldFocused)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4))
                            .onAppear {
                                DispatchQueue.main.async { isNameFieldFocused = true }
                            }
                            .onChange(of: isNameFieldFocused) { _, focused in
                                if !focused && isEditingName {
                                    store.renameTrack(track.id, name: draftName)
                                    isEditingName = false
                                }
                            }
                            .onExitCommand {
                                isEditingName = false
                            }
                        } else {
                            Text(track.name)
                                .font(StudioTheme.titleFont)
                                .foregroundStyle(isSelected ? .white : StudioTheme.textPrimary)
                                .lineLimit(1)
                                .onTapGesture(count: 2) {
                                    draftName = track.name
                                    isEditingName = true
                                }
                                .draggable(store.trackDragPrefix + String(track.id)) { Text(track.name).padding(8) }
                                .help("Drag the name to reorder · Double-click to rename")
                        }

                        Spacer(minLength: 2)

                        if let end = track.frozenUntil {
                            Button { store.toggleFreeze(track) } label: {
                                Image(systemName:"snowflake").foregroundStyle(.cyan)
                            }.buttonStyle(.plain)
                            .help("Frozen through " + store.formatTime(end) + " · Click to unfreeze")
                        }
                        Text((track.channels ?? 2) == 1 ? "M" : "ST")
                            .font(StudioTheme.scaleFont.weight(.semibold))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 3))

                        let fxCount = track.rack?.slots.count ?? 0
                        Button {
                            store.selectOnlyWaveTrack(track.id)
                            store.rackTargetMaster = false
                            store.revealSidebar(.effects)
                        } label: {
                            Text(fxCount > 0 ? "FX \(fxCount)" : "FX")
                                .font(StudioTheme.scaleFont.weight(.semibold))
                                .foregroundStyle(fxCount > 0 ? .white : StudioTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    fxCount > 0 ? StudioTheme.auditionBlue : Color.white.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Open Track Effects Rack")
                    }

                    // Row 2: M / S / R / I + Automation & Spectral Toggles
                    HStack(spacing: 4) {
                        studioToggleBtn("M", active: track.mute ?? false, activeColor: StudioTheme.muteOrange) {
                            store.toggleMute(track.id)
                        }
                        SoloControl(store: store, track: track)
                        studioToggleBtn("R", active: store.armedTrackIds.contains(track.id), activeColor: StudioTheme.recordRed) {
                            store.toggleArm(track)
                        }
                        TrackMonitorToggleButton(store: store, telemetry: store.telemetry, trackId: track.id, isSelected: isSelected)

                        Spacer(minLength: 2)

                        let autoOpen = store.expandedAutomationTracks.contains(track.id)
                        ProIconButton(
                            systemName: "point.topleft.down.to.point.bottomright.curvepath",
                            isActive: autoOpen,
                            activeColor: StudioTheme.soloYellow.opacity(0.85),
                            size: 21,
                            iconSize: 10,
                            helpText: "Volume Automation"
                        ) {
                            withAnimation(.easeOut(duration: 0.14)) {
                                if autoOpen { store.expandedAutomationTracks.remove(track.id) }
                                else { store.expandedAutomationTracks.insert(track.id) }
                            }
                        }

                        let specOpen = store.expandedSpectralTracks.contains(track.id)
                        ProIconButton(
                            systemName: "waveform.path.ecg",
                            isActive: specOpen,
                            activeColor: StudioTheme.muteOrange,
                            size: 21,
                            iconSize: 10,
                            helpText: "Track Spectral Display"
                        ) {
                            withAnimation(.easeOut(duration: 0.14)) {
                                if specOpen { store.expandedSpectralTracks.remove(track.id) }
                                else { store.expandedSpectralTracks.insert(track.id) }
                            }
                        }
                    }

                    .guideTarget(isSelected ? "mix" : "")

                    // Row 3: Lightroom Volume + Pan Knob + Isolated 60Hz Mini Meter
                    HStack(spacing: 8) {
                        LightroomSlider(
                            title: "VOL",
                            value: Binding(
                                get: { Double(track.gainDb ?? 0) },
                                set: { store.setTrackGainDb(track.id, gainDb: Float($0)) }
                            ),
                            range: -48...12,
                            defaultValue: 0,
                            accent: accent,
                            valueFormatter: { String(format: "%+.1f dB", $0) },
                            compact: true,
                            adjustmentName: "\(track.name) gain", step: 0.5
                        )
                        .guideTarget(isSelected ? "level" : "")

                        StudioRotaryKnob(
                            value: Binding(
                                get: { Double(track.pan ?? 0) },
                                set: { store.setTrackPan(track.id, pan: Float($0)) }
                            ),
                            range: -1.0...1.0,
                            defaultValue: 0.0,
                            accent: accent,
                            size: 25,
                            label: panLabel(track.pan ?? 0),
                            adjustmentName: "\(track.name) pan"
                        )

                        TrackHeaderMiniMeter(telemetry: store.telemetry, trackId: track.id)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.soloYellow)
                    Text(track.name)
                        .font(StudioTheme.titleFont)
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer()
                    ProIconButton(systemName: "plus", size: 22, iconSize: 10.5, helpText: "Add Marker at Playhead (M)") {
                        store.addMarker(title: "Marker \((track.labels?.count ?? 0) + 1)")
                    }
                }
                .padding(.horizontal, 9)
            }
        }
        .frame(height: height)
        .clipped()
        .background(isDragHighlighted ? StudioTheme.auditionBlue.opacity(0.18) : (track.selected ? StudioTheme.bgElevated : StudioTheme.bgPanel))
        .contentShape(Rectangle())
        .onTapGesture {
            if track.isWave {
                store.selectOnlyWaveTrack(track.id)
            }
        }
        .modifier(TrackDropTarget(store: store, track: track))
        .contextMenu {
            TrackOrderControls(store: store, track: track)
            if track.isWave {
                Divider()
                Button("Inspect Track") {
                    store.selectOnlyWaveTrack(track.id)
                    store.openInspector()
                }
                Button("Open in Waveform & Spectral Editor") {
                    store.selectOnlyWaveTrack(track.id)
                    store.switchEditorMode(.waveform)
                }
                Divider()
                Button(track.frozenUntil == nil ? "Freeze Track…" : "Unfreeze Track") {
                    store.toggleFreeze(track)
                }.disabled(track.clips?.isEmpty != false || store.telemetry.hasRecordingTake)
                Button("Duplicate Track") { store.duplicateTrack(track.id) }
                if (track.channels ?? 1) == 2 {
                    Button("Mix Stereo Down to Mono") { store.mixToMono(track.id) }
                    Button("Split Stereo Track to 2 Mono Tracks") { store.splitStereo(track.id) }
                    Button("Swap Stereo Channels") { store.swapChannels(track.id) }
                } else {
                    Button("Make Stereo Pair…") { store.arranging = .stereo(track) }
                        .disabled(store.telemetry.hasRecordingTake)
                }
                Button("Join All Clips on Track") { store.joinClips(trackId: track.id, entireTrack: true) }
                Menu("Track Color") {
                    ForEach(0..<StudioTheme.trackColors.count, id: \.self) { ci in
                        Button(StudioTheme.trackColorNames[ci]) { store.setTrackColor(track.id, colorIndex: ci) }
                    }
                }
                Divider()
            } else {
                Button("Add Marker at Playhead") {
                    store.addMarker(title: "Marker \((track.labels?.count ?? 0) + 1)")
                }
                Divider()
            }
            Button("Delete Track", role: .destructive) { store.deleteTrack(track.id) }
        }
    }

    private func studioToggleBtn(_ title: String, active: Bool, activeColor: Color, darkTextOnActive: Bool = false, action: @escaping () -> Void) -> some View {
        let name = title == "M" ? "Mute" : (title == "S" ? "Solo" : "Arm for recording")
        return Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .frame(width: 23, height: 20)
                .foregroundStyle(active ? (darkTextOnActive ? Color.black.opacity(0.88) : .white) : StudioTheme.textSecondary)
                .background(
                    active ? activeColor : StudioTheme.bgVoid,
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name) · \(track.name)")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help("\(name) · \(track.name)")
    }

    private func panLabel(_ p: Float) -> String {
        if abs(p) < 0.03 { return "C" }
        let pct = Int((abs(p) * 100).rounded())
        return p < 0 ? "L\(pct)" : "R\(pct)"
    }
}

private struct TrackMonitorToggleButton: View {
    @Bindable var store: StudioStore
    let telemetry: PlaybackTelemetryStore
    let trackId: Int64
    let isSelected: Bool

    var body: some View {
        let active = telemetry.monitoring && isSelected
        Button {
            if telemetry.monitoring && !isSelected {
                // Switch monitored track cleanly without turning monitoring OFF!
                store.selectOnlyWaveTrack(trackId)
            } else {
                store.selectOnlyWaveTrack(trackId)
                store.toggleMonitoring()
            }
        } label: {
            Text("I")
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .frame(width: 23, height: 20)
                .foregroundStyle(active ? .white : StudioTheme.textSecondary)
                .background(active ? StudioTheme.auditionBlue : StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Input Monitoring")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help("Input Monitoring")
    }
}

private struct TrackHeaderMiniMeter: View {
    let telemetry: PlaybackTelemetryStore
    let trackId: Int64

    var body: some View {
        let m = telemetry.trackMeter(for: trackId)
        StudioLevelMeter(
            peakL: m.peakL,
            peakR: m.peakR,
            rmsL: m.rmsL,
            rmsR: m.rmsR,
            vertical: true
        )
        .frame(width: 10, height: 32)
    }
}

// ============================================================================
// Wave Track Timeline Lane
// ============================================================================

private struct WaveTrackLaneView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let selectedClips: Set<ClipAddress>
    let laneYOrigin: CGFloat
    let isAlternate: Bool
    let isAudiblyMuted: Bool
    let isDragTarget: Bool
    let timelineWidth: CGFloat
    let visibleX0: CGFloat
    let visibleX1: CGFloat
    let height: CGFloat
    @Binding var hoverTimeSec: Double?
    @Binding var dragTargetTrackId: Int64?
    @Binding var draggingSourceTrackId: Int64?
    let resolveTrackAtY: (CGFloat) -> Int64?

    @State private var selectionDragOrigin: Double? = nil
    @State private var pressPlayheadSnapshot: Double? = nil

    private var laneCursor: NSCursor {
        switch store.activeTool {
        case .timeSelect: return .iBeam
        case .razor, .razorAll, .spectralBox: return .crosshair
        case .slip: return .openHand
        default: return .arrow
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(
                    isDragTarget
                        ? StudioTheme.auditionBlue.opacity(0.14)
                        : (track.selected
                            ? Color.white.opacity(0.025)
                            : (isAlternate ? Color.white.opacity(0.01) : Color.clear))
                )
                .frame(width: timelineWidth, height: height)
                .contentShape(Rectangle())
                .studioCursor(laneCursor)
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard store.activeTool == .razor || store.activeTool == .razorAll else { return }
                        hoverTimeSec = max(0, Double(loc.x / max(0.01, store.pixelsPerSecond)))
                    case .ended:
                        hoverTimeSec = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let rawT = max(0, Double(val.location.x / max(0.01, store.pixelsPerSecond)))
                            let t = store.snappedTime(rawT, bypass: NSEvent.modifierFlags.contains(.option))
                            store.selectOnlyWaveTrack(track.id)
                            if store.activeTool == .timeSelect || store.activeTool == .move {
                                if selectionDragOrigin == nil {
                                    selectionDragOrigin = t
                                    pressPlayheadSnapshot = store.telemetry.playhead
                                }
                                if abs(val.translation.width) >= 6, let origin = selectionDragOrigin {
                                    store.setSelection(t0: origin, t1: t)
                                } else if !NSEvent.modifierFlags.contains(.shift) {
                                    store.seek(to: t, coalesced: true)
                                }
                            }
                        }
                        .onEnded { val in
                            let rawT = max(0, Double(val.location.x / max(0.01, store.pixelsPerSecond)))
                            let t = store.snappedTime(rawT, bypass: NSEvent.modifierFlags.contains(.option))
                            if store.activeTool == .razor {
                                store.razorSplit(trackId: track.id, at: t)
                            } else if store.activeTool == .razorAll {
                                store.razorSplitAll(at: t)
                            } else if abs(val.translation.width) < 6 {
                                if NSEvent.modifierFlags.contains(.shift) {
                                    let sel = store.snapshot.selection
                                    let prevPh = pressPlayheadSnapshot ?? store.telemetry.playhead
                                    let anchor = sel.hasTimeRange ? (abs(t - sel.t0) < abs(t - sel.t1) ? sel.t1 : sel.t0) : prevPh
                                    store.setSelection(t0: anchor, t1: t)
                                } else {
                                    store.setSelection(t0: t, t1: t)
                                }
                                store.seek(to: t, coalesced: false)
                            }
                            selectionDragOrigin = nil
                            pressPlayheadSnapshot = nil
                        }
                )

            ForEach(track.clips ?? []) { clip in
                MultitrackClipView(
                    store: store,
                    track: track,
                    clip: clip,
                    isSelected: selectedClips.contains(ClipAddress(track, clip)),
                    laneYOrigin: laneYOrigin,
                    isAudiblyMuted: isAudiblyMuted || clip.muted == true,
                    visibleX0: visibleX0,
                    visibleX1: visibleX1,
                    laneHeight: height,
                    hoverTimeSec: $hoverTimeSec,
                    dragTargetTrackId: $dragTargetTrackId,
                    draggingSourceTrackId: $draggingSourceTrackId,
                    resolveTrackAtY: resolveTrackAtY
                )
            }
        }
        .frame(width: timelineWidth, height: height, alignment: .topLeading)
    }
}

// ============================================================================
// Fixed Tile-Cached Audio Clip Block
// - Smooth .global coordinate space drags (ZERO oscillation!)
// - Accurate Trim & Slip live waveform preview
// - Cross-track vertical clip move + Mute/Solo dimming
// - Time Select, Shift+Click Extend, Razor Skimmer & Spectral Box over clips!
// ============================================================================

private struct MultitrackClipView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let clip: ClipModel
    let isSelected: Bool
    let laneYOrigin: CGFloat
    let isAudiblyMuted: Bool
    let visibleX0: CGFloat
    let visibleX1: CGFloat
    let laneHeight: CGFloat
    @Binding var hoverTimeSec: Double?
    @Binding var dragTargetTrackId: Int64?
    @Binding var draggingSourceTrackId: Int64?
    let resolveTrackAtY: (CGFloat) -> Int64?

    @State private var hoveringHeader = false
    @State private var hoveringClip = false
    @State private var moveStart: Double?
    @State private var constrainedMove = false
    @State private var snapLanding: SnapLanding?
    @State private var incompatibleTrack = false
    @State private var bypassSnap = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffsetY: CGFloat = 0
    @State private var trimLeftDeltaPx: CGFloat = 0
    @State private var trimRightDeltaPx: CGFloat = 0
    @State private var slipPreviewSec: Double = 0
    @State private var fadeInPreviewSec: Double = 0
    @State private var fadeOutPreviewSec: Double = 0
    @State private var clipSelectOriginSec: Double? = nil

    private var accent: Color { StudioTheme.trackColor(clip.colorIndex) }
    private var showSpectral: Bool { store.showSpectralDisplay || store.expandedSpectralTracks.contains(track.id) }
    private var showAutomation: Bool { store.activeTool == .envelope || store.expandedAutomationTracks.contains(track.id) }

    // Resting clips retain sample-accurate bounds, even below 20 milliseconds.
    private var previewStartSec: Double {
        guard trimLeftDeltaPx != 0 else { return clip.start }
        let dt = Double(trimLeftDeltaPx / max(0.01, store.pixelsPerSecond))
        let requested = store.landing(at: clip.start + dt, excluding: clip.id, bypass: bypassSnap).start
        return max(track.trimBounds(for: clip).lowerBound, min(clip.end - 1 / trackSampleRate, requested))
    }

    private var loopTail: Bool {
        clip.loopCell == true && track.loopCells(containing: clip).last?.id == clip.id
    }

    private var previewEndSec: Double {
        guard trimRightDeltaPx != 0 else { return clip.end }
        let dt = Double(trimRightDeltaPx / max(0.01, store.pixelsPerSecond))
        if store.activeTool == .stretch {
            return track.stretchEnd(for: clip, delta: dt)
        }
        let requested = store.landing(at: clip.end + dt, excluding: clip.id, bypass: bypassSnap).start
        if loopTail, let first = track.loopCells(containing: clip).first {
            return min(86400, max(first.end, requested))
        }
        return max(clip.start + 1 / trackSampleRate, min(track.trimBounds(for: clip).upperBound, requested))
    }

    private var previewDurationSec: Double {
        max(0, previewEndSec - previewStartSec)
    }

    private var clipWidth: CGFloat {
        max(6, CGFloat(previewDurationSec) * store.pixelsPerSecond)
    }

    private var editGuide: TimelineGuide? {
        var time: Double
        var action: String
        if let moveStart {
            if incompatibleTrack {
                let message = track.channels == 1 ? "Use a mono track" : "Use a stereo track"
                return TimelineGuide(time: moveStart, title: message, value: "", blocked: true)
            }
            time = constrainedMove ? moveStart : snapLanding?.anchor ?? moveStart
            action = constrainedMove ? "Clip edge" : snapLanding?.label ?? "Move"
        } else if trimLeftDeltaPx != 0 {
            time = previewStartSec
            action = "Trim in"
        } else if trimRightDeltaPx != 0 {
            time = previewEndSec
            action = store.activeTool == .stretch ? "Stretch" : loopTail ? "Loop end" : "Trim out"
        } else if fadeInPreviewSec > 0 || fadeOutPreviewSec > 0 {
            let fadeIn = fadeInPreviewSec > 0
            let duration = fadeIn ? fadeInPreviewSec : fadeOutPreviewSec
            return TimelineGuide(time: fadeIn ? clip.start + duration : clip.end - duration,
                                 title: fadeIn ? "Fade in" : "Fade out",
                                 value: store.formatTime(duration, duration: true))
        } else { return nil }
        let grid = store.snapEnabled && !bypassSnap && store.activeTool != .stretch &&
            abs(time - store.snappedTime(time)) <= 0.5 / trackSampleRate
        return TimelineGuide(time: time, title: action, value: store.formatTime(time),
                             grid: grid ? store.snapDivision.label : nil)
    }

    private var clipX: CGFloat {
        max(0, CGFloat(moveStart ?? previewStartSec) * store.pixelsPerSecond)
    }

    private var trackSampleRate: Double {
        max(1, track.sampleRate ?? store.snapshot.sampleRate)
    }

    private func freqForInlineSpecY(_ u: Double) -> Double {
        let nyquist = trackSampleRate * 0.5
        if store.spectrogramScaleMode == 1 {
            return 20.0 * pow(nyquist / 20.0, u)
        } else if store.spectrogramScaleMode == 2 {
            let m0 = 2595.0 * log10(1.0 + 20.0 / 700.0)
            let m1 = 2595.0 * log10(1.0 + nyquist / 700.0)
            return 700.0 * (pow(10.0, (m0 + u * (m1 - m0)) / 2595.0) - 1.0)
        }
        return 20.0 + u * (nyquist - 20.0)
    }

    private func inlineSpectralSelectionRect(sliceT0: Double, sliceT1: Double) -> CGRect? {
        let sel = store.snapshot.selection
        guard store.selectedTrackId == track.id, sel.hasTimeRange && sel.hasSpectralRange && sliceT1 > sliceT0 else { return nil }
        let span = sliceT1 - sliceT0
        let x0 = CGFloat((sel.t0 - sliceT0) / span)
        let x1 = CGFloat((sel.t1 - sliceT0) / span)
        guard x1 > 0 && x0 < 1 else { return nil }
        let nyquist = trackSampleRate * 0.5
        func normF(_ hz: Double) -> CGFloat {
            let f = max(20.0, min(nyquist, hz))
            if store.spectrogramScaleMode == 1 {
                return CGFloat(log(f / 20.0) / log(nyquist / 20.0))
            } else if store.spectrogramScaleMode == 2 {
                let m0 = 2595.0 * log10(1.0 + 20.0 / 700.0)
                let m1 = 2595.0 * log10(1.0 + nyquist / 700.0)
                let mf = 2595.0 * log10(1.0 + f / 700.0)
                return CGFloat((mf - m0) / max(1.0, m1 - m0))
            }
            return CGFloat((f - 20.0) / max(1.0, nyquist - 20.0))
        }
        let y0 = normF(sel.f0)
        let y1 = normF(sel.f1)
        let cx0 = max(0, min(1, x0))
        let cx1 = max(0, min(1, x1))
        return CGRect(x: cx0, y: min(y0, y1), width: max(0.002, cx1 - cx0), height: max(0.005, abs(y1 - y0)))
    }

    var body: some View {
        let headerH: CGFloat = 20
        let bodyH = max(24, laneHeight - headerH - 6)
        let isStereo = (track.channels ?? 1) >= 2
        let pps = max(0.01, store.pixelsPerSecond)

        // Viewport-windowed slice mapped to ACTUAL previewStartSec..previewEndSec (plus live slip preview!)
        let localStart = max(0, visibleX0 - clipX)
        let localEnd = min(clipWidth, visibleX1 - clipX)
        let sliceW = min(max(4000, visibleX1 - visibleX0 + 200), max(0, localEnd - localStart))
        let sliceStartSec: Double = {
            if store.activeTool == .stretch && abs(trimRightDeltaPx) > 0.5 {
                let u0 = Double(localStart / max(1, clipWidth))
                return clip.start + u0 * clip.duration
            }
            return previewStartSec + Double(localStart / pps) - slipPreviewSec
        }()
        let sliceEndSec: Double = {
            if store.activeTool == .stretch && abs(trimRightDeltaPx) > 0.5 {
                let u1 = Double((localStart + sliceW) / max(1, clipWidth))
                return clip.start + u1 * clip.duration
            }
            return min(clip.seqEnd, sliceStartSec + Double(sliceW / pps))
        }()
        let cols = max(32, min(1536, Int(sliceW * 1.25)))
        let stickyTitleOffset = min(max(0, localStart), max(0, clipWidth - 110))

        VStack(spacing: 0) {
            // Flat Refined Clip Header Strip (smooth .global coordinate space move + sticky title!)
            HStack(spacing: 5) {
                Circle()
                    .fill(isAudiblyMuted ? StudioTheme.textMuted : accent)
                    .frame(width: 5.5, height: 5.5)

                if (clip.takeFolders ?? 0) > 0 {
                    Image(systemName:"square.stack.3d.up").font(.caption2).help("Recorded takes · Right-click to choose")
                }
                if let insert = clip.clipRack {
                    let bypass = ClipInsertChain.decode(insert)?.bypass == true
                    Text(bypass ? "FX OFF" : "FX")
                        .font(.caption2.bold()).foregroundStyle(bypass ? .secondary : .primary)
                        .padding(.horizontal, 4).background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 3))
                        .help("Clip effects · Right-click to edit")
                }
                if clip.loopCell == true {
                    Image(systemName: "repeat").font(.caption2).help("Loop · Drag the final edge to resize")
                } else if (clip.groupId ?? -1) >= 0 {
                    Image(systemName: store.suspendGroups ? "link.badge.plus" : "link")
                        .font(.caption2).opacity(store.suspendGroups ? 0.4 : 1)
                }
                if clip.timeLocked == true { Image(systemName: "lock.fill").font(.caption2).help("Locked in time") }
                Text(clip.name.isEmpty ? track.name : clip.name)
                    .font(StudioTheme.captionFont)
                    .foregroundStyle(.white.opacity(isAudiblyMuted ? 0.52 : 0.94))
                    .lineLimit(1)

                if isAudiblyMuted {
                    Text("MUTED")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.muteOrange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 3))
                }

                Spacer(minLength: 2)

                if abs(clip.stretchRatio - 1.0) > 0.01 {
                    Text(String(format: "%.0f%%", clip.stretchRatio * 100))
                        .font(StudioTheme.scaleFont.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 3))
                }
                if clip.centShift != 0 {
                    Text(String(format: "%+.1fst", Double(clip.centShift) / 100.0))
                        .font(StudioTheme.scaleFont.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.leading, 7 + stickyTitleOffset)
            .padding(.trailing, 7)
            .frame(width: clipWidth, height: headerH, alignment: .leading)
            .background {
                ZStack {
                    StudioTheme.bgElevated
                    accent.opacity(isSelected ? 0.40 : (hoveringHeader ? 0.34 : 0.22))
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.black.opacity(0.38)).frame(height: 1)
            }
            .contentShape(Rectangle())
            .onHover { hoveringHeader = $0 }
            .help("Double-click to rename · Drag to move · Option-drag to bypass snapping")
            .onTapGesture(count: 2) {
                if clip.transitionShape != nil { store.showTransition(track, at: (clip.start+clip.end)/2) }
                else if !store.telemetry.hasRecordingTake { store.arranging = .rename(track, clip) }
            }
            .studioCursor(moveStart != nil ? .closedHand : (store.activeTool == .move || store.activeTool == .slip ? .openHand : .arrow))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(clip.name.isEmpty ? track.name : clip.name)
            .accessibilityValue("Start \(store.formatTime(clip.start)), duration \(store.formatTime(clip.duration, duration: true))")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction {
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                store.openInspector()
            }
            .onTapGesture {
                store.selectPart(track, clip, extending: NSEvent.modifierFlags.contains(.command))
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { val in
                        guard clip.timeLocked != true, store.activeTool == .move || store.activeTool == .slip else { return }
                        if !isSelected { store.selectPart(track, clip) }
                        if store.activeTool == .slip {
                            let rawDt = Double(val.translation.width / pps)
                            slipPreviewSec = max(-clip.trimRight, min(clip.trimLeft, rawDt))
                            moveStart = nil
                            dragOffsetY = 0
                        } else {
                            draggingSourceTrackId = track.id
                            bypassSnap = NSEvent.modifierFlags.contains(.option)
                            dragOffsetY = val.translation.height
                            let probeY = laneYOrigin + laneHeight * 0.5 + val.translation.height
                            let multi = store.selectedParts(track, clip).count > 1
                            let hoveredTrack = multi ? track.id : resolveTrackAtY(probeY)
                            if multi { dragOffsetY = 0 }
                            dragTargetTrackId = (hoveredTrack != track.id) ? hoveredTrack : nil
                            let destination = dragTargetTrackId.flatMap { id in
                                store.snapshot.tracks.first { $0.id == id }
                            } ?? track
                            let landing = store.landing(at: clip.start + Double(val.translation.width / pps), moving: clip, bypass: bypassSnap)
                            snapLanding = landing
                            let requested = landing.start
                            incompatibleTrack = destination.channels != track.channels
                            let resolved = incompatibleTrack || multi ? requested :
                                destination.previewStart(for: clip, requested: requested, sameTrack: destination.id == track.id)
                            moveStart = resolved
                            constrainedMove = abs(requested - resolved) > 0.5 / trackSampleRate
                        }
                    }
                    .onEnded { val in
                        let dt = Double(val.translation.width / pps)
                        let destTrack = dragTargetTrackId
                        let landing = moveStart
                        snapLanding = nil
                        moveStart = nil
                        dragOffsetY = 0
                        slipPreviewSec = 0
                        dragTargetTrackId = nil
                        draggingSourceTrackId = nil
                        if incompatibleTrack {
                            incompatibleTrack = false
                            return
                        }
                        guard clip.timeLocked != true, store.activeTool == .move || store.activeTool == .slip else { return }
                        if store.activeTool == .slip {
                            store.slipClip(trackId: track.id, clipId: clip.id, deltaSeconds: dt)
                        } else {
                            let nextStart = landing ?? store.snappedTime(clip.start + dt, bypass: bypassSnap)
                            store.moveClip(trackId: track.id, clipId: clip.id, newStart: nextStart, destTrackId: destTrack)
                        }
                    }
            )

            // Clip Audio Body: Fixed Tile-Cached Stereo Metal GPU Waveform (+ Optional Spectrogram)
            let wfTotalH = showSpectral ? bodyH * 0.52 : bodyH
            let showEdgeHandles = clip.timeLocked != true && clipWidth >= 28 && store.activeTool != .razor && store.activeTool != .razorAll && store.activeTool != .envelope && store.activeTool != .spectralBox
            let showFadeHandles = clipWidth >= 56 && store.activeTool != .razor && store.activeTool != .razorAll && store.activeTool != .envelope && store.activeTool != .spectralBox

            ZStack(alignment: .topLeading) {
                StudioTheme.bgVoid
                    .frame(width: clipWidth, height: bodyH)
                    .allowsHitTesting(false)

                if sliceW >= 2 && sliceEndSec > sliceStartSec + 1e-5 {
                    let sliceL = store.fetchWaveformSlice(trackId: track.id, clip: clip, channel: 0, t0: sliceStartSec, t1: sliceEndSec, columns: cols)
                    let sliceR = isStereo ? store.fetchWaveformSlice(trackId: track.id, clip: clip, channel: 1, t0: sliceStartSec, t1: sliceEndSec, columns: cols) : nil
                    // The scroll cache extends past the viewport on both sides.
                    let x0 = store.multitrackScrollOffset - clipX - localStart
                    let x1 = x0 + max(1, store.lastViewportWidth)
                    let scale = store.waveformMagnification.scale(
                        zoom: store.timelineMagnification, left: sliceL, right: sliceR,
                        visible: Double(x0 / sliceW)..<Double(x1 / sliceW))
                    let channelHeight = isStereo ? max(10, (wfTotalH - 1) * 0.5) : wfTotalH
                    VStack(spacing: 1) {
                        ForEach(0..<(isStereo ? 2 : 1), id: \.self) { channel in
                            let slice = channel == 0 ? sliceL : (sliceR ?? sliceL)
                            MetalWaveformView(
                                peaks: slice.peaks,
                                revision: slice.revision,
                                accentColor: accent,
                                backgroundColor: StudioTheme.bgVoid,
                                gainScale: scale,
                                fadeInFraction: localStart < 2 ? Float(fadeInPreviewSec / max(0.01, sliceEndSec - sliceStartSec)) : 0,
                                fadeOutFraction: (clipWidth - (localStart + sliceW)) < 2 ? Float(fadeOutPreviewSec / max(0.01, sliceEndSec - sliceStartSec)) : 0
                            )
                            .frame(width: sliceW, height: channelHeight)
                        }

                        if showSpectral {
                            let sw = max(48, min(512, Int(sliceW * 0.75)))
                            let sh = 64
                            let spec = store.fetchSpectrogramSlice(
                                trackId: track.id, clip: clip, channel: -1,
                                t0: sliceStartSec, t1: sliceEndSec, width: sw, height: sh
                            )
                            MetalSpectrogramView(
                                pixels: spec.pixels,
                                texWidth: spec.width,
                                texHeight: spec.height,
                                revision: spec.revision,
                                colormap: store.spectrogramColormap,
                                selectionNormalized: inlineSpectralSelectionRect(sliceT0: sliceStartSec, sliceT1: sliceEndSec)
                            )
                            .frame(width: sliceW, height: max(20, bodyH - wfTotalH - 1))
                        }
                    }
                    .frame(width: sliceW, height: bodyH, alignment: .topLeading)
                    .overlay(alignment: .topLeading) {
                        if scale >= 1.05, min(x1, sliceW) - max(0, x0) > 110 {
                            Text(String(format: "↕ %.1f×", scale))
                                .font(StudioTheme.scaleFont.monospacedDigit())
                                .foregroundStyle(StudioTheme.textSecondary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(StudioTheme.bgVoid.opacity(0.82), in: RoundedRectangle(cornerRadius: 4))
                                .offset(x: max(0, x0) + 13, y: 4)
                        }
                    }
                    .offset(x: localStart)
                    .allowsHitTesting(false)
                }

                // Left & Right Trim / Time-Stretch Edge Handles (hidden on short clips or Razor/Envelope/Spectral tools!)
                if showEdgeHandles {
                    HStack {
                        Rectangle()
                            .fill(Color.white.opacity(0.001))
                            .frame(width: 8, height: bodyH)
                            .studioCursor(.resizeLeftRight)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { val in
                                        bypassSnap = NSEvent.modifierFlags.contains(.option)
                                        trimLeftDeltaPx = val.translation.width
                                    }
                                    .onEnded { val in
                                        let target = previewStartSec
                                        trimLeftDeltaPx = 0
                                        store.trimClipLeft(trackId: track.id, clipId: clip.id, newStart: target)
                                    }
                            )
                        Spacer()
                        Rectangle()
                            .fill(Color.white.opacity(0.001))
                            .frame(width: 8, height: bodyH)
                            .studioCursor(.resizeLeftRight)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { val in
                                        bypassSnap = NSEvent.modifierFlags.contains(.option)
                                        trimRightDeltaPx = val.translation.width
                                    }
                                    .onEnded { val in
                                        let target = previewEndSec
                                        trimRightDeltaPx = 0
                                        if store.activeTool == .stretch {
                                            let newDur = target - clip.start
                                            let ratio = clip.stretchRatio * (newDur / max(1 / trackSampleRate, clip.duration))
                                            store.setClipStretch(trackId: track.id, clipId: clip.id, ratio: ratio)
                                        } else if loopTail, let first = track.loopCells(containing: clip).first {
                                            store.setClipLoop(track, clip, duration: target - first.start)
                                        } else {
                                            store.trimClipRight(trackId: track.id, clipId: clip.id, newEnd: target)
                                        }
                                    }
                            )
                    }
                }

                // Fade-In & Fade-Out Diamonds (hidden on short clips < 56px or Razor/Envelope/Spectral tools!)
                if showFadeHandles {
                    let visible = hoveringClip || isSelected || fadeInPreviewSec > 0 || fadeOutPreviewSec > 0
                    HStack {
                        fadeHandle(isFadeIn: true)
                        Spacer()
                        fadeHandle(isFadeIn: false)
                    }
                    .padding(.top, 2)
                    .padding(.horizontal, 9)
                    .opacity(visible ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: visible)
                }

                // Automation Envelope Overlay (positioned ABOVE handles when interactive, sized strictly to waveform area!)
                if showAutomation || !clip.envelope.isEmpty {
                    EnvelopeOverlayView(
                        store: store,
                        trackId: track.id,
                        sampleRate: track.sampleRate ?? store.snapshot.sampleRate,
                        clip: clip,
                        width: clipWidth,
                        height: wfTotalH,
                        interactive: showAutomation
                    )
                }
            }
            .frame(height: bodyH)
            .contentShape(Rectangle())
            // Keep Razor skimmer guide visible while hovering directly over clips, AND clear on exit!
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    guard store.activeTool == .razor || store.activeTool == .razorAll else { return }
                    hoverTimeSec = max(0, min(clip.end, clip.start + Double(loc.x / pps)))
                case .ended:
                    hoverTimeSec = nil
                }
            }
            // Audacity/Audition clip body drag: selects time in .move & .timeSelect, slips in .slip, marquee in .spectralBox!
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { val in
                        if !isSelected {
                            store.selectOnlyWaveTrack(track.id)
                            store.selectedClipId = clip.id
                        }
                        let specTop = wfTotalH + 1
                        let startsInSpectrum = showSpectral && val.startLocation.y >= specTop
                        if startsInSpectrum && (store.activeTool == .spectralBox || store.activeTool == .move) {
                            let specH = max(20, bodyH - specTop)
                            let a = 1 - Double((val.startLocation.y - specTop) / specH)
                            let b = 1 - Double((val.location.y - specTop) / specH)
                            let band = SelectionModel.spectralBounds(a, b, height: specH)
                            let t0 = max(clip.start, min(clip.end, clip.start + Double(val.startLocation.x / pps)))
                            let t1 = max(clip.start, min(clip.end, clip.start + Double(val.location.x / pps)))
                            store.setSelection(t0: t0, t1: t1, f0: freqForInlineSpecY(band.lowerBound),
                                               f1: freqForInlineSpecY(band.upperBound))
                        } else if store.activeTool == .timeSelect || store.activeTool == .move {
                            let rawStart = min(clip.end, clip.start + Double(val.startLocation.x / pps))
                            let rawCur = min(clip.end, clip.start + Double(val.location.x / pps))
                            let bypass = NSEvent.modifierFlags.contains(.option)
                            let start = clipSelectOriginSec ?? store.snappedTime(rawStart, bypass: bypass)
                            if clipSelectOriginSec == nil { clipSelectOriginSec = start }
                            store.setSelection(t0: start, t1: store.snappedTime(rawCur, bypass: bypass))
                        } else if store.activeTool == .slip {
                            let rawDt = Double(val.translation.width / pps)
                            slipPreviewSec = max(-clip.trimRight, min(clip.trimLeft, rawDt))
                        }
                    }
                    .onEnded { val in
                        if store.activeTool == .timeSelect || store.activeTool == .move {
                            clipSelectOriginSec = nil
                        } else if store.activeTool == .slip {
                            let dt = Double(val.translation.width / pps)
                            slipPreviewSec = 0
                            store.slipClip(trackId: track.id, clipId: clip.id, deltaSeconds: dt)
                        }
                    }
            )
            // Single immediate click handler (ZERO 300ms double-tap delay & ZERO swallowed rapid Razor/Envelope clicks!)
            .onTapGesture { loc in
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                let clickCount = NSApp.currentEvent?.clickCount ?? 1
                if clickCount >= 2 && store.activeTool == .move {
                    store.switchEditorMode(.waveform)
                    return
                }
                let rawClickTime = max(clip.start, min(clip.end, clip.start + Double(loc.x / pps)))
                let clickTime = store.snappedTime(rawClickTime, bypass: NSEvent.modifierFlags.contains(.option))
                if store.activeTool == .razor {
                    store.razorSplit(trackId: track.id, at: clickTime)
                } else if store.activeTool == .razorAll {
                    store.razorSplitAll(at: clickTime)
                } else if store.activeTool == .envelope {
                    let normY = 1.0 - max(0, min(1, Double(loc.y / max(1, wfTotalH))))
                    store.setEnvelopePoint(trackId: track.id, clipId: clip.id, time: rawClickTime, gain: normY * EnvelopeOverlayView.gainLimit)
                } else {
                    if NSEvent.modifierFlags.contains(.shift) {
                        let sel = store.snapshot.selection
                        let anchor = sel.hasTimeRange ? (abs(clickTime - sel.t0) < abs(clickTime - sel.t1) ? sel.t1 : sel.t0) : store.telemetry.playhead
                        store.setSelection(t0: anchor, t1: clickTime)
                    } else {
                        store.setSelection(t0: clickTime, t1: clickTime)
                    }
                    store.seek(to: clickTime)
                }
            }
        }
        .frame(width: clipWidth, height: laneHeight - 6)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.white.opacity(0.85) : accent.opacity(0.45),
                    lineWidth: isSelected ? 1.25 : 0.75
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: isSelected)
        )
        .onHover { hoveringClip = $0 }
        .opacity(incompatibleTrack ? 0.32 : (isAudiblyMuted ? 0.42 : 1.0))
        .preference(key: TimelineGuideKey.self, value: editGuide)
        .offset(x: clipX, y: 3 + (abs(dragOffsetY) > 12 ? dragOffsetY : 0))
        .zIndex(moveStart != nil ? 10 : 0)
        .contextMenu {
            ClipArrangementMenu(store: store, track: track, clip: clip)
            Divider()
            Button("Inspect Clip") {
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                store.openInspector()
            }
            Button("Edit in Waveform & Spectral View") {
                store.selectOnlyWaveTrack(track.id)
                store.selectedClipId = clip.id
                store.switchEditorMode(.waveform)
            }
            Button("Split Stems…") { store.openStemSplit(track: track, clip: clip) }
                .disabled(store.telemetry.hasRecordingTake)
            Button("AI Audio Tools…") { store.openAudioTools(.speech, track: track, clip: clip) }
                .disabled(store.telemetry.hasRecordingTake)
            Button("Neural Quantize…") { store.openAudioTools(.timing, track: track, clip: clip) }
                .disabled(store.telemetry.hasRecordingTake)
            Button("Restore Audio") { store.openRestoration(track: track, clip: clip) }
                .disabled(store.telemetry.hasRecordingTake)
            Divider()
            Button("Split Clip at Playhead (Razor)") { store.razorSplit(trackId: track.id, at: store.telemetry.playhead) }
            Button("Punch Recording & Loop Takes…") {
                store.selectPart(track,clip)
                store.activeSheet = .punchRecording
            }.disabled(store.telemetry.hasRecordingTake)
            if (clip.takeFolders ?? 0) > 0 {
                Button("Choose Takes…") {
                    store.selectPart(track,clip)
                    store.activeSheet = .takeEditor
                }.disabled(store.telemetry.hasRecordingTake)
            }
            Button("Clip Effects…") {
                store.selectPart(track, clip)
                store.activeSheet = .clipInserts
            }.disabled(store.telemetry.hasRecordingTake)
            Button("Fit to Duration…") {
                store.selectPart(track, clip)
                store.activeSheet = .fitBed
            }.disabled(store.telemetry.hasRecordingTake)
            Button(clip.loopCell == true ? "Edit Loop…" : "Loop Clip…") {
                store.selectPart(track, clip)
                store.activeSheet = .clipLoop
            }.disabled(store.telemetry.hasRecordingTake)
            Button("Duplicate Clip") { store.duplicateClip(trackId: track.id, clipId: clip.id) }
            Menu("Fade In") {
                Button("0.25s Cosine S-Curve") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.25, curve: 1) }
                Button("0.50s Cosine S-Curve") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 0.50, curve: 1) }
                Button("1.00s Logarithmic") { store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: 1.00, curve: 2) }
            }
            Menu("Fade Out") {
                Button("0.25s Cosine S-Curve") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.25, curve: 1) }
                Button("0.50s Cosine S-Curve") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 0.50, curve: 1) }
                Button("1.00s Logarithmic") { store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: 1.00, curve: 2) }
            }
            Button("Reset Volume Envelope") { store.clearEnvelope(trackId: track.id, clipId: clip.id) }
            Divider()
            Button("Delete Clip", role: .destructive) { store.deleteClip(trackId: track.id, clipId: clip.id, ripple: false) }
            Button("Ripple Delete Clip", role: .destructive) { store.deleteClip(trackId: track.id, clipId: clip.id, ripple: true) }
        }
    }

    private func fadeHandle(isFadeIn: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.white.opacity(0.84))
                .frame(width: 7, height: 7)
                .rotationEffect(.degrees(45))
        }
        .frame(width: 16, height: 16)
        .contentShape(Rectangle())
        .studioCursor(.resizeLeftRight)
        .help(isFadeIn ? "Drag right to create Fade-In" : "Drag left to create Fade-Out")
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { val in
                    let dx = isFadeIn ? max(0, val.translation.width) : max(0, -val.translation.width)
                    let sec = min(clip.duration * 0.85, Double(dx / max(0.01, store.pixelsPerSecond)))
                    if isFadeIn { fadeInPreviewSec = sec } else { fadeOutPreviewSec = sec }
                }
                .onEnded { _ in
                    if isFadeIn {
                        if fadeInPreviewSec > 0.02 {
                            store.applyClipFadeIn(trackId: track.id, clipId: clip.id, duration: fadeInPreviewSec, curve: 1)
                        }
                        fadeInPreviewSec = 0
                    } else {
                        if fadeOutPreviewSec > 0.02 {
                            store.applyClipFadeOut(trackId: track.id, clipId: clip.id, duration: fadeOutPreviewSec, curve: 1)
                        }
                        fadeOutPreviewSec = 0
                    }
                }
        )
    }
}

// ============================================================================
// Interactive Automation Envelope Curve Overlay
// CRITICAL: .gesture & .onTapGesture attached BEFORE .position(pos) so hit areas stay 18x18!
// ============================================================================

private struct EnvelopeOverlayView: View {
    @Bindable var store: StudioStore
    let trackId: Int64
    let sampleRate: Double
    let clip: ClipModel
    let width: CGFloat
    let height: CGFloat
    let interactive: Bool

    @State private var draggingIndex: Int? = nil
    @State private var dragPreviewPos: CGPoint? = nil

    static let gainLimit = 4.0
    private var maxGain: Double { Self.gainLimit }

    private func pointPos(_ pt: EnvelopePointModel) -> CGPoint {
        if draggingIndex == pt.index, let preview = dragPreviewPos {
            return preview
        }
        let u = clip.duration > 0 ? (pt.t - clip.start) / clip.duration : 0
        let x = CGFloat(max(0, min(1, u))) * width
        let y = CGFloat(1.0 - max(0, min(1, pt.val / maxGain))) * height
        return CGPoint(x: x, y: y)
    }

    private func dragTime(_ point: EnvelopePointModel, x: CGFloat) -> Double {
        let time = clip.start + Double(x / max(1, width)) * clip.duration
        return clip.envelopeDragTime(point, to: time, rate: sampleRate)
    }

    private func drawEnvelope(_ points: ArraySlice<EnvelopePointModel>, in path: inout Path) {
        // Only actual control points get handles. The trim edges use the
        // interpolated gains even when every handle is outside the clip.
        var previous = CGPoint(x: 0, y: (1 - (clip.envelopeStartGain ?? 1) / maxGain) * height)
        if points.startIndex == 0, let first = points.first { previous.y = pointPos(first).y }
        path.move(to: previous)
        func segment(to next: CGPoint) {
            let length = next.x - previous.x
            let a = height - previous.y
            let b = height - next.y
            if clip.envelopeExponential == true, length > 2, a > 0, b > 0, abs(a - b) > 1 {
                let steps = min(32, Int(ceil(length / 2)))
                let factor = pow(b / a, 1 / Double(steps))
                var level = a
                for i in 1..<steps {
                    level *= factor
                    path.addLine(to: CGPoint(x: previous.x + length * CGFloat(i) / CGFloat(steps), y: height - level))
                }
            }
            path.addLine(to: next)
            previous = next
        }
        for point in points { segment(to: pointPos(point)) }
        let endY = points.endIndex == clip.envelope.endIndex && !points.isEmpty
            ? previous.y : (1 - (clip.envelopeEndGain ?? 1) / maxGain) * height
        segment(to: CGPoint(x: width, y: endY))
    }

    var body: some View {
        let points = clip.visibleEnvelope
        ZStack(alignment: .topLeading) {
            Path { path in drawEnvelope(points, in: &path) }
            .stroke(StudioTheme.soloYellow.opacity(interactive ? 0.92 : 0.60), lineWidth: interactive ? 1.5 : 1.0)
            .allowsHitTesting(false)

            if interactive {
                ForEach(points) { pt in
                    let pos = pointPos(pt)
                    // Fade curves can have dozens of points within a few pixels.
                    // Preserve every hit target while keeping the curve readable.
                    let stride = width / max(0.000001, clip.duration)
                    let index = pt.index
                    let dense = (index > 0 && index < clip.envelope.count &&
                        (pt.t - clip.envelope[index - 1].t) * stride < 10) ||
                        (index + 1 < clip.envelope.count && index >= 0 &&
                        (clip.envelope[index + 1].t - pt.t) * stride < 10)
                    let diameter: CGFloat = dense && draggingIndex != index ? 4 : 9
                    ZStack {
                        Circle()
                            .fill(StudioTheme.soloYellow)
                            .frame(width: diameter, height: diameter)
                            .overlay(Circle().stroke(Color.black.opacity(0.85), lineWidth: dense ? 0.5 : 1))
                    }
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
                    .studioCursor(.pointingHand)
                    .onTapGesture(count: 2) {
                        store.removeEnvelopePoint(trackId: trackId, clipId: clip.id, index: pt.index)
                    }
                    .onTapGesture(count: 1) {
                        // Consume single tap so clip body doesn't create a duplicate point on top of this handle!
                    }
                    .gesture(
                        DragGesture(minimumDistance: 3, coordinateSpace: .named("envOverlay"))
                            .onChanged { val in
                                draggingIndex = pt.index
                                let time = dragTime(pt, x: val.location.x)
                                dragPreviewPos = CGPoint(
                                    x: clip.duration > 0 ? (time - clip.start) / clip.duration * width : 0,
                                    y: max(0, min(height, val.location.y))
                                )
                            }
                            .onEnded { val in
                                let clampedY = max(0, min(height, val.location.y))
                                let newT = dragTime(pt, x: val.location.x)
                                let newGain = (1.0 - Double(clampedY / max(1, height))) * maxGain
                                draggingIndex = nil
                                dragPreviewPos = nil
                                store.moveEnvelopePoint(trackId: trackId, clipId: clip.id, index: pt.index, time: newT, gain: newGain)
                            }
                    )
                    .position(pos)
                }
            }
        }
        .frame(width: width, height: height)
        .coordinateSpace(name: "envOverlay")
    }
}

// ============================================================================
// Marker / Label Track Lane
// ============================================================================

// A transcript can contain tens of thousands of cues. Construct just
// the badges that fit in this viewport and expand them as the user zooms.
struct VisibleCue: Identifiable {
    let label: LabelModel
    var id: Int64 { label.id }
    var count = 1
    var lastStart: Double
    var end: Double
    var x: CGFloat
    var width: CGFloat
    var title: String {
        guard count > 1 else { return label.title }
        return "\(count) cues"
    }
    static func layout(_ labels: [LabelModel], viewport: ClosedRange<CGFloat>, scale: CGFloat) -> [Self] {
        guard scale.isFinite, scale > 0 else { return [] }
        let first = max(0,viewport.lowerBound), last = viewport.upperBound
        var result = [Self]()
        for label in labels {
            let start = CGFloat(label.t0)*scale
            if start > last { continue }
            let right = max(start+86, CGFloat(label.t1)*scale)
            if right < first { continue }
            // A partly visible word at the left edge keeps its actual
            // position relative to the next word as the timeline scrolls.
            let x = max(first-90,start)
            if let prev = result.last, x-prev.x < 90 {
                let i = result.count-1
                result[i].count += 1
                result[i].lastStart = max(prev.lastStart,label.t0)
                result[i].end = max(prev.end,label.t1)
                result[i].width = 86
                continue
            }
            if let previous = result.last {
                result[result.count-1].width = min(previous.width,x-previous.x-4)
            }
            result.append(Self(label:label,lastStart:label.t0,end:label.t1,x:x,
                               width:min(max(86, (label.t1 > label.t0 ? right-x : 166)),last-first)))
        }
        return result
    }
}

private struct LabelTrackLaneView: View {
    @Bindable var store: StudioStore
    let track: TrackModel
    let timelineWidth: CGFloat
    let viewport: ClosedRange<CGFloat>
    let height: CGFloat

    private func select(_ item: VisibleCue) {
        if item.count == 1 { store.jumpToCue(item.label); return }
        if item.lastStart == item.label.t0 {
            store.jumpToCue(item.label)
            store.revealSidebar(.markers)
            return
        }
        let start = item.label.t0
        store.setSelection(t0:start,t1:item.end)
        store.seek(to:start)
        store.zoomToSelection()
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(StudioTheme.bgVoid.opacity(0.5))
                .frame(width: timelineWidth, height: height)
                .contentShape(Rectangle())
                .onTapGesture { loc in
                    let t = max(0, Double(loc.x / max(0.01, store.pixelsPerSecond)))
                    store.setSelection(t0: t, t1: t)
                    store.seek(to: t)
                }

            ForEach(VisibleCue.layout(track.labels ?? [],viewport:viewport,scale:store.pixelsPerSecond)) { item in
                let lbl = item.label
                let tint = lbl.cueKind == 3 ? Color.mint : StudioTheme.soloYellow
                Button { select(item) } label: {
                    HStack(spacing: 4) {
                        Image(systemName:item.count > 1 ? "rectangle.stack.fill" :
                                (lbl.cueKind == 3 ? "quote.bubble.fill" : "bookmark.fill"))
                            .font(.system(size:9)).foregroundStyle(tint)
                        Text(item.title)
                            .font(StudioTheme.captionFont)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    .padding(.horizontal,7)
                    .frame(width:item.width,height:21,alignment:.leading)
                    .background(tint.opacity(0.18),in:RoundedRectangle(cornerRadius:4))
                    .overlay(RoundedRectangle(cornerRadius:4).strokeBorder(tint.opacity(0.6),lineWidth:0.75))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.count > 1 ? "Show these \(item.count) cues" : lbl.title)
                .offset(x:item.x,y:(height-21)/2)
                .contextMenu {
                    if item.count > 1 {
                        Button("Show \(item.count) Cues") { select(item) }
                        Button("Browse Markers") { store.revealSidebar(.markers) }
                    } else {
                        Button("Jump to Marker") { store.seek(to:lbl.t0) }
                        Button("Delete Marker",role:.destructive) { store.deleteMarker(trackId:track.id,labelId:lbl.id) }
                    }
                }
            }
        }
        .frame(width: timelineWidth, height: height, alignment: .topLeading)
    }
}
