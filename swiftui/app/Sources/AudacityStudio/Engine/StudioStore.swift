import SwiftUI
import AppKit
import Accelerate
import UniformTypeIdentifiers
import CAudacityEngine
#if canImport(NeuralHub)
import NeuralHub
import AVFoundation
#endif

// ============================================================================
// High-Frequency 60Hz Playback & Metering Telemetry Store (Isolated from StudioStore!)
// Only playhead overlays, timecode readout, meters, and RTA observe this object,
// preventing 60fps SwiftUI redraw storms across tracks, clips, toolbar, and sidebar!
// ============================================================================

@Observable
@MainActor
final class PlaybackTelemetryStore {
    var playhead: Double = 0.0
    var playing: Bool = false
    var paused: Bool = false
    var recording: Bool = false
    var countInSeconds = 0
    var punchStatus = ""
    var recordingPending = false
    var recoveryFailed = false
    var hasRecordingTake: Bool { recording || recordingPending }
    var monitoring: Bool = false
    var loopEnabled: Bool = false
    var loopStart: Double = 0.0
    var loopEnd: Double = 0.0
    var speed: Double = 1.0
    var shuttle: Double = 0
    var sampleRate: Double = 48000.0

    var masterMeter: ChannelMeterReading = ChannelMeterReading()
    var inputMeter: ChannelMeterReading = ChannelMeterReading()
    var trackMeters: [Int64: ChannelMeterReading] = [:]
    var masterPeakHoldL: Float = -120
    var masterPeakHoldR: Float = -120
    var masterClipped: Bool = false

    // Live 2048-pt FFT RTA & aligned stereo goniometer scope
    var scopeLeft: [Float] = Array(repeating: 0, count: 1024)
    var scopeRight: [Float] = Array(repeating: 0, count: 1024)
    var liveSpectrumDb: [Float] = Array(repeating: -96, count: 128)
    var stereoCorrelation: Float = 1.0

    // Live ITU-R BS.1770-4 Loudness (M/S/I/LRA) & 4x True Peak (dBTP)
    var lufsMomentary: Float = -70.0
    var lufsShortTerm: Float = -70.0
    var lufsIntegrated: Float = -70.0
    var lufsRange: Float = 0.0
    var truePeakL: Float = -120.0
    var truePeakR: Float = -120.0
    var truePeakMax: Float = -120.0
    var lufsHasSignal: Bool = false
    var lufsIncomplete = false

    func trackMeter(for trackId: Int64) -> ChannelMeterReading {
        trackMeters[trackId] ?? ChannelMeterReading()
    }
}

// ============================================================================
// Primary Document, Workspace & Engine Coordinator Store
// ============================================================================

@Observable
@MainActor
final class StudioStore {
    #if canImport(NeuralHub)
    let help = GuideSession(editor: "Audacity Studio", registry: EditorGuide.registry, book: EditorGuide.book)
    private(set) var helpDocument = UUID().uuidString

    var helpFlags: [String] {
        var flags = [String]()
        if snapshot.tracks.contains(where: { $0.isWave && $0.clips?.isEmpty == false }) {
            flags.append("audio")
        }
        if selectedTrack?.clips?.isEmpty == false { flags.append("source") }
        if editorMode == .waveform {
            flags.append("wave")
            if waveformSelections.count == 1, let selection = waveformGainRange {
                flags.append("range")
                let tracks = snapshot.tracks.filter { $0.isWave && $0.selected }
                if tracks.count == 1, tracks.first?.id == selectedTrackId,
                   selectedTrack?.clips?.contains(where: { clip in
                       clip.start <= selection.lowerBound && selection.upperBound <= clip.end
                       && selection.upperBound - selection.lowerBound < clip.end - clip.start
                   }) == true {
                    flags.append("editRange")
                }
            }
        } else {
            flags.append("multi")
        }
        if snapshot.hasNoiseProfile { flags.append("profile") }
        return flags
    }
    #endif

    // Isolated 60Hz telemetry + fixed power-of-two multiresolution tile cache + Dual MCP
    let telemetry = PlaybackTelemetryStore()
    let tileCache = AudioTileCache()
    @ObservationIgnored private(set) lazy var mcpClient = MCPClientManager()
    @ObservationIgnored private(set) lazy var localMCPServer = LocalMCPServerManager()

    // MARK: - Core Engine State
    var isEngineReady: Bool = false
    var snapshot: ProjectSnapshot = ProjectSnapshot()
    var picture: PictureGuide?
    var monitoredPicture: (id: UUID, duration: Double)?
    var documentOrder = [Int64]()
    var inactiveDocuments = [Int64: DocumentViewState]()
    var currentDocument: Int64 = 0
    var documentAlias = ""
    var documentShelf = DocumentShelf()

    // Catalogs from AU3 Engine
    var effects: [EffectDescriptor] = []
    var exportFormats: [ExportFormatModel] = []
    var devices: AudioDevicesResponse = AudioDevicesResponse(hosts: [], outputs: [], inputs: [])
    var deviceConfig: AudioDeviceConfig = AudioDeviceConfig()

    // MARK: - Workspace & Tool State
    var editorMode: EditorMode = .multitrack
    var activeTool: EditTool = .move
    var activeSidebarTab: SidebarTab = .effects
    var activeBottomTab: BottomDockTab = .mixer
    var workspacePreset: WorkspacePreset = .multitrack
    private(set) var customWorkspace: String?
    var workspaceName: String { customWorkspace ?? workspacePreset.rawValue }
    var showInspector = false
    var inspectorWidth: CGFloat = 288
    var soloInspector = false
    var showSidebar: Bool = true
    var showBottomDock: Bool = true
    private var restoreMixerOnReturn = true
    var sidebarWidth: CGFloat = 290
    var preferredDockHeight: CGFloat?
    var isEditorFocused = false
    private(set) var showingStartPage = false
    @ObservationIgnored let workspaceDefaults: UserDefaults
    private(set) var savedWorkspaces: [String: WorkspaceLayout] = [:]
    var showSpectralDisplay: Bool = false
    var spectralSplitRatio: CGFloat = 0.48
    var spectrogramColormap: Int = 0         // 0=Audition Magma, 1=Glacier, 2=Monochrome
    var spectrogramFftSize: Int = 1024
    var spectrogramScaleMode: Int = 1        // 0=Linear, 1=Logarithmic, 2=Mel

    // Timeline Zoom, Scroll, Follow & Snap (supports 0.05 px/s multi-hour fit .. 24,000 px/s sample edit!)
    var waveformMagnification: WaveformMagnification = .automatic {
        didSet { workspaceDefaults.set(waveformMagnification.rawValue, forKey: "Studio.waveformMagnification") }
    }
    var timelineMagnification: Double { Double(pixelsPerSecond / fittedScale) }
    // A fixed 2000x ceiling makes a 128-sample repair unreachable on long recordings.
    var minimumWaveformSpan: Double {
        let rate = max(1, selectedTrack?.sampleRate ?? snapshot.sampleRate)
        return min(0.0005, max(0.001, 256 / rate) / activeTrackDuration)
    }
    var waveformTimeZoom: Double { 1 / max(minimumWaveformSpan, waveformViewEndFrac - waveformViewStartFrac) }
    var pixelsPerSecond: CGFloat = 95.0
    var lastViewportWidth: CGFloat = 1040.0
    var multitrackScrollOffset: CGFloat = 0.0
    var scrollRequestToken: Int = 0
    var revealTrackToken = 0
    var requestedScrollX: CGFloat = 0.0
    var canvasWindowRect: CGRect = .zero
    var selectionAnchor: Double? = nil
    var followMode: FollowMode = .page
    var trackHeight: CGFloat = 112.0
    var snapEnabled: Bool = true
    var snapDivision: SnapDivision = .eighth
    var timeFormat: TimeDisplayFormat = .hmsMs
    var loopEnabled: Bool = false
    var shuttleKeys = UserDefaults.standard.bool(forKey: "shuttleKeys") {
        didSet {
            UserDefaults.standard.set(shuttleKeys,forKey: "shuttleKeys")
            if !shuttleKeys && telemetry.shuttle != 0 { stopTransport() }
        }
    }
    var recordOverdub: Bool = true
    var recordNewTrack: Bool = false
    var metronome = MetronomeSettings()
    var pendingPunch: (track: Int64, clip: Int64, folders: Int)?
    var armedTrackIds: Set<Int64> = []
    var recordInputs: [InputAssignment] = []
    var expandedAutomationTracks: Set<Int64> = []
    var expandedSpectralTracks: Set<Int64> = []

    // Waveform Editor independent zoom/scroll viewport (0..1 normalized within full active track)
    var waveformViewStartFrac: Double = 0.0
    var waveformViewEndFrac: Double = 1.0

    // Selection & Focus
    var selectedTrackId: Int64? = nil {
        didSet {
            if oldValue != selectedTrackId {
                selectedRackSlotIndex = nil
                editingChannel = .both
                collectedRanges = []
            }
        }
    }
    var editingChannel: WaveChannel = .both
    var collectedRanges = [Range<Double>]()
    var selectedClipId: Int64? = nil
    var additionalClips = Set<ClipAddress>()
    var suspendGroups = false
    var showingRipple = false
    var arranging: ArrangementSheet?
    let trackDragPrefix = "studio-track-" + UUID().uuidString + "-"
    var nudgeUnit: ClipStep = .millisecond
    var snapToEdges = true
    var snapToCues = true
    var snapToPlayhead = false
    var snapToGrid = true
    var monitorMono = false { didSet { updateMonitor() } }
    var monitorDim = false { didSet { updateMonitor() } }
    var listenTrack: Int64? { didSet { updateMonitor() } }

    private func updateMonitor() {
        if isEngineReady { au_monitor_output(monitorMono, monitorDim, listenTrack ?? -1) }
    }
    var rackTargetMaster: Bool = false {
        didSet { if oldValue != rackTargetMaster { selectedRackSlotIndex = nil } }
    }
    var realtimeRackTargetId: Int64? {
        if rackTargetMaster { return -1 }
        guard let track = selectedTrack, track.id == selectedTrackId, track.isWave, track.selected else { return nil }
        return track.id
    }
    var selectedRackSlotIndex: Int? = nil
    var copiedRack: SavedRack?
    var chainLibrary = EffectChainLibrary()
    var copiedClipRack: ClipInsertChain?
    var rackParamsGeneration: Int = 0
    enum RepeatOperation {
        case effect, waveformGain(Double), spectral(Double?), restoration(RestorationEdit)
    }
    typealias LastEdit = (id: String, track: Int64, parameters: String?, operation: RepeatOperation, channel: WaveChannel)
    var lastEffect: LastEdit?
    var lastAppliedEffectId: String? { lastEffect?.id }

    // Media Pool
    var mediaPool: [MediaPoolItem] = []
    let recents = RecentLibrary()
    var showingRecents = false
    var placement: MediaPlacement?

    // Unified Single Modal Sheet (prevents multi-.sheet stacking & permanent shortcut lockouts!)
    let commandBoard = CommandBoard()
    var activeSheet: ActiveStudioSheet? = nil

    var showNyquistPromptSheet: Bool {
        get { if case .nyquistPrompt = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .nyquistPrompt } else if case .nyquistPrompt = activeSheet { activeSheet = nil } }
    }
    var showPlotSpectrumSheet: Bool {
        get { if case .plotSpectrum = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .plotSpectrum } else if case .plotSpectrum = activeSheet { activeSheet = nil } }
    }
    var showContrastSheet: Bool {
        get { if case .contrast = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .contrast } else if case .contrast = activeSheet { activeSheet = nil } }
    }
    var showLoudnessSheet: Bool {
        get { if case .loudness = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .loudness } else if case .loudness = activeSheet { activeSheet = nil } }
    }
    var showMCPStudioSheet: Bool {
        get { if case .mcpStudio = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .mcpStudio } else if case .mcpStudio = activeSheet { activeSheet = nil } }
    }
    var showAgentHubSheet: Bool {
        get { if case .agentHub = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .agentHub } else if case .agentHub = activeSheet { activeSheet = nil } }
    }
    var deliveryIntent: DeliveryIntent = .mix
    var showExportSheet: Bool {
        get { if case .exportAudio = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .exportAudio } else if case .exportAudio = activeSheet { activeSheet = nil } }
    }
    var showImportRawSheet: Bool {
        get { if case .importRaw = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .importRaw } else if case .importRaw = activeSheet { activeSheet = nil } }
    }
    var showMetadataSheet: Bool {
        get { if case .metadata = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .metadata } else if case .metadata = activeSheet { activeSheet = nil } }
    }
    var showMacrosSheet: Bool {
        get { if case .macros = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .macros } else if case .macros = activeSheet { activeSheet = nil } }
    }
    var showPreferencesSheet: Bool {
        get { if case .preferences = activeSheet { return true }; return false }
        set { if newValue { activeSheet = .preferences } else if case .preferences = activeSheet { activeSheet = nil } }
    }

    // Loudness Target & AI Provenance Ledger
    var loudnessTargetPreset: LoudnessTargetPreset = .youtubeSpotify
    var provenanceLog: [AIProvenanceEntry] = []

    var hasOpenSheet: Bool { activeSheet != nil }

    // Status, Info & Error Toast
    var statusMessage: String = "Ready"
    var infoMessage: String? = nil
    var errorMessage: String? = nil
    var waveformCacheGeneration: Int = 0
    @ObservationIgnored private var lastPlayedSelection: SelectionModel? = nil

    // Cached 2048-pt vDSP FFT resources (allocated ONCE, zero per-frame alloc, excluded from @Observable!)
    @ObservationIgnored private let fftN = 2048
    @ObservationIgnored private let fftLog2n: vDSP_Length = 11
    @ObservationIgnored nonisolated(unsafe) private let fftSetup: FFTSetup?
    @ObservationIgnored private let fftWindow: [Float]
    @ObservationIgnored private var scratchScopeL: [Float] = Array(repeating: 0, count: 2048)
    @ObservationIgnored private var scratchScopeR: [Float] = Array(repeating: 0, count: 2048)
    @ObservationIgnored private var scratchWinL: [Float] = Array(repeating: 0, count: 2048)
    @ObservationIgnored private var scratchWinR: [Float] = Array(repeating: 0, count: 2048)
    @ObservationIgnored private var scratchRealL: [Float] = Array(repeating: 0, count: 1024)
    @ObservationIgnored private var scratchImagL: [Float] = Array(repeating: 0, count: 1024)
    @ObservationIgnored private var scratchRealR: [Float] = Array(repeating: 0, count: 1024)
    @ObservationIgnored private var scratchImagR: [Float] = Array(repeating: 0, count: 1024)
    @ObservationIgnored private var scratchMagL: [Float] = Array(repeating: 0, count: 1024)
    @ObservationIgnored private var scratchMagR: [Float] = Array(repeating: 0, count: 1024)

    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastTickDate: Date = Date()
    @ObservationIgnored private var masterHoldTimerL: Double = 0
    @ObservationIgnored private var masterHoldTimerR: Double = 0
    @ObservationIgnored private var lastSeekDispatchTime: TimeInterval = 0
    @ObservationIgnored private let decoder = JSONDecoder()

    init(workspaceDefaults: UserDefaults = .standard) {
        self.workspaceDefaults = workspaceDefaults
        waveformMagnification = WaveformMagnification(
            rawValue: workspaceDefaults.string(forKey: "Studio.waveformMagnification") ?? ""
        ) ?? .automatic
        let n = 2048
        fftSetup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))
        fftWindow = (0..<n).map { i in
            0.5 * (1.0 - cos(2.0 * Float.pi * Float(i) / Float(n - 1)))
        }
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    // MARK: - Lifecycle

    func bootEngine() {
        guard !isEngineReady else { return }

        let resDir = resolveResourcesDirectory()
        let ok = resDir.withCString { au_engine_init($0) }
        if !ok {
            errorMessage = String(cString: au_engine_last_error())
            return
        }

        isEngineReady = true
        loadMetronome()
        loadUserPreferences()
        restoreWorkspacePreferences()
        loadProvenanceLedger()
        reloadCatalogs()
        refreshSnapshot()
        showingStartPage = snapshot.tracks.isEmpty && !hasStartupLayout
        localMCPServer.attach(store: self)
        startPollingTimer()
        statusMessage = "Ready  •  \(effects.count) effects & plugins loaded"
    }

    func loadUserPreferences() {
        if let dict: [String: String] = fetchJSON(au_prefs_get_json()) {
            if let v = dict["/Studio/RecordOverdub"] {
                recordOverdub = (v == "1" || v.lowercased() == "true")
            }
            if let v = dict["/Studio/RecordNewTrack"] {
                recordNewTrack = (v == "1" || v.lowercased() == "true")
            }
        }
    }

    func saveUserPreferences(devices: AudioDeviceConfig, overdub: Bool, newTrack: Bool) -> Bool {
        var settings = devices
        settings.recordOverdub = overdub
        settings.recordNewTrack = newTrack
        guard let data = try? JSONEncoder().encode(settings),
              let payload = String(data: data, encoding: .utf8),
              payload.withCString({ au_devices_set_config_json($0) }) else { return false }
        recordOverdub = overdub
        recordNewTrack = newTrack
        deviceConfig = devices
        return true
    }

    func formatTime(_ seconds: Double, duration: Bool = false) -> String {
        formatTimecode(
            seconds,
            format: timeFormat,
            tempo: snapshot.tempo,
            sampleRate: snapshot.sampleRate,
            timeSigUpper: snapshot.timeSigUpper,
            timeSigLower: snapshot.timeSigLower,
            duration: duration
        )
    }

    func shutdownEngine() {
        localMCPServer.stop()
        mcpClient.cancelAllJobs()
        mcpClient.stopAudition()
        pollTimer?.invalidate()
        pollTimer = nil
        if isEngineReady {
            au_engine_shutdown()
            isEngineReady = false
        }
    }

    private func resolveResourcesDirectory() -> String {
        if let bundleShare = Bundle.main.resourceURL?.appendingPathComponent("share").path,
           FileManager.default.fileExists(atPath: bundleShare + "/nyquist-runtime") {
            return bundleShare
        }
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("share").path
            if FileManager.default.fileExists(atPath: candidate + "/nyquist-runtime") {
                return candidate
            }
            dir.deleteLastPathComponent()
        }
        return ""
    }

    private func startPollingTimer() {
        pollTimer?.invalidate()
        lastTickDate = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickRealtimeState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func smoothMeterLevel(current: Float, incoming: Float, dt: Double, releaseDbPerSec: Float = 24.0) -> Float {
        if incoming > -119.0 && incoming >= current {
            return incoming
        }
        let decayed = current - releaseDbPerSec * Float(dt)
        if incoming > -119.0 {
            return max(incoming, decayed)
        }
        return max(-120.0, decayed)
    }

    /// Zero-allocation 60Hz telemetry poll using typed C ABI structs (`au_transport_poll_fast`, `au_meter_poll_fast`).
    /// Only updates `self.telemetry`, keeping `StudioStore` completely quiet during playback!
    private func tickRealtimeState() {
        guard isEngineReady else { return }
        let now = Date()
        let dt = min(0.1, max(1.0 / 120.0, now.timeIntervalSince(lastTickDate)))
        lastTickDate = now

        au_engine_pump_events()

        // 1. Typed zero-allocation transport poll
        let wasRecording = telemetry.recording
        let wasPending = telemetry.recordingPending
        if let tSnap = pollTransport() {
            if abs(telemetry.playhead - tSnap.playhead) > 1e-6 { telemetry.playhead = tSnap.playhead }
            if telemetry.playing != tSnap.playing { telemetry.playing = tSnap.playing }
            if telemetry.paused != tSnap.paused { telemetry.paused = tSnap.paused }
            if telemetry.monitoring != tSnap.monitoring { telemetry.monitoring = tSnap.monitoring }
            if telemetry.loopEnabled != tSnap.loop_enabled {
                telemetry.loopEnabled = tSnap.loop_enabled
                loopEnabled = tSnap.loop_enabled
            }
            if telemetry.loopStart != tSnap.loop_start { telemetry.loopStart = tSnap.loop_start }
            if telemetry.loopEnd != tSnap.loop_end { telemetry.loopEnd = tSnap.loop_end }
            if abs(telemetry.speed - tSnap.speed) > 1e-4 { telemetry.speed = tSnap.speed }
            if abs(telemetry.sampleRate - tSnap.sample_rate) > 0.5 { telemetry.sampleRate = tSnap.sample_rate }

            if (wasRecording && !tSnap.recording) || wasPending != tSnap.recording_pending {
                refreshSnapshot(invalidateWaveforms: true)
            }
        }

        // 2. Typed lock-free meter poll (never takes apiMutex, zero heap allocation!)
        var mSnap = AUMeterSnapshot()
        if au_meter_poll_fast(&mSnap) {
            let active = (telemetry.playing && !telemetry.paused) || telemetry.recording || telemetry.monitoring
            let release: Float = active ? 24.0 : 48.0

            var nextMaster = telemetry.masterMeter
            let inMaster = mSnap.master
            nextMaster.peakL = smoothMeterLevel(current: nextMaster.peakL, incoming: active ? inMaster.peak_l : -120, dt: dt, releaseDbPerSec: release)
            nextMaster.peakR = smoothMeterLevel(current: nextMaster.peakR, incoming: active ? inMaster.peak_r : -120, dt: dt, releaseDbPerSec: release)
            nextMaster.rmsL  = smoothMeterLevel(current: nextMaster.rmsL,  incoming: active ? inMaster.rms_l  : -120, dt: dt, releaseDbPerSec: release * 0.85)
            nextMaster.rmsR  = smoothMeterLevel(current: nextMaster.rmsR,  incoming: active ? inMaster.rms_r  : -120, dt: dt, releaseDbPerSec: release * 0.85)
            nextMaster.clipped = inMaster.clipped
            if nextMaster != telemetry.masterMeter {
                telemetry.masterMeter = nextMaster
            }

            // Master Peak Hold with 1.0s dwell (strict change guard prevents 60Hz idle redraw storm!)
            if nextMaster.peakL > -119.5 && nextMaster.peakL >= telemetry.masterPeakHoldL {
                if abs(telemetry.masterPeakHoldL - nextMaster.peakL) > 1e-3 {
                    telemetry.masterPeakHoldL = nextMaster.peakL
                }
                masterHoldTimerL = 1.0
            } else if masterHoldTimerL > 0 {
                masterHoldTimerL = max(0, masterHoldTimerL - dt)
            } else {
                let decayed = max(nextMaster.peakL, telemetry.masterPeakHoldL - Float(dt) * 16.0)
                if abs(telemetry.masterPeakHoldL - decayed) > 1e-3 {
                    telemetry.masterPeakHoldL = decayed
                }
            }

            if nextMaster.peakR > -119.5 && nextMaster.peakR >= telemetry.masterPeakHoldR {
                if abs(telemetry.masterPeakHoldR - nextMaster.peakR) > 1e-3 {
                    telemetry.masterPeakHoldR = nextMaster.peakR
                }
                masterHoldTimerR = 1.0
            } else if masterHoldTimerR > 0 {
                masterHoldTimerR = max(0, masterHoldTimerR - dt)
            } else {
                let decayed = max(nextMaster.peakR, telemetry.masterPeakHoldR - Float(dt) * 16.0)
                if abs(telemetry.masterPeakHoldR - decayed) > 1e-3 {
                    telemetry.masterPeakHoldR = decayed
                }
            }
            if inMaster.clipped && !telemetry.masterClipped {
                telemetry.masterClipped = true
            }

            // Input meter
            var nextInput = telemetry.inputMeter
            nextInput.peakL = smoothMeterLevel(current: nextInput.peakL, incoming: mSnap.input.peak_l, dt: dt, releaseDbPerSec: release)
            nextInput.peakR = smoothMeterLevel(current: nextInput.peakR, incoming: mSnap.input.peak_r, dt: dt, releaseDbPerSec: release)
            nextInput.rmsL  = smoothMeterLevel(current: nextInput.rmsL,  incoming: mSnap.input.rms_l,  dt: dt, releaseDbPerSec: release)
            nextInput.rmsR  = smoothMeterLevel(current: nextInput.rmsR,  incoming: mSnap.input.rms_r,  dt: dt, releaseDbPerSec: release)
            nextInput.clipped = mSnap.input.clipped
            if nextInput != telemetry.inputMeter {
                telemetry.inputMeter = nextInput
            }

            // Per-track meters from fixed C array (zero dictionary churn when idle!)
            let count = Int(min(Int32(AU_MAX_TRACK_METERS), max(0, mSnap.track_count)))
            var incomingTracks: [Int64: AUChannelMeterData] = [:]
            if count > 0 {
                withUnsafePointer(to: &mSnap.tracks) { tuplePtr in
                    tuplePtr.withMemoryRebound(to: AUTrackMeterData.self, capacity: Int(AU_MAX_TRACK_METERS)) { arr in
                        for i in 0..<count {
                            incomingTracks[arr[i].track_id] = arr[i].meter
                        }
                    }
                }
            }

            if active || !telemetry.trackMeters.isEmpty {
                var nextTracks = telemetry.trackMeters
                var anyChanged = false
                let allIds = Set(nextTracks.keys).union(incomingTracks.keys)
                for tid in allIds {
                    var cur = nextTracks[tid] ?? ChannelMeterReading()
                    let old = cur
                    if active, let inc = incomingTracks[tid] {
                        cur.peakL = smoothMeterLevel(current: cur.peakL, incoming: inc.peak_l, dt: dt, releaseDbPerSec: release)
                        cur.peakR = smoothMeterLevel(current: cur.peakR, incoming: inc.peak_r, dt: dt, releaseDbPerSec: release)
                        cur.rmsL  = smoothMeterLevel(current: cur.rmsL,  incoming: inc.rms_l,  dt: dt, releaseDbPerSec: release * 0.85)
                        cur.rmsR  = smoothMeterLevel(current: cur.rmsR,  incoming: inc.rms_r,  dt: dt, releaseDbPerSec: release * 0.85)
                        cur.clipped = inc.clipped
                    } else {
                        cur.peakL = smoothMeterLevel(current: cur.peakL, incoming: -120, dt: dt, releaseDbPerSec: release)
                        cur.peakR = smoothMeterLevel(current: cur.peakR, incoming: -120, dt: dt, releaseDbPerSec: release)
                        cur.rmsL  = smoothMeterLevel(current: cur.rmsL,  incoming: -120, dt: dt, releaseDbPerSec: release)
                        cur.rmsR  = smoothMeterLevel(current: cur.rmsR,  incoming: -120, dt: dt, releaseDbPerSec: release)
                        cur.clipped = false
                    }
                    if cur != old {
                        nextTracks[tid] = cur
                        anyChanged = true
                    }
                }
                if anyChanged {
                    telemetry.trackMeters = nextTracks
                }
            }
        }

        // Keep ingesting playback samples even when the analysis dock is hidden.
        let analysisVisible = dockVisible && activeBottomTab == .analysis
        let isAudioActive = (telemetry.playing && !telemetry.paused) || telemetry.monitoring || telemetry.recording
        if isAudioActive || analysisVisible {
            var loudSnap = AULoudnessSnapshot()
            if au_loudness_poll_fast(&loudSnap) {
                if abs(telemetry.lufsMomentary - loudSnap.momentary_lufs) > 0.05 { telemetry.lufsMomentary = loudSnap.momentary_lufs }
                if abs(telemetry.lufsShortTerm - loudSnap.short_term_lufs) > 0.05 { telemetry.lufsShortTerm = loudSnap.short_term_lufs }
                if abs(telemetry.lufsIntegrated - loudSnap.integrated_lufs) > 0.05 { telemetry.lufsIntegrated = loudSnap.integrated_lufs }
                if abs(telemetry.lufsRange - loudSnap.loudness_range) > 0.05 { telemetry.lufsRange = loudSnap.loudness_range }
                if abs(telemetry.truePeakL - loudSnap.true_peak_l) > 0.05 { telemetry.truePeakL = loudSnap.true_peak_l }
                if abs(telemetry.truePeakR - loudSnap.true_peak_r) > 0.05 { telemetry.truePeakR = loudSnap.true_peak_r }
                if abs(telemetry.truePeakMax - loudSnap.true_peak_max) > 0.05 { telemetry.truePeakMax = loudSnap.true_peak_max }
                if telemetry.lufsHasSignal != loudSnap.has_signal { telemetry.lufsHasSignal = loudSnap.has_signal }
                if telemetry.lufsIncomplete != loudSnap.incomplete { telemetry.lufsIncomplete = loudSnap.incomplete }
            }
        }

        // 3. Only compute 2048-pt FFT RTA + Goniometer when the Analysis dock is actually visible!
        guard analysisVisible else { return }

        let activeAudio = (telemetry.playing && !telemetry.paused) || telemetry.monitoring || telemetry.recording
        if activeAudio {
            let got = scratchScopeL.withUnsafeMutableBufferPointer { pL in
                scratchScopeR.withUnsafeMutableBufferPointer { pR in
                    Int(au_meter_read_scope_samples(pL.baseAddress, pR.baseAddress, Int32(fftN)))
                }
            }
            if got >= 256 {
                let tailCount = min(512, got)
                let startIdx = got - tailCount
                telemetry.scopeLeft = Array(scratchScopeL[startIdx..<got])
                telemetry.scopeRight = Array(scratchScopeR[startIdx..<got])
                computeLiveFftAndPhase(frameCount: got, dt: dt)
            }
        } else {
            let drop = Float(dt * 95.0)
            var changed = false
            var nextSpec = telemetry.liveSpectrumDb
            for i in nextSpec.indices {
                let v = max(-96, nextSpec[i] - drop)
                if v != nextSpec[i] {
                    nextSpec[i] = v
                    changed = true
                }
            }
            if changed { telemetry.liveSpectrumDb = nextSpec }

            // Decay Goniometer & phase correlation cleanly back to idle silence when stopped!
            if telemetry.scopeLeft.contains(where: { abs($0) > 1e-4 }) || telemetry.scopeRight.contains(where: { abs($0) > 1e-4 }) {
                let atten = Float(max(0.0, 1.0 - dt * 10.0))
                if atten <= 0.05 {
                    telemetry.scopeLeft = Array(repeating: 0, count: 512)
                    telemetry.scopeRight = Array(repeating: 0, count: 512)
                } else {
                    telemetry.scopeLeft = telemetry.scopeLeft.map { abs($0 * atten) < 1e-4 ? 0 : $0 * atten }
                    telemetry.scopeRight = telemetry.scopeRight.map { abs($0 * atten) < 1e-4 ? 0 : $0 * atten }
                }
            }
            if abs(telemetry.stereoCorrelation) > 1e-3 {
                let nextCorr = telemetry.stereoCorrelation * Float(max(0.0, 1.0 - dt * 8.0))
                telemetry.stereoCorrelation = abs(nextCorr) < 1e-3 ? 0.0 : nextCorr
            }
        }
    }

    /// Calibrated 2048-point stereo power-sum RTA (`0.5 * (|FFT(L)|^2 + |FFT(R)|^2)`) + Phase Correlation.
    /// Zero per-frame FFT setup allocations; anti-phase stereo signals never cancel out!
    private func computeLiveFftAndPhase(frameCount: Int, dt: Double) {
        guard let setup = fftSetup else { return }
        let n = min(frameCount, fftN)
        guard n >= 256 else { return }

        // Phase correlation on the most recent window (aligned stereo samples!)
        var dot: Float = 0, sqL: Float = 0, sqR: Float = 0
        scratchScopeL.withUnsafeBufferPointer { pL in
            scratchScopeR.withUnsafeBufferPointer { pR in
                vDSP_dotpr(pL.baseAddress!, 1, pR.baseAddress!, 1, &dot, vDSP_Length(n))
                vDSP_dotpr(pL.baseAddress!, 1, pL.baseAddress!, 1, &sqL, vDSP_Length(n))
                vDSP_dotpr(pR.baseAddress!, 1, pR.baseAddress!, 1, &sqR, vDSP_Length(n))
            }
        }
        let denom = sqrt(max(1e-12, sqL * sqR))
        let corr = (sqL + sqR < 1e-9) ? 0.0 : max(-1.0, min(1.0, dot / denom))
        telemetry.stereoCorrelation = corr

        // Apply precomputed Hann window to both L and R channels (zero-padded if n < fftN)
        let halfN = fftN / 2
        for i in 0..<fftN {
            if i < n {
                let w = fftWindow[i]
                scratchWinL[i] = scratchScopeL[i] * w
                scratchWinR[i] = scratchScopeR[i] * w
            } else {
                scratchWinL[i] = 0
                scratchWinR[i] = 0
            }
        }

        // Run real FFT on L and R independently, then sum power (never L+R cancellation!)
        let log2n = self.fftLog2n
        let runChannelFFT = { (input: inout [Float], realp: inout [Float], imagp: inout [Float], mags: inout [Float]) in
            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    input.withUnsafeBytes { raw in
                        let typed = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(typed.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                }
            }
        }

        runChannelFFT(&scratchWinL, &scratchRealL, &scratchImagL, &scratchMagL)
        runChannelFFT(&scratchWinR, &scratchRealR, &scratchImagR, &scratchMagR)

        // Calibrated Hann window coherent gain scaling:
        // vDSP_fft_zrip returns 2x DFT; coherent gain of Hann = N/2; full-scale sine yields 0 dBFS!
        // Power for full-scale sine: |X|^2 = (N/2)^2 * 4 = N^2 -> scale = 1 / (N^2 * 0.25) = 4 / N^2 -> actually (2/N)^2 * 0.25 for vDSP factor 2 -> calibrated directly to 1 / (float(fftN * fftN) * 0.25)
        let normScale: Float = 1.0 / (Float(fftN) * Float(fftN) * 0.25)
        let bars = 128
        let sr = max(8000.0, telemetry.sampleRate)
        let fMin = 20.0
        let fMax = min(20000.0, sr * 0.5)
        let decay = Float(dt * 42.0)

        var out = telemetry.liveSpectrumDb
        for b in 0..<bars {
            let u0 = Double(b) / Double(bars)
            let u1 = Double(b + 1) / Double(bars)
            let f0 = fMin * pow(fMax / fMin, u0)
            let f1 = fMin * pow(fMax / fMin, u1)
            let bin0 = max(1, min(halfN - 1, Int(floor(f0 * Double(fftN) / sr))))
            let bin1 = max(bin0, min(halfN - 1, Int(ceil(f1 * Double(fftN) / sr))))

            var peakPower: Float = 0.0
            for k in bin0...bin1 {
                // Average stereo power (L^2 + R^2) * 0.5 -> full-scale stereo or anti-phase sine reads 0 dBFS!
                let p = 0.5 * (scratchMagL[k] + scratchMagR[k]) * normScale
                if p > peakPower { peakPower = p }
            }
            let db = (peakPower > 1e-12) ? max(-96.0, min(0.0, 10.0 * log10(peakPower))) : -96.0
            out[b] = max(db, out[b] - decay)
        }
        telemetry.liveSpectrumDb = out
    }

    // MARK: - JSON Helpers

    private func fetchJSON<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?) -> T? {
        guard let ptr else { return nil }
        defer { au_engine_free_string(ptr) }
        let data = Data(bytes: ptr, count: strlen(ptr))
        return try? decoder.decode(T.self, from: data)
    }

    func reloadCatalogs() {
        effects = fetchJSON(au_effects_list_json()) ?? []
        exportFormats = fetchJSON(au_export_formats_json()) ?? []
        devices = fetchJSON(au_devices_list_json()) ?? AudioDevicesResponse(hosts: [], outputs: [], inputs: [])
        deviceConfig = fetchJSON(au_devices_get_config_json()) ?? AudioDeviceConfig()
    }

    private func pollTransport() -> AUTransportSnapshot? {
        var state = AUTransportSnapshot()
        guard au_transport_poll_fast(&state) else {
            // Never leave the red recording indicator on after losing capture status.
            if telemetry.recording {
                telemetry.recording = false
                statusMessage = "Recording status unavailable"
            }
            errorMessage = "Could not read the audio transport. Check that recording is still active."
            return nil
        }
        if telemetry.shuttle != state.shuttle { telemetry.shuttle = state.shuttle }
        updateRecordingState(state)
        return state
    }

    func updateRecordingState(_ state: AUTransportSnapshot, firstDropout: () -> Double = au_transport_first_dropout) {
        if telemetry.recoveryFailed != state.recovery_failed {
            telemetry.recoveryFailed = state.recovery_failed
        }
        let pass = state.punch_pass, passes = state.punch_passes
        let phase = !state.recording || passes == 0 ? "" :
            pass == 0 ? "Lead-in" : pass > passes ? "Tail" : "Take \(pass) of \(passes)"
        if telemetry.punchStatus != phase { telemetry.punchStatus = phase }
        let countdown = state.recording && state.count_in_seconds.isFinite ? Int(ceil(min(1e6, max(0, state.count_in_seconds)))) : 0
        if telemetry.countInSeconds != countdown { telemetry.countInSeconds = countdown }
        let hadTake = telemetry.hasRecordingTake
        let wasRecording = telemetry.recording
        if wasRecording != state.recording { telemetry.recording = state.recording }
        if telemetry.recordingPending != state.recording_pending {
            telemetry.recordingPending = state.recording_pending
            let pendingMessage = "Recording stopped · Take not saved"
            if state.recording_pending {
                statusMessage = pendingMessage
            } else if statusMessage == pendingMessage {
                statusMessage = "Recording stopped"
            }
        }
        if !state.recording && !state.recording_pending && (hadTake || statusMessage == "Recording…") {
            let gap = firstDropout()
            if gap >= 0 {
                statusMessage = "Check recording"
                let end = state.recording_interrupted ? " The input also stopped sending samples. Check the end of the take." : ""
                errorMessage = "Audio dropped out near \(formatTime(gap)). Listen to that part of the take before continuing.\(end)"
            } else if state.recording_interrupted {
                statusMessage = "Recording interrupted"
                errorMessage = "The audio input stopped sending samples. Check your input device and review the end of the take before recording again."
            } else if wasRecording && statusMessage == "Recording…" {
                statusMessage = "Recording stopped"
            }
        }
    }

    @discardableResult
    func refreshSnapshot(invalidateWaveforms: Bool = false, restoringDocument: Bool = false) -> Bool {
        // Poll first. The end of a recording publishes a new undo state.
        let transport = pollTransport()
        let current: ProjectSnapshot? = fetchJSON(au_state_snapshot_json())
        if let snap = current {
            // Preserve an explicit deselection across polls. New sessions
            // and removal of a focused track can still pick an initial track.
            // The old snapshot is empty after a tab switch. The restored
            // document has already had its initial focus chosen.
            let keepUnselected = selectedTrackId == nil && (restoringDocument || snapshot.tracks.contains(where: \.isWave))
            // Clicking a gap clears clip focus. Don't silently retarget the
            // next gain change to the first clip on a routine refresh.
            let gapTrackId = selectedClipId == nil && (restoringDocument || selectedTrack?.clips?.isEmpty == false) ? selectedTrackId : nil
            picture = PictureGuide.decode(snap.picture)
            snapshot = snap
            if !additionalClips.isEmpty { additionalClips.formIntersection(timelineParts.map(\.id)) }
            if showingStartPage && (!snap.tracks.isEmpty || !snap.path.isEmpty) {
                showingStartPage = false
            }
            let waveTracks = snap.tracks.filter(\.isWave)
            // Opening a project or restoring history can change the engine's
            // edit target. Keep focus within the selected set if it exists.
            // A cross-track drag keeps the clip ID. Follow that clip on
            // the drag, Undo and Redo, before choosing a fallback clip.
            if let clip = selectedClipId, let source = selectedTrackId,
               let previous = waveTracks.first(where: { $0.id == source }),
               previous.clips?.contains(where: { $0.id == clip }) != true,
               let destination = waveTracks.first(where: { $0.clips?.contains(where: { $0.id == clip }) == true }) {
                selectOnlyWaveTrack(destination.id)
            } else if let selected = waveTracks.first(where: { $0.selected }) {
                if !waveTracks.contains(where: { $0.id == selectedTrackId && $0.selected }) {
                    selectedTrackId = selected.id
                }
            } else if !keepUnselected && !waveTracks.contains(where: { $0.id == selectedTrackId }) {
                selectedTrackId = waveTracks.first?.id
            }
            if !waveTracks.contains(where: { $0.selected }), let id = selectedTrackId,
               let index = snapshot.tracks.firstIndex(where: { $0.id == id }),
               au_track_set_selected(id, true) {
                snapshot.tracks[index].selected = true
            }
            if let stId = selectedTrackId, stId != gapTrackId,
               let tr = snap.tracks.first(where: { $0.id == stId }),
               (selectedClipId == nil || !(tr.clips ?? []).contains(where: { $0.id == selectedClipId })) {
                selectedClipId = tr.clips?.first?.id
            } else if selectedTrackId == nil {
                selectedClipId = nil
            }
            // Prune deleted track meters so telemetry dictionary never leaks dead track IDs
            let liveWaveIds = Set(waveTracks.map(\.id))
            armedTrackIds.formIntersection(liveWaveIds)
            recordInputs.removeAll { $0.track >= 0 && !liveWaveIds.contains($0.track) }
            expandedAutomationTracks.formIntersection(liveWaveIds)
            expandedSpectralTracks.formIntersection(liveWaveIds)
            if !telemetry.trackMeters.isEmpty {
                let pruned = telemetry.trackMeters.filter { liveWaveIds.contains($0.key) }
                if pruned.count != telemetry.trackMeters.count {
                    telemetry.trackMeters = pruned
                }
            }
            // Keep selectedRackSlotIndex in bounds
            let activeRack = rackTargetMaster ? snap.masterRack : (selectedTrack?.rack ?? RealtimeRackModel())
            if let si = selectedRackSlotIndex, si >= activeRack.slots.count {
                selectedRackSlotIndex = activeRack.slots.isEmpty ? nil : activeRack.slots.count - 1
            }
            // Sync ALL transport snapshot fields immediately (playhead, playing/recording/monitoring/loop!)
            if let tSnap = transport {
                telemetry.playhead = tSnap.playhead
                telemetry.playing = tSnap.playing
                telemetry.paused = tSnap.paused
                telemetry.monitoring = tSnap.monitoring
                telemetry.loopEnabled = tSnap.loop_enabled
                telemetry.loopStart = tSnap.loop_start
                telemetry.loopEnd = tSnap.loop_end
                telemetry.speed = tSnap.speed
                telemetry.sampleRate = tSnap.sample_rate
                loopEnabled = tSnap.loop_enabled
            }
            NSApp?.mainWindow?.isDocumentEdited = snap.dirty || telemetry.recordingPending
            if transport != nil && !telemetry.hasRecordingTake { finishPunchIfNeeded() }
        }
        if invalidateWaveforms {
            tileCache.invalidateAll()
            waveformCacheGeneration += 1
        }
        return transport != nil && current != nil
    }

    func reportLastErrorIf(_ ok: Bool, successMsg: String? = nil) {
        if ok {
            errorMessage = nil
            if let s = successMsg { statusMessage = s }
        } else {
            let err = String(cString: au_engine_last_error())
            errorMessage = err.isEmpty ? "Operation failed" : err
        }
    }

    // MARK: - Unsaved Changes Confirmation (P0.9 Data-Loss Protection)

    func confirmDiscardUnsavedChangesIfNeeded(actionName: String) -> Bool {
        guard isEngineReady else { return true }
        // Finishing a take creates its undo state. Query the engine before
        // deciding whether even an otherwise empty session can be discarded.
        guard let transport = pollTransport() else {
            errorMessage = "Could not check recording status. The current project will stay open."
            return false
        }
        if transport.recording {
            let alert = NSAlert()
            alert.messageText = "Stop recording before \(actionName)?"
            alert.informativeText = "Stopping ends this take and adds it to the project."
            alert.addButton(withTitle: "Keep Recording")
            alert.addButton(withTitle: "Stop and Continue")
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        let hadTake = transport.recording || transport.recording_pending
        if hadTake && !au_transport_stop() {
            guard let stopped = pollTransport(), stopped.recording_pending else {
                reportLastErrorIf(false)
                return false
            }
            guard confirmDiscardRecording() else { return false }
        } else {
            guard refreshSnapshot(invalidateWaveforms: hadTake) else {
                errorMessage = "Could not check for unsaved changes. The current project will stay open."
                return false
            }
        }
        guard snapshot.dirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes before \(actionName)?"
        alert.informativeText = "“\(documentName)” has unsaved changes. If you don't save, your edits will be lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save…")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn:
            return saveProject(saveAs: snapshot.path.isEmpty)
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func resetWorkspaceUIState() {
        #if canImport(NeuralHub)
        // A new file can replace a project without changing its tab ID.
        helpDocument = UUID().uuidString
        #endif
        additionalClips.removeAll()
        mediaPool.removeAll()
        documentAlias = ""
        listenTrack = nil
        editingChannel = .both
        collectedRanges = []
        suspendGroups = false
        lastEffect = nil
        showingStartPage = false
        clearLoudnessDisplay()
        snapshot = ProjectSnapshot()
        picture = nil
        selectedTrackId = nil
        selectedClipId = nil
        armedTrackIds.removeAll()
        recordInputs = []
        expandedAutomationTracks.removeAll()
        expandedSpectralTracks.removeAll()
        selectedRackSlotIndex = nil
        lastPlayedSelection = nil
        selectionAnchor = nil
        loopEnabled = false
        waveformViewStartFrac = 0.0
        waveformViewEndFrac = 1.0
        rackParamsGeneration &+= 1
        requestScroll(toX: 0.0)
    }

    // MARK: - Starter Multitrack Demo Session

    func createStarterSession() {
        guard confirmDiscardUnsavedChangesIfNeeded(actionName: "loading the demo session") else { return }
        guard au_project_new(48000.0) else {
            reportLastErrorIf(false)
            return
        }
        resetWorkspaceUIState()
        _ = au_project_set_tempo(120.0)

        let t1 = au_track_add_wave("Warm Pad", 2, 48000.0)
        _ = au_track_set_color(t1, 0)
        _ = au_effect_apply_targeted("builtin:Tone", t1, 0.0, 8.0, -1, -1, "{\"Frequency\":220.0,\"Amplitude\":0.38}")
        _ = au_rtfx_add(t1, "builtin:Reverb")

        let t2 = au_track_add_wave("Synth Lead", 2, 48000.0)
        _ = au_track_set_color(t2, 1)
        _ = au_effect_apply_targeted("builtin:Chirp", t2, 1.0, 7.0, -1, -1, "{\"StartFreq\":330.0,\"EndFreq\":660.0,\"StartAmp\":0.32,\"EndAmp\":0.28}")
        _ = au_clip_split_at(t2, 4.0)
        _ = au_track_set_pan(t2, -0.25)

        let t3 = au_track_add_wave("Texture Bed", 2, 48000.0)
        _ = au_track_set_color(t3, 2)
        _ = au_effect_apply_targeted("builtin:Noise", t3, 0.5, 7.5, -1, -1, "{\"Type\":1,\"Amplitude\":0.16}")
        _ = au_track_set_gain_db(t3, -6.0)
        _ = au_track_set_pan(t3, 0.25)

        let lbl = au_track_add_label("Session Markers")
        _ = au_label_add(lbl, 0.0, 0.0, "Intro")
        _ = au_label_add(lbl, 2.0, 6.0, "Main Theme")
        _ = au_label_add(lbl, 6.0, 8.0, "Outro")

        _ = au_rtfx_add(-1, "builtin:Limiter")
        refreshSnapshot(invalidateWaveforms: true)

        if let tr1 = snapshot.tracks.first(where: { $0.id == t1 }), let c1 = tr1.clips?.first {
            _ = au_clip_apply_fade_in(t1, c1.id, 0.6, 1)
            _ = au_clip_apply_fade_out(t1, c1.id, 0.9, 2)
            _ = au_envelope_set_point(t1, c1.id, 3.0, 0.72)
            _ = au_envelope_set_point(t1, c1.id, 5.5, 1.0)
        }
        if let tr3 = snapshot.tracks.first(where: { $0.id == t3 }), let c3 = tr3.clips?.first {
            _ = au_clip_apply_fade_in(t3, c3.id, 1.0, 1)
            _ = au_clip_apply_fade_out(t3, c3.id, 1.2, 1)
        }

        expandedAutomationTracks.insert(t1)
        selectedTrackId = t1
        selectOnlyWaveTrack(t1)
        refreshSnapshot(invalidateWaveforms: true)
        fitSessionToViewport()
        statusMessage = "Multitrack Demo Session Ready — Press Space to Play"
    }

    // MARK: - Mode Switching & Workspace Presets

    func switchEditorMode(_ mode: EditorMode) {
        showingStartPage = false
        guard mode != editorMode else { return }
        editorMode = mode
        if mode == .waveform {
            showSpectralDisplay = true
            waveformViewStartFrac = 0
            waveformViewEndFrac = 1
        }
        if activeBottomTab == .mixer {
            if mode == .waveform {
                restoreMixerOnReturn = showBottomDock
                showBottomDock = false
            } else {
                showBottomDock = showBottomDock || restoreMixerOnReturn
            }
        }
    }

    // Focus temporarily masks the panels, so leaving it recovers even a one-panel layout.
    var sidebarVisible: Bool { showSidebar && !isEditorFocused && !showingStartPage }
    var dockVisible: Bool { showBottomDock && !isEditorFocused && !showingStartPage }

    var inspectorVisible: Bool { showInspector && !isEditorFocused && !showingStartPage }
    var panelsHidden: Bool { !sidebarVisible && !dockVisible && !inspectorVisible }

    func openInspector() {
        showingStartPage = false
        isEditorFocused = false
        if activeSidebarTab == .properties { activeSidebarTab = .effects }
        showInspector = true
    }

    func toggleInspector() {
        if inspectorVisible { showInspector = false }
        else { openInspector() }
    }

    func toggleEditorFocus() {
        if showingStartPage || (!showSidebar && !showBottomDock && !showInspector) {
            showingStartPage = false
            showSidebar = true
            showBottomDock = true
            isEditorFocused = false
        } else {
            isEditorFocused.toggle()
        }
    }

    func revealSidebar(_ tab: SidebarTab) {
        if tab == .properties { showInspector = false }
        showingStartPage = false
        isEditorFocused = false
        activeSidebarTab = tab
        showSidebar = true
    }

    func toggleSidebar() {
        showSidebar = !sidebarVisible
        showingStartPage = false
        isEditorFocused = false
    }

    func toggleDock(_ tab: BottomDockTab? = nil) {
        let target = tab ?? activeBottomTab
        showBottomDock = !dockVisible || target != activeBottomTab
        showingStartPage = false
        activeBottomTab = target
        isEditorFocused = false
    }

    func applyWorkspace(_ preset: WorkspacePreset) {
        let layout = savedWorkspaces[preset.rawValue] ?? WorkspaceLayout.standard(preset)
        workspacePreset = preset
        customWorkspace = nil
        applyLayout(layout)
    }

    func applyCustomWorkspace(_ name: String) {
        guard WorkspacePreset(rawValue: name) == nil, let layout = savedWorkspaces[name] else { return }
        customWorkspace = name
        applyLayout(layout)
    }

    private func applyLayout(_ layout: WorkspaceLayout) {
        showInspector = layout.inspectorVisible == true && layout.sidebar != .properties
        inspectorWidth = min(360, max(258, layout.inspectorWidth ?? 288))
        if let options = layout.viewOptions {
            followMode = options.follow
            snapEnabled = options.snap
            snapDivision = options.division
            timeFormat = options.timeFormat
            spectrogramScaleMode = min(2, max(0, options.frequencyScale))
            spectrogramFftSize = [512, 1024, 2048, 4096].contains(options.fftSize) ? options.fftSize : 1024
            spectrogramColormap = min(2, max(0, options.colormap))
            soloInspector = options.soloInspector
        }
        showingStartPage = false
        isEditorFocused = false
        if layout.editor == .waveform && editorMode != .waveform {
            waveformViewStartFrac = 0
            waveformViewEndFrac = 1
        }
        editorMode = layout.editor
        showSidebar = layout.sidebarVisible
        activeSidebarTab = layout.sidebar
        restoreMixerOnReturn = true
        showBottomDock = layout.dockVisible
        activeBottomTab = layout.dock
        showSpectralDisplay = layout.spectral
        rackTargetMaster = layout.master
        selectedRackSlotIndex = nil
        sidebarWidth = min(360, max(245, layout.sidebarWidth))
        preferredDockHeight = layout.dockHeight.map { min(380, max(210, $0)) }
        trackHeight = min(200, max(96, layout.trackHeight))
        spectralSplitRatio = min(0.80, max(0.20, layout.spectralSplit))
    }

    private static let layoutsKey = "studio.workspace.layouts.v1"
    private static let launchPresetKey = "studio.workspace.launch.v1"

    private var hasStartupLayout: Bool {
        guard let name = workspaceDefaults.string(forKey: Self.launchPresetKey) else { return false }
        return savedWorkspaces[name] != nil
    }

    func restoreWorkspacePreferences() {
        if let data = workspaceDefaults.data(forKey: Self.layoutsKey),
           let layouts = try? JSONDecoder().decode([String: WorkspaceLayout].self, from: data) {
            savedWorkspaces = layouts
        }
        if let key = workspaceDefaults.string(forKey: Self.launchPresetKey), savedWorkspaces[key] != nil {
            if let preset = WorkspacePreset(rawValue: key) { applyWorkspace(preset) }
            else { applyCustomWorkspace(key) }
        }
    }

    var customWorkspaces: [String] {
        savedWorkspaces.keys.filter { WorkspacePreset(rawValue: $0) == nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var currentLayout: WorkspaceLayout {
        WorkspaceLayout(
            editor: editorMode, sidebar: activeSidebarTab, dock: activeBottomTab,
            sidebarVisible: showSidebar, dockVisible: showBottomDock,
            spectral: showSpectralDisplay, master: rackTargetMaster,
            sidebarWidth: sidebarWidth, dockHeight: preferredDockHeight,
            trackHeight: trackHeight, spectralSplit: spectralSplitRatio,
            inspectorVisible: showInspector, inspectorWidth: inspectorWidth,
            viewOptions: .init(follow: followMode, snap: snapEnabled, division: snapDivision,
                               timeFormat: timeFormat, frequencyScale: spectrogramScaleMode,
                               fftSize: spectrogramFftSize, colormap: spectrogramColormap,
                               soloInspector: soloInspector)
        )
    }

    func validWorkspaceName(_ proposed: String, renaming: Bool = false) -> String? {
        let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 48, name != customWorkspace else { return nil }
        let reserved = WorkspacePreset.allCases.map(\.rawValue) + customWorkspaces.filter { !renaming || $0 != customWorkspace }
        return reserved.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) ? nil : name
    }

    private func persistLayouts(_ layouts: [String: WorkspaceLayout]) -> Bool {
        guard let data = try? JSONEncoder().encode(layouts) else { return false }
        savedWorkspaces = layouts
        workspaceDefaults.set(data, forKey: Self.layoutsKey)
        return true
    }

    func createWorkspace(_ proposed: String) {
        guard let name = validWorkspaceName(proposed) else { return }
        var updated = savedWorkspaces
        updated[name] = currentLayout
        guard persistLayouts(updated) else { return }
        customWorkspace = name
        statusMessage = "Saved workspace “\(name)”"
    }

    func renameWorkspace(_ proposed: String) {
        guard let old = customWorkspace, let name = validWorkspaceName(proposed, renaming: true) else { return }
        var updated = savedWorkspaces
        guard let layout = updated.removeValue(forKey: old) else { return }
        updated[name] = layout
        guard persistLayouts(updated) else { return }
        if workspaceDefaults.string(forKey: Self.launchPresetKey) == old {
            workspaceDefaults.set(name, forKey: Self.launchPresetKey)
        }
        customWorkspace = name
    }

    func saveWorkspace(startup: Bool = true) {
        let name = workspaceName
        var updated = savedWorkspaces
        updated[name] = currentLayout
        guard persistLayouts(updated) else { return }
        if startup { workspaceDefaults.set(name, forKey: Self.launchPresetKey) }
        statusMessage = startup ? "Saved \(name) as the startup layout" : "Updated \(name)"
    }

    func resetWorkspace() {
        let name = workspaceName
        var updated = savedWorkspaces
        updated.removeValue(forKey: name)
        guard persistLayouts(updated) else { return }
        if workspaceDefaults.string(forKey: Self.launchPresetKey) == name {
            workspaceDefaults.removeObject(forKey: Self.launchPresetKey)
        }
        if customWorkspace != nil {
            // Deleting a named arrangement leaves the open editor intact.
            customWorkspace = nil
            statusMessage = "Deleted workspace “\(name)”"
        } else {
            applyWorkspace(workspacePreset)
            statusMessage = "Restored \(workspacePreset.rawValue) defaults"
        }
    }

    // MARK: - Snap & Selection

    var snapStepSeconds: Double {
        60 / max(20, snapshot.tempo) * snapDivision.quarterNotes
    }

    func snappedTime(_ raw: Double, bypass: Bool = false) -> Double {
        landing(at: raw, bypass: bypass).start
    }

    func setSelection(t0: Double, t1: Double, f0: Double = -1, f1: Double = -1) {
        collectedRanges = []
        let lo = max(0.0, min(t0, t1))
        let hi = max(0.0, max(t0, t1))
        _ = au_selection_set(lo, hi, f0, f1)
        snapshot.selection = SelectionModel(t0: lo, t1: hi, f0: f0, f1: f1)
        if loopEnabled && hi > lo + 0.02 {
            _ = au_transport_set_loop(true, lo, hi)
        }
    }

    func selectOnlyWaveTrack(_ id: Int64, keepingAdditionalClips: Bool = false) {
        // Never select a Label track as the active WaveTrack (avoids deselecting all wave tracks in C++!)
        guard let target = snapshot.tracks.first(where: { $0.id == id && $0.isWave }) else { return }
        if !keepingAdditionalClips && !additionalClips.isEmpty { additionalClips.removeAll() }
        for i in snapshot.tracks.indices where snapshot.tracks[i].isWave {
            let trackId = snapshot.tracks[i].id
            let selected = trackId == id
            if snapshot.tracks[i].selected != selected && au_track_set_selected(trackId, selected) {
                snapshot.tracks[i].selected = selected
            }
        }
        selectedTrackId = id
        if target.clips?.contains(where: { $0.id == selectedClipId }) != true {
            selectedClipId = target.clips?.first?.id
        }
    }

    func setTrackSelected(_ id: Int64, selected: Bool) -> Bool {
        guard let index = snapshot.tracks.firstIndex(where: { $0.id == id }),
              au_track_set_selected(id, selected) else { return false }
        snapshot.tracks[index].selected = selected
        if snapshot.tracks[index].isWave && (selected || selectedTrackId == id) {
            selectedTrackId = selected ? id : nil
        }
        return true
    }

    func selectAll() {
        let dur: Double
        if editorMode == .waveform, let tr = selectedTrack {
            dur = trackEndTime(tr)
        } else {
            dur = snapshot.duration
        }
        guard dur > 0 else { return }
        setSelection(t0: 0.0, t1: dur)
        statusMessage = "Selected all (\(formatTime(dur)))"
    }

    func deselectAll() {
        let ph = telemetry.playhead
        setSelection(t0: ph, t1: ph)
        statusMessage = "Cleared selection"
    }

    func findZeroCrossings() {
        guard let tid = selectedTrackId else { return }
        let sel = snapshot.selection
        if sel.hasTimeRange {
            let z0 = au_edit_find_zero_crossing(tid, sel.t0)
            let z1 = au_edit_find_zero_crossing(tid, sel.t1)
            setSelection(t0: min(z0, z1), t1: max(z0, z1), f0: sel.f0, f1: sel.f1)
            statusMessage = "Snapped selection edges to zero crossings"
        } else {
            let z = au_edit_find_zero_crossing(tid, telemetry.playhead)
            seek(to: z)
            statusMessage = "Snapped playhead to zero crossing"
        }
    }

    func jumpToStart() {
        seek(to: 0.0)
        requestScroll(toX: 0.0)
    }

    func jumpToEnd() {
        let target = max(pictureEnd, editorMode == .waveform ? activeTrackDuration : snapshot.duration)
        seek(to: target)
        if editorMode == .multitrack {
            let endX = CGFloat(target) * pixelsPerSecond
            requestScroll(toX: max(0, endX - lastViewportWidth * 0.85))
        }
    }

    func nudgePlayhead(by deltaSec: Double, extendSelection: Bool) {
        if extendSelection {
            let sel = snapshot.selection
            if sel.hasTimeRange {
                let anchor: Double
                if let a = selectionAnchor, (abs(a - sel.t0) < 1e-3 || abs(a - sel.t1) < 1e-3) {
                    anchor = a
                } else {
                    anchor = deltaSec >= 0 ? sel.t0 : sel.t1
                    selectionAnchor = anchor
                }
                let movingEdge = (abs(anchor - sel.t0) < 1e-3) ? sel.t1 : sel.t0
                let nextEdge = max(0.0, movingEdge + deltaSec)
                setSelection(t0: min(anchor, nextEdge), t1: max(anchor, nextEdge), f0: sel.f0, f1: sel.f1)
                seek(to: nextEdge)
            } else {
                let anchor = telemetry.playhead
                selectionAnchor = anchor
                let next = max(0.0, anchor + deltaSec)
                setSelection(t0: min(anchor, next), t1: max(anchor, next))
                seek(to: next)
            }
        } else {
            selectionAnchor = nil
            let next = max(0.0, telemetry.playhead + deltaSec)
            setSelection(t0: next, t1: next)
            seek(to: next)
        }
    }

    func requestScroll(toX x: CGFloat) {
        requestedScrollX = max(0, x)
        scrollRequestToken &+= 1
    }

    func setZoom(pixelsPerSecond targetPps: CGFloat, anchorViewportFrac: CGFloat? = nil) {
        let clamped = max(0.05, min(24000.0, targetPps))
        let factor = clamped / max(0.05, pixelsPerSecond)
        zoom(by: factor, anchorViewportFrac: anchorViewportFrac)
    }

    func setWaveformZoom(span targetSpan: Double, anchorViewportFrac: CGFloat? = nil) {
        let clamped = max(minimumWaveformSpan, min(1.0, targetSpan))
        let curSpan = max(minimumWaveformSpan, waveformViewEndFrac - waveformViewStartFrac)
        let factor = CGFloat(curSpan / clamped)
        zoom(by: factor, anchorViewportFrac: anchorViewportFrac)
    }

    /// Anchored zoom for BOTH Multitrack and Waveform views (pinch, ⌘/⌥+scroll, +/-, Bottom Dock).
    func zoom(by factor: CGFloat, anchorViewportFrac: CGFloat? = nil) {
        guard factor.isFinite && factor > 1e-6 else { return }
        if editorMode == .waveform {
            let span = max(minimumWaveformSpan, waveformViewEndFrac - waveformViewStartFrac)
            let nextSpan = max(minimumWaveformSpan, min(1.0, span / Double(factor)))
            let anchorF: Double
            if let f = anchorViewportFrac {
                anchorF = max(0.0, min(1.0, Double(f)))
            } else {
                let dur = max(0.1, activeTrackDuration)
                let phFrac = telemetry.playhead / dur
                if phFrac >= waveformViewStartFrac && phFrac <= waveformViewEndFrac {
                    anchorF = (phFrac - waveformViewStartFrac) / span
                } else {
                    anchorF = 0.5
                }
            }
            let anchorWorld = waveformViewStartFrac + anchorF * span
            var newStart = anchorWorld - anchorF * nextSpan
            var newEnd = newStart + nextSpan
            if newStart < 0.0 { newStart = 0.0; newEnd = nextSpan }
            if newEnd > 1.0 { newEnd = 1.0; newStart = max(0.0, 1.0 - nextSpan) }
            waveformViewStartFrac = newStart
            waveformViewEndFrac = newEnd
            return
        }

        let oldPps = max(0.05, pixelsPerSecond)
        let newPps = max(0.05, min(24000.0, oldPps * factor))
        guard abs(newPps - oldPps) > 1e-6 else { return }

        let vpW = max(200.0, lastViewportWidth)
        let anchorPx: CGFloat
        let anchorTime: Double
        if let f = anchorViewportFrac {
            anchorPx = max(0, min(vpW, f * vpW))
            anchorTime = Double((multitrackScrollOffset + anchorPx) / oldPps)
        } else {
            let phX = CGFloat(telemetry.playhead) * oldPps
            if phX >= multitrackScrollOffset && phX <= multitrackScrollOffset + vpW {
                anchorPx = phX - multitrackScrollOffset
                anchorTime = telemetry.playhead
            } else {
                anchorPx = vpW * 0.5
                anchorTime = Double((multitrackScrollOffset + anchorPx) / oldPps)
            }
        }

        pixelsPerSecond = newPps
        let nextScrollX = max(0, CGFloat(anchorTime) * newPps - anchorPx)
        requestScroll(toX: nextScrollX)
    }

    func zoomToSelection() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else {
            fitSessionToViewport()
            return
        }
        if editorMode == .waveform {
            let dur = activeTrackDuration
            let pad = sel.duration * 0.08
            let start = min(1 - minimumWaveformSpan, max(0, (sel.t0 - pad) / dur))
            waveformViewStartFrac = start
            waveformViewEndFrac = min(1, max(start + minimumWaveformSpan, (sel.t1 + pad) / dur))
        } else {
            let targetW = max(1, lastViewportWidth - 40)
            let span = max(0.02, sel.duration * 1.12)
            let nextPps = max(0.05, min(24000.0, targetW / CGFloat(span)))
            pixelsPerSecond = nextPps
            let padT = sel.duration * 0.06
            requestScroll(toX: max(0, CGFloat(max(0, sel.t0 - padT)) * nextPps))
        }
    }

    // MARK: - Transport Controls

    func togglePlayPause() {
        guard !telemetry.recordingPending else { return }
        let sel = snapshot.selection
        if telemetry.playing {
            if telemetry.paused {
                // If the user made a new selection while paused, start playing the new selection!
                if sel.hasTimeRange && sel != lastPlayedSelection {
                    lastPlayedSelection = sel
                    let ok = au_transport_play(sel.t0, sel.t1, loopEnabled)
                    reportLastErrorIf(ok, successMsg: "Playing selection")
                    return
                }
            }
            _ = au_transport_pause(!telemetry.paused)
        } else if telemetry.recording {
            stopTransport()
        } else {
            let hasRange = sel.duration >= 0.05
            // Honor explicit playhead scrub outside an old selection!
            let playheadOutsideSel = hasRange && (telemetry.playhead < sel.t0 - 0.05 || telemetry.playhead > sel.t1 + 0.05)
            let useRange = hasRange && !playheadOutsideSel
            var start = useRange ? sel.t0 : telemetry.playhead
            let end = useRange ? sel.t1 : 0.0
            if !useRange && monitorDuration > 0.1 && start >= monitorDuration - (pictureEnd > 0 ? 0 : 0.05) {
                start = 0.0
            }
            lastPlayedSelection = useRange ? sel : nil
            let ok = pictureEnd > 0
                ? au_transport_monitor_picture(start, end, loopEnabled, pictureEnd, 0)
                : au_transport_play(start, end, loopEnabled)
            reportLastErrorIf(ok, successMsg: "Playing")
        }
    }

    func pauseOrResume() {
        if telemetry.playing {
            _ = au_transport_pause(!telemetry.paused)
        }
    }

    func setLoopEnabled(_ enabled: Bool) {
        loopEnabled = enabled
        let sel = snapshot.selection
        let t0: Double
        let t1: Double
        if sel.duration >= 0.05 {
            t0 = sel.t0
            t1 = sel.t1
        } else if enabled {
            t0 = 0.0
            t1 = monitorDuration
        } else {
            t0 = 0.0
            t1 = 0.0
        }
        _ = au_transport_set_loop(enabled, t0, t1)
        telemetry.loopEnabled = enabled
        telemetry.loopStart = t0
        telemetry.loopEnd = t1
    }

    func updateTimelineWidth(_ width: CGFloat) {
        guard width > 100, width != lastViewportWidth else { return }
        // Preserve a fitted session when the first track appears or panels
        // resize. A manually zoomed timeline must retain its scale.
        let fitted = abs(pixelsPerSecond - fittedScale) < 0.000001 && multitrackScrollOffset < 1
        lastViewportWidth = width
        if fitted { pixelsPerSecond = fittedScale }
    }

    var fittedScale: CGFloat {
        let width = max(1, lastViewportWidth - 48)
        return max(0.05, min(4000, width / max(0.25, monitorDuration)))
    }

    func fitSessionToViewport() {
        pixelsPerSecond = fittedScale
        requestScroll(toX: 0.0)
        waveformViewStartFrac = 0.0
        waveformViewEndFrac = 1.0
    }

    func stopTransport() {
        let hadTake = telemetry.hasRecordingTake
        guard au_transport_stop() else {
            let message = String(cString: au_engine_last_error())
            refreshSnapshot(invalidateWaveforms: hadTake)
            if !telemetry.recordingPending { errorMessage = message.isEmpty ? "Could not stop transport." : message }
            return
        }
        statusMessage = telemetry.recordingPending ? "Recording added to the project" : "Stopped"
        refreshSnapshot(invalidateWaveforms: hadTake)
    }

    @discardableResult
    func confirmDiscardRecording() -> Bool {
        guard telemetry.recordingPending else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard the unsaved recording?"
        alert.informativeText = "Recording stopped because Studio couldn’t write the take to disk. Free space and click Retry to keep it. Discarding permanently removes this take. Other edits stay in the project."
        let cancel = alert.addButton(withTitle: "Keep Project Open")
        cancel.keyEquivalent = "\r"
        alert.addButton(withTitle: "Discard Recording").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        guard au_transport_discard_pending_recording() else {
            reportLastErrorIf(false)
            return false
        }
        pendingPunch = nil
        statusMessage = "Unsaved recording discarded"
        return refreshSnapshot(invalidateWaveforms: true)
    }

    /// Seek with optional drag coalescing so dragging the ruler never stalls PortAudio with 50ms SeekStream waits!
    func seek(to seconds: Double, coalesced: Bool = false) {
        guard !telemetry.hasRecordingTake else { return }
        let clamped = max(0.0, seconds)
        telemetry.playhead = clamped
        if coalesced && telemetry.playing {
            let now = CACurrentMediaTime()
            if now - lastSeekDispatchTime < 0.06 {
                return
            }
            lastSeekDispatchTime = now
        }
        _ = au_transport_seek(clamped)
    }

    func toggleRecord() {
        guard !telemetry.recordingPending else { return }
        if telemetry.recording {
            stopTransport()
        } else if !recordInputs.isEmpty || armedTrackIds.count > 1 {
            let patch = armedInputs
            guard InputAssignment.ready(patch, inputs: inputChannels, tracks: snapshot.tracks) else {
                activeSheet = .recordingInputs
                return
            }
            let ok = InputAssignment.capture(patch, at: telemetry.playhead, overdub: recordOverdub)
            reportLastErrorIf(ok, successMsg: "Recording…")
            refreshSnapshot()
        } else {
            // Respect recordNewTrack preference BEFORE armed/selected track!
            let armedTarget: Int64 = recordNewTrack ? -1 : (armedTrackIds.first ?? (selectedTrackId ?? -1))
            let channels = max(1, min(2, deviceConfig.recordChannels))
            let ok = au_transport_record_targeted(telemetry.playhead, recordOverdub, recordNewTrack, Int32(channels), armedTarget)
            reportLastErrorIf(ok, successMsg: "Recording…")
            refreshSnapshot()
        }
    }

    func toggleMonitoring() {
        if telemetry.monitoring {
            reportLastErrorIf(au_transport_stop_monitoring(), successMsg: "Input monitoring stopped")
        } else {
            reportLastErrorIf(au_transport_start_monitoring(), successMsg: "Input monitoring active")
        }
    }

    static func shuttleStep(_ direction: Int, current speed: Double) -> Double {
        let sign = Double(direction.signum())
        return sign * (sign * speed > 0 ? min(3, abs(speed) + 1) : 1)
    }

    func shuttle(_ direction: Int) {
        guard !telemetry.hasRecordingTake, monitorDuration > 0, !hasOpenSheet else { return }
        let speed = Self.shuttleStep(direction, current: telemetry.shuttle)
        let ok = pictureEnd > 0 && speed != 0
            ? au_transport_monitor_picture(0, 0, false, pictureEnd, speed)
            : au_transport_shuttle(speed)
        guard ok else { reportLastErrorIf(false); return }
        if let state = pollTransport() {
            telemetry.playhead = state.playhead
            telemetry.playing = state.playing
            telemetry.paused = state.paused
        }
        statusMessage = speed == 0 ? "Stopped" : "Shuttle " + (speed < 0 ? "◀ " : "▶ ") + String(Int(abs(speed))) + "× · K to stop"
    }

    func setPlaybackSpeed(_ speed: Double) {
        let clamped = max(0.25, min(3.0, speed))
        _ = au_transport_set_speed(clamped)
        telemetry.speed = clamped
    }

    // MARK: - Project & File Operations

    func newProject(sampleRate: Double = 48000.0) {
        guard confirmDiscardUnsavedChangesIfNeeded(actionName: "creating a new session") else { return }
        let ok = au_project_new(sampleRate)
        reportLastErrorIf(ok, successMsg: "Created New Project (\(Int(sampleRate)) Hz)")
        if ok {
            resetWorkspaceUIState()
        }
        refreshSnapshot(invalidateWaveforms: true)
    }

    nonisolated static let projectExtensions = ["aup3", "aup4", "aup3unsaved", "aup4unsaved"]

    func openFromFinder(_ url: URL) {
        guard url.isFileURL else { return }
        // A launch document can arrive before the workspace's first onAppear.
        bootEngine()
        guard isEngineReady else { return }
        let ext = url.pathExtension.lowercased()
        if Self.projectExtensions.contains(ext) {
            openProject(url)
        } else if ext == "srt" || ext == "vtt" {
            importLabels(url)
        } else {
            // Use the engine's actual decoders, including optional FFmpeg and movie audio.
            importAudioURL(url)
        }
    }

    func openProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Audacity Project"
        panel.allowedContentTypes = Self.projectExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { openProject(url) }
    }

    @discardableResult
    func openInTab(_ url: URL) -> Bool {
        if Self.projectExtensions.contains(url.pathExtension.lowercased()) {
            return openProject(url, inTab: true)
        }
        guard withNewDocument(title: url.deletingPathExtension().lastPathComponent, mode: .waveform,
                              load: { au_import_file(url.path, -1, 0) }) else { return false }
        noteRecent(url, project: false)
        mediaPool = [MediaPoolItem(url: url)]
        return true
    }

    @discardableResult
    private func openProject(_ url: URL, inTab: Bool = false) -> Bool {
        let versions = url.path.withCString { au_project_recovery_options($0) }
        var recover = true
        if versions > 0 {
            let alert = NSAlert()
            alert.messageText = "Recover unsaved changes in \(url.lastPathComponent)?"
            alert.informativeText = "Studio will open a separate copy and leave the original intact. Save the copy under a new name to keep it."
            alert.addButton(withTitle: "Recover Copy")
            if versions == 2 { alert.addButton(withTitle: "Open Last Saved Copy") }
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn where versions == 2: recover = false
            default: return false
            }
        }
        if inTab {
            guard withNewDocument(title: url.deletingPathExtension().lastPathComponent,
                                  load: { au_project_open_version(url.path, recover) }) else { return false }
            noteRecent(url, project: true)
            return true
        }
        guard confirmDiscardUnsavedChangesIfNeeded(actionName: "opening another project") else { return false }
        let ok = url.path.withCString { au_project_open_version($0, recover) }
        reportLastErrorIf(ok, successMsg: versions > 0 ? "Opened a copy of \(url.lastPathComponent)" : "Opened \(url.lastPathComponent)")
        if ok {
            noteRecent(url, project: true)
            resetWorkspaceUIState()
            refreshSnapshot(invalidateWaveforms: true)
            fitSessionToViewport()
        }
        return ok
    }

    @discardableResult
    func saveProject(saveAs: Bool = false) -> Bool {
        guard !telemetry.recording else {
            statusMessage = "Press Stop before saving the project"
            return false
        }
        if !saveAs && !snapshot.path.isEmpty {
            let ok = au_project_save()
            if ok { noteRecent(URL(fileURLWithPath: snapshot.path), project: true) }
            reportLastErrorIf(ok, successMsg: "Saved project")
            refreshSnapshot(invalidateWaveforms: telemetry.hasRecordingTake)
            return ok
        }
        let panel = NSSavePanel()
        panel.title = "Save Audacity Project"
        let baseName = snapshot.path.isEmpty ? "Session" : snapshot.projectName
        panel.nameFieldStringValue = "\(baseName).aup3"
        panel.allowedContentTypes = [UTType(filenameExtension: "aup3") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            let ok = url.path.withCString { au_project_save_as($0) }
            if ok { noteRecent(url, project: true) }
            reportLastErrorIf(ok, successMsg: "Saved \(url.lastPathComponent)")
            refreshSnapshot(invalidateWaveforms: telemetry.hasRecordingTake)
            return ok
        }
        return false
    }

    var creatingInHub = false
    func createHubTake() {
        #if canImport(NeuralHub)
        guard !creatingInHub, !telemetry.hasRecordingTake else { return }
        creatingInHub = true
        let document = currentDocument, generation = waveformCacheGeneration, position = telemetry.playhead
        Task { @MainActor in
            defer { creatingInHub = false }
            do {
                let item = try await NeuralHub.create(["audio.wav.v1"])
                guard let file = item.file, file.pathExtension == "wav" else { return }
                _ = reviewAndImportHubWAV(file: file, position: position, document: document, generation: generation)
            } catch { errorMessage = error.localizedDescription }
        }
        #else
        errorMessage = "Install a Neural Hub enabled build of Audacity Studio to continue."
        #endif
    }

    #if canImport(NeuralHub)
    static var hubAgentToolNames: Set<String> { HubAgent.names }

    // The engine may reuse a numeric document ID after a restart.
    private let hubSession = UUID().uuidString

    /// Routes one known Hub tool through the SDK with original arguments and editor context.
    /// Discovery/status/execute return safe dictionaries; import acts only via human review.
    func hubAgentCall(name: String, arguments: [String: Any], authorized: () -> Bool) async -> (Bool, String) {
        func fail(_ message: String) -> (Bool, String) {
            (false, "{\"ok\":false,\"error\":\"\(message)\"}")
        }
        guard Self.hubAgentToolNames.contains(name) else { return fail("Unknown tool") }
        guard authorized() else { return fail("Agent access ended.") }
        let importing = name == "hub_import_result"
        if importing {
            guard !creatingInHub, !telemetry.hasRecordingTake else {
                return fail("Finish recording or reviewing the current take first.")
            }
            creatingInHub = true
        }
        defer { if importing { creatingInHub = false } }
        let document = currentDocument
        let context = "audacity:\(hubSession):\(document)"
        do {
            let reply = try await HubAgent.call(name: name, arguments: arguments, context: context,
                authorized: { authorized() && self.currentDocument == document }) { file in
                let position = self.telemetry.playhead
                guard self.reviewAndImportHubWAV(file: file, position: position, document: document,
                          generation: self.waveformCacheGeneration, authorized: authorized) else { return false }
                self.recordProvenance(actor: "external-agent", serverOrAgent: "Local MCP", action: name,
                    detail: "Imported Hub result at \(String(format: "%.2fs", position))")
                return true
            }
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
            return (true, String(decoding: data, as: UTF8.self))
        } catch CocoaError.userCancelled {
            return fail("Review was declined, access ended, or the project changed.")
        } catch {
            errorMessage = error.localizedDescription
            return fail("Hub request failed. Check Neural Hub Activity.")
        }
    }

    /// Shared human-review gate for Hub-produced WAV takes: validates, offers Audition,
    /// and imports at the playhead. Returns true only after a real import.
    private func reviewAndImportHubWAV(file: URL, position: Double, document: Int64, generation: Int, authorized: () -> Bool = { true }) -> Bool {
        guard let player = try? AVAudioPlayer(contentsOf: file) else {
            errorMessage = "The take is unavailable. No tracks were added."
            return false
        }
        guard player.duration.isFinite, player.duration > 0, (1...2).contains(player.numberOfChannels),
              document == currentDocument, generation == waveformCacheGeneration, !telemetry.hasRecordingTake else {
            errorMessage = "The project changed or the take is unavailable. No tracks were added."
            return false
        }
        let panel = NSAlert()
        panel.messageText = "Review audio from Neural Hub"
        panel.informativeText = String(format: "%@ audio, %.2f seconds. Add as a new track at %.2f seconds?", player.numberOfChannels == 1 ? "Mono" : "Stereo", player.duration, position)
        panel.addButton(withTitle: "Add Track")
        panel.addButton(withTitle: "Audition")
        panel.addButton(withTitle: "Discard")
        var response = panel.runModal()
        while response == .alertSecondButtonReturn {
            player.currentTime = 0
            player.play()
            response = panel.runModal()
        }
        player.stop()
        guard response == .alertFirstButtonReturn, !telemetry.hasRecordingTake,
              currentDocument == document, waveformCacheGeneration == generation else { return false }
        guard authorized() else { return false }
        return importAudioURL(file, insertTime: position)
    }
    #endif

    func importAudioPanel(targetTrackId: Int64 = -1, insertTime: Double = 0.0) {
        let panel = NSOpenPanel()
        panel.title = "Import Audio Files"
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .wav, .aiff, .mp3, .mpeg4Audio, .data]
        if panel.runModal() == .OK {
            for url in panel.urls {
                importAudioURL(url, targetTrackId: targetTrackId, insertTime: insertTime)
            }
        }
    }

    @discardableResult
    func importAudioURL(_ url: URL, targetTrackId: Int64 = -1, insertTime: Double = 0.0) -> Bool {
        let wasEmpty = snapshot.tracks.isEmpty
        let ok = url.path.withCString { au_import_file($0, targetTrackId, insertTime) }
        reportLastErrorIf(ok, successMsg: "Imported \(url.lastPathComponent)")
        guard ok else { return false }
        noteRecent(url, project: false)
        if !mediaPool.contains(where: { $0.url == url }) {
            mediaPool.append(MediaPoolItem(url: url))
        }
        refreshSnapshot(invalidateWaveforms: true)
        if wasEmpty {
            fitSessionToViewport()
        }
        return true
    }

    /// The engine decodes the complete set first, then inserts one undoable group.
    func insertGeneratedTracks(_ files: [(name: String, url: URL)], title: String,
                               provider: String, action: String) throws {
        guard showMCPStudioSheet, !telemetry.hasRecordingTake, !files.isEmpty else {
            throw MCPActionError("Stop recording and open Results before adding tracks.")
        }
        if telemetry.playing { stopTransport() }
        mcpClient.stopAudition()
        let paths = files.map { $0.url.path as NSString }
        let names = files.map { $0.name as NSString }
        let ok = withExtendedLifetime((paths, names)) {
            au_import_stems(paths.map(\.utf8String), names.map(\.utf8String), Int32(files.count), 0)
        }
        guard ok else {
            let reason = String(cString: au_engine_last_error())
            throw MCPActionError(reason.isEmpty ? "Couldn’t decode the audio. No tracks were added." : reason)
        }
        switchEditorMode(.multitrack)
        refreshSnapshot(invalidateWaveforms: true)
        if let first = snapshot.tracks.filter(\.isWave).suffix(files.count).first {
            selectOnlyWaveTrack(first.id)
        }
        seek(to: 0)
        fitSessionToViewport()
        recordProvenance(actor: "mcp-generator", serverOrAgent: provider, action: action,
                         detail: title, trackName: files.map(\.name).joined(separator: ", "))
        statusMessage = "Added \(files.count) tracks from \(title) at the start of the session"
        showMCPStudioSheet = false
    }

    func importLabelsPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Labels (.txt / .srt / .vtt)"
        panel.allowedContentTypes = [.plainText, .data]
        if panel.runModal() == .OK, let url = panel.url { importLabels(url) }
    }

    private func importLabels(_ url: URL) {
        let ok = url.path.withCString { au_import_labels($0) }
        reportLastErrorIf(ok, successMsg: "Imported labels from \(url.lastPathComponent)")
        refreshSnapshot()
    }

    func exportLabelsPanel() {
        let panel = NSSavePanel()
        panel.title = "Export Markers / Labels"
        panel.nameFieldStringValue = "Markers.txt"
        if panel.runModal() == .OK, let url = panel.url {
            let lblId = snapshot.tracks.first(where: { $0.isLabel })?.id ?? -1
            let ok = url.path.withCString { au_export_labels(lblId, $0) }
            reportLastErrorIf(ok, successMsg: "Exported labels to \(url.lastPathComponent)")
        }
    }

    // MARK: - Track Actions

    func addWaveTrack(channels: Int = 2) {
        let count = snapshot.tracks.filter(\.isWave).count + 1
        let name = channels == 1 ? "Mono Track \(count)" : "Audio Track \(count)"
        let id = name.withCString { au_track_add_wave($0, Int32(channels), snapshot.sampleRate) }
        reportLastErrorIf(id >= 0, successMsg: "Added \(name)")
        refreshSnapshot()
        if id >= 0 {
            selectOnlyWaveTrack(id)
        }
    }

    func addLabelTrack() {
        let id = "Markers".withCString { au_track_add_label($0) }
        reportLastErrorIf(id >= 0, successMsg: "Added Marker Track")
        refreshSnapshot()
    }

    func deleteTrack(_ id: Int64) {
        armedTrackIds.remove(id)
        reportLastErrorIf(au_track_delete(id), successMsg: "Deleted track")
        refreshSnapshot()
    }

    func duplicateTrack(_ id: Int64) {
        let newId = au_track_duplicate(id)
        reportLastErrorIf(newId >= 0, successMsg: "Duplicated track")
        refreshSnapshot(invalidateWaveforms: true)
        if newId >= 0 { selectOnlyWaveTrack(newId) }
    }

    func renameTrack(_ id: Int64, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ok = trimmed.withCString { au_track_rename(id, $0) }
        reportLastErrorIf(ok)
        refreshSnapshot()
    }

    func setTrackColor(_ id: Int64, colorIndex: Int) {
        _ = au_track_set_color(id, Int32(colorIndex))
        refreshSnapshot()
    }

    // A fader drag may deliver many values for one undo step. Only fetch the
    // descriptions when history actually moves, without rebuilding all clips.
    func refreshHistory() {
        var status = AUHistorySnapshot()
        guard au_history_poll_fast(&status) else { return }
        if status.current != snapshot.historyIndex || status.count != snapshot.history.count {
            struct History: Decodable {
                let current: Int
                let states: [HistoryItemModel]
            }
            if let history: History = fetchJSON(au_history_list_json()) {
                snapshot.historyIndex = history.current
                snapshot.history = history.states
            }
        }
        if status.can_undo != snapshot.canUndo { snapshot.canUndo = status.can_undo }
        if status.can_redo != snapshot.canRedo { snapshot.canRedo = status.can_redo }
        if status.dirty != snapshot.dirty {
            snapshot.dirty = status.dirty
            NSApp?.mainWindow?.isDocumentEdited = status.dirty
        }
    }

    func setTrackGainDb(_ id: Int64, gainDb: Float) {
        if au_track_set_gain_db(id, gainDb) {
            if let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) {
                snapshot.tracks[idx].gainDb = gainDb
            }
            refreshHistory()
        }
    }

    func setTrackPan(_ id: Int64, pan: Float) {
        if au_track_set_pan(id, pan) {
            if let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) {
                snapshot.tracks[idx].pan = pan
            }
            refreshHistory()
        }
    }

    func toggleMute(_ id: Int64) {
        guard let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) else { return }
        let next = !(snapshot.tracks[idx].mute ?? false)
        if au_track_set_mute(id, next) {
            snapshot.tracks[idx].mute = next
            refreshHistory()
        }
    }

    func toggleSolo(_ id: Int64) {
        if NSEvent.modifierFlags.contains(.option) {
            setSoloTracks(soloedTracks == [id] ? [] : [id])
            return
        }
        guard let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) else { return }
        let next = !(snapshot.tracks[idx].solo ?? false)
        if au_track_set_solo(id, next) {
            snapshot.tracks[idx].solo = next
            refreshHistory()
        }
    }

    func setMasterGainDb(_ db: Float) {
        if au_master_set_gain_db(db) {
            snapshot.masterGainDb = db
            refreshHistory()
        }
    }

    func mixToMono(_ id: Int64) {
        reportLastErrorIf(au_track_mix_to_mono(id), successMsg: "Mixed track to Mono")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func splitStereo(_ id: Int64) {
        reportLastErrorIf(au_track_split_stereo(id), successMsg: "Split stereo track to 2 mono tracks")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func swapChannels(_ id: Int64) {
        reportLastErrorIf(au_track_swap_channels(id), successMsg: "Swapped L/R channels")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func mixAndRender(replaceOriginals: Bool) {
        let id = au_track_mix_and_render(replaceOriginals, false)
        reportLastErrorIf(id >= 0, successMsg: replaceOriginals ? "Mixed & Rendered" : "Mixed to New Track")
        refreshSnapshot(invalidateWaveforms: true)
        if id >= 0 { selectOnlyWaveTrack(id) }
    }

    // MARK: - Clip & Multitrack Tool Actions

    func moveClip(trackId: Int64, clipId: Int64, newStart: Double, destTrackId: Int64? = nil) {
        if editLinked(trackId, clipId, "move", to: newStart) { return }
        let ok = au_clip_move(trackId, clipId, max(0, newStart), destTrackId ?? trackId)
        reportLastErrorIf(ok)
        refreshSnapshot(invalidateWaveforms: ok)
    }

    func trimClipLeft(trackId: Int64, clipId: Int64, newStart: Double) {
        if editLinked(trackId, clipId, "left", to: newStart) { return }
        reportLastErrorIf(au_clip_trim_left(trackId, clipId, newStart))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func trimClipRight(trackId: Int64, clipId: Int64, newEnd: Double) {
        if editLinked(trackId, clipId, "right", to: newEnd) { return }
        reportLastErrorIf(au_clip_trim_right(trackId, clipId, newEnd))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func slipClip(trackId: Int64, clipId: Int64, deltaSeconds: Double) {
        reportLastErrorIf(au_clip_slip(trackId, clipId, deltaSeconds))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func razorSplit(trackId: Int64, at time: Double) {
        if let selectedClipId, selectedTrackId == trackId,
           let c = selectedClip, time > c.start, time < c.end,
           editLinked(trackId, selectedClipId, "split", to: time) { return }
        let ok = au_clip_split_at(trackId, time)
        reportLastErrorIf(ok, successMsg: String(format: "Razor split at %.2fs", time))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func razorSplitAll(at time: Double) {
        let ok = au_clip_split_all_tracks_at(time)
        reportLastErrorIf(ok, successMsg: String(format: "Razor split all tracks at %.2fs", time))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func joinClips(trackId: Int64, entireTrack: Bool = false) {
        let sel = snapshot.selection
        let useRange = !entireTrack && sel.hasTimeRange
        let ok = au_clip_join(trackId, useRange ? sel.t0 : 0, useRange ? sel.t1 : 0)
        reportLastErrorIf(ok, successMsg: "Joined clips")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func deleteClip(trackId: Int64, clipId: Int64, ripple: Bool) {
        reportLastErrorIf(au_clip_delete(trackId, clipId, ripple), successMsg: ripple ? "Ripple Deleted Clip" : "Deleted Clip")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func duplicateClip(trackId: Int64, clipId: Int64) {
        if editLinked(trackId, clipId, "duplicate", to: 0) { return }
        let copy = au_clip_duplicate(trackId, clipId, -1)
        reportLastErrorIf(copy >= 0, successMsg: "Duplicated Clip")
        refreshSnapshot(invalidateWaveforms: true)
        if copy >= 0 {
            selectOnlyWaveTrack(trackId)
            selectedClipId = copy
        }
    }

    func setClipStretch(trackId: Int64, clipId: Int64, ratio: Double) {
        reportLastErrorIf(au_clip_set_stretch_ratio(trackId, clipId, ratio))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setClipPitch(trackId: Int64, clipId: Int64, cents: Int) {
        reportLastErrorIf(au_clip_set_pitch_cents(trackId, clipId, Int32(cents)))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setClipGainDb(trackId: Int64, clipId: Int64, db: Float) {
        reportLastErrorIf(au_clip_set_gain_db(trackId, clipId, db))
        refreshSnapshot()
    }

    func applyClipFadeIn(trackId: Int64, clipId: Int64, duration: Double, curve: Int = 1) {
        reportLastErrorIf(au_clip_apply_fade_in(trackId, clipId, duration, Int32(curve)))
        refreshSnapshot()
    }

    func applyClipFadeOut(trackId: Int64, clipId: Int64, duration: Double, curve: Int = 1) {
        reportLastErrorIf(au_clip_apply_fade_out(trackId, clipId, duration, Int32(curve)))
        refreshSnapshot()
    }

    func crossfadeSelection(equalPower: Bool = true) {
        guard let tid = selectedTrackId else { return }
        let sel = snapshot.selection
        let ok: Bool
        if sel.hasTimeRange {
            ok = au_clip_crossfade(tid, sel.t0, sel.t1, equalPower)
        } else {
            ok = au_clip_crossfade(tid, max(0, telemetry.playhead - 0.25), telemetry.playhead + 0.25, equalPower)
        }
        reportLastErrorIf(ok, successMsg: equalPower ? "Applied Equal-Power Crossfade" : "Applied Linear Crossfade")
        refreshSnapshot(invalidateWaveforms: true)
    }

    // MARK: - Range Editing, Automation, Markers & History

    func focusWaveform(at time: Double) {
        selectedClipId = selectedTrack?.clips?.first { $0.start <= time && time < $0.end }?.id
        setSelection(t0: time, t1: time)
    }

    /// The preview and Apply must address the same audio, even when the
    /// waveform editor shows several clips and the gaps between them.
    var waveformGainRange: Range<Double>? {
        guard let track = selectedTrack, let clips = track.clips else { return nil }
        let sel = snapshot.selection
        if sel.hasTimeRange {
            guard clips.contains(where: { $0.start < sel.t1 && $0.end > sel.t0 }) else { return nil }
            return sel.t0..<sel.t1
        }
        guard let clip = clips.first(where: { $0.id == selectedClipId }), clip.end > clip.start else { return nil }
        return clip.start..<clip.end
    }

    func applyWaveformGain(_ gainDB: Double) -> Bool {
        guard let track = selectedTrack, let range = waveformGainRange else {
            statusMessage = "Click a clip or select audio to adjust its gain."
            return false
        }
        if snapshot.selection.hasSpectralRange { return editSpectralBand(gainDB: gainDB) }
        let ratio = pow(10.0, gainDB / 20.0)
        if editorMode == .waveform && waveformSelections.count > 1 {
            let ok = changeRangeGain(ratio, ranges: waveformSelections)
            if ok { lastEffect = ("builtin:Amplify", track.id, nil, .waveformGain(gainDB), focusedChannel) }
            return ok
        }
        return applyEffectTargeted(pluginId: "builtin:Amplify", trackId: track.id,
                                   t0: range.lowerBound, t1: range.upperBound,
                                   paramsJson: #"{"Ratio":\#(ratio),"AllowClipping":true}"#,
                                   operation: .waveformGain(gainDB))
    }

    /// A spectral edit must never fall back to processing all tracks or the
    /// entire time range. Keep the same target for the keyboard, menus and HUD.
    @discardableResult
    func editSpectralBand(gainDB: Double? = nil) -> Bool {
        let sel = snapshot.selection
        guard sel.hasSpectralRange, sel.hasTimeRange, let track = selectedTrack, track.isWave,
              sel.f0 < (track.sampleRate ?? snapshot.sampleRate) / 2,
              track.clips?.contains(where: { $0.start < sel.t1 && $0.end > sel.t0 }) == true else {
            statusMessage = "Drag a box over audio in the spectrogram to select a frequency band."
            return false
        }
        let effect = gainDB == nil ? "nyquist:spectral-delete" : "nyquist:SpectralEditParametricEQ"
        let params = gainDB.map { "{\"CONTROL-GAIN\":\($0)}" }
        let ok = applyEffectTargeted(pluginId: effect, trackId: track.id,
                                     t0: sel.t0, t1: sel.t1, f0: sel.f0, f1: sel.f1,
                                     paramsJson: params, operation: .spectral(gainDB))
        if ok {
            errorMessage = nil
            let action = gainDB.map { String(format: "Band EQ %+.1f dB", $0) } ?? "Spectral Delete"
            statusMessage = String(format: "%@ · %.0f–%.0f Hz · %.3f–%.3f s", action, sel.f0, sel.f1, sel.t0, sel.t1)
        }
        return ok
    }

    func previewCut() {
        let range = snapshot.selection
        guard range.hasTimeRange, !range.hasSpectralRange, !telemetry.hasRecordingTake else { return }
        reportLastErrorIf(au_transport_preview_cut(range.t0, range.t1, 1.5),
                          successMsg: "Previewing the cut · Stop to return to the playhead")
    }

    func cutSelection(splitCut: Bool = false) {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_cut(sel.t0, sel.t1, splitCut), successMsg: "Cut selection")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func copySelection() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_copy(sel.t0, sel.t1), successMsg: "Copied selection")
    }

    func pasteAtPlayhead() {
        let sel = snapshot.selection
        let ok: Bool
        if sel.hasTimeRange {
            ok = au_edit_paste_replacing(sel.t0, sel.t1)
        } else {
            ok = au_edit_paste_replacing(telemetry.playhead, telemetry.playhead)
        }
        reportLastErrorIf(ok, successMsg: "Pasted audio")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func deleteSelection(ripple: Bool) {
        let sel = snapshot.selection
        if sel.hasSpectralRange {
            editSpectralBand()
            return
        }
        guard sel.hasTimeRange else { return }
        let deleted = au_edit_delete(sel.t0, sel.t1, ripple)
        #if canImport(NeuralHub)
        if deleted && ripple { help.completed("remove") }
        #endif
        reportLastErrorIf(deleted, successMsg: ripple ? "Ripple Deleted" : "Split Deleted")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func deleteSelectionOrSelectedClip(ripple: Bool) {
        if snapshot.selection.hasTimeRange || snapshot.selection.hasSpectralRange {
            deleteSelection(ripple: ripple)
        } else if editorMode == .multitrack, let tid = selectedTrackId, let cid = selectedClipId {
            deleteClip(trackId: tid, clipId: cid, ripple: ripple)
        }
    }

    func silenceSelection() {
        let sel = snapshot.selection
        if sel.hasSpectralRange {
            editSpectralBand()
            return
        }
        guard sel.hasTimeRange else { return }
        if editorMode == .waveform && (waveformSelections.count > 1 || focusedChannel != .both) {
            let silenced = changeRangeGain(0, ranges: waveformSelections)
            #if canImport(NeuralHub)
            if silenced { help.completed("silence") }
            #endif
            return
        }
        let silenced = au_edit_silence(sel.t0, sel.t1)
        #if canImport(NeuralHub)
        if silenced { help.completed("silence") }
        #endif
        reportLastErrorIf(silenced, successMsg: "Silenced selection")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func trimToSelection() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_trim_to_selection(sel.t0, sel.t1), successMsg: "Trimmed to selection")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setEnvelopePoint(trackId: Int64, clipId: Int64, time: Double, gain: Double) {
        reportLastErrorIf(au_envelope_set_point(trackId, clipId, time, gain))
        refreshSnapshot()
    }

    func moveEnvelopePoint(trackId: Int64, clipId: Int64, index: Int, time: Double, gain: Double) {
        reportLastErrorIf(au_envelope_move_point(trackId, clipId, Int32(index), time, gain))
        refreshSnapshot()
    }

    func removeEnvelopePoint(trackId: Int64, clipId: Int64, index: Int) {
        reportLastErrorIf(au_envelope_remove_point(trackId, clipId, Int32(index)))
        refreshSnapshot()
    }

    func clearEnvelope(trackId: Int64, clipId: Int64) {
        reportLastErrorIf(au_envelope_clear(trackId, clipId))
        refreshSnapshot()
    }

    func addMarker(title: String = "Marker") {
        let sel = snapshot.selection
        let t0 = sel.hasTimeRange ? sel.t0 : telemetry.playhead
        let t1 = sel.hasTimeRange ? sel.t1 : telemetry.playhead
        let lblTrackId = snapshot.tracks.first(where: { $0.isLabel })?.id ?? -1
        let id = title.withCString { au_label_add(lblTrackId, t0, t1, $0) }
        reportLastErrorIf(id >= 0, successMsg: "Added marker '\(title)'")
        refreshSnapshot()
    }

    func updateMarker(trackId: Int64, labelId: Int64, t0: Double, t1: Double, title: String) {
        let ok = title.withCString { au_label_update(trackId, labelId, t0, t1, $0) }
        reportLastErrorIf(ok, successMsg: "Updated marker '\(title)'")
        refreshSnapshot()
    }

    func deleteMarker(trackId: Int64, labelId: Int64) {
        reportLastErrorIf(au_label_delete(trackId, labelId), successMsg: "Deleted marker")
        refreshSnapshot()
    }

    var canUndoAudio: Bool { !telemetry.hasRecordingTake && snapshot.canUndo }
    var canRedoAudio: Bool { !telemetry.hasRecordingTake && snapshot.canRedo }

    func undo() {
        guard !telemetry.hasRecordingTake else { return }
        reportLastErrorIf(au_history_undo(), successMsg: "Undo")
        rackParamsGeneration &+= 1
        refreshSnapshot(invalidateWaveforms: true)
    }

    func redo() {
        guard !telemetry.hasRecordingTake else { return }
        reportLastErrorIf(au_history_redo(), successMsg: "Redo")
        rackParamsGeneration &+= 1
        refreshSnapshot(invalidateWaveforms: true)
    }

    func jumpToHistory(_ index: Int) {
        guard !telemetry.hasRecordingTake else { return }
        reportLastErrorIf(au_history_jump_to(Int32(index)), successMsg: "Jumped to history state")
        rackParamsGeneration &+= 1
        refreshSnapshot(invalidateWaveforms: true)
    }

    func metadataTags() -> [String: String]? {
        fetchJSON(au_tags_get_json())
    }

    func saveMetadata(_ tags: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(tags) else {
            errorMessage = "Could not encode metadata."
            return false
        }
        let ok = au_tags_set_json(String(decoding: data, as: UTF8.self))
        reportLastErrorIf(ok, successMsg: "Updated Metadata Tags")
        if ok { refreshHistory() }
        return ok
    }

    // MARK: - Effects, Realtime Effects Rack, Noise Reduction & Nyquist

    func openEffectEditor(_ pluginId: String, trackId: Int64? = nil, slotIndex: Int? = nil) {
        activeSheet = .effect(ActiveEffectSheet(pluginId: pluginId, trackId: trackId, slotIndex: slotIndex))
    }

    func runMacroSteps(_ steps: String, batchFile: String?) -> [String] {
        struct Result: Decodable { let log: [String] }
        let files: String?
        if let path = batchFile {
            guard !path.isEmpty, let data = try? JSONEncoder().encode([path]) else {
                return ["FAILED: Invalid batch file path."]
            }
            files = String(decoding: data, as: UTF8.self)
        } else {
            files = nil
        }
        let result: Result? = fetchJSON(au_macro_run_json(steps, files))
        return result?.log ?? ["FAILED: Could not read macro results."]
    }

    func applyEffect(pluginId: String, paramsJson: String? = nil) -> Bool {
        let sel = snapshot.selection
        let isGenerator = (effects.first(where: { $0.id == pluginId })?.effectType == 1)
        let t0 = sel.hasTimeRange ? sel.t0 : (isGenerator ? telemetry.playhead : 0.0)
        let t1 = sel.hasTimeRange ? sel.t1 : (isGenerator ? telemetry.playhead : 0.0)
        let f0 = sel.hasSpectralRange ? sel.f0 : -1.0
        let f1 = sel.hasSpectralRange ? sel.f1 : -1.0
        return applyEffectTargeted(pluginId: pluginId, trackId: -1, t0: t0, t1: t1, f0: f0, f1: f1, paramsJson: paramsJson)
    }

    func applyEffectTargeted(
        pluginId: String,
        trackId: Int64,
        t0: Double,
        t1: Double,
        f0: Double = -1.0,
        f1: Double = -1.0,
        paramsJson: String? = nil,
        operation: RepeatOperation = .effect
    ) -> Bool {
        let channel = selectedTrack?.id == trackId ? focusedChannel : .both
        let ok = pluginId.withCString { pid in
            if channel != .both {
                return au_effect_apply_channel(pid, trackId, channel.rawValue, t0, t1, f0, f1, paramsJson)
            }
            if let pj = paramsJson {
                return pj.withCString { au_effect_apply_targeted(pid, trackId, t0, t1, f0, f1, $0) }
            }
            return au_effect_apply_targeted(pid, trackId, t0, t1, f0, f1, nil)
        }
        if ok {
            lastEffect = (pluginId, trackId, paramsJson, operation, channel)
            let ename = effects.first(where: { $0.id == pluginId })?.name ?? pluginId
            statusMessage = "Applied \(ename)"
            if let msgPtr = au_effect_last_message() {
                let msg = String(cString: msgPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty {
                    infoMessage = "\(ename): \(msg)"
                }
            }
        } else {
            reportLastErrorIf(false)
        }
        refreshSnapshot(invalidateWaveforms: true)
        return ok
    }

    func repeatLastEffect() {
        guard !telemetry.hasRecordingTake, let last = lastEffect else { return }
        if last.track < 0 {
            _ = applyEffect(pluginId: last.id, paramsJson: last.parameters)
            return
        }
        // Re-evaluate the selection with the original tool's safeguards.
        // A missing or unfocused target must never become "all selected".
        guard selectedTrack?.id == last.track else {
            statusMessage = "Select the original track to repeat this edit."
            return
        }
        guard focusedChannel == last.channel else {
            statusMessage = "Restore the original channel selection (\(last.channel.title)) before repeating."
            return
        }
        switch last.operation {
        case .waveformGain(let gain): _ = applyWaveformGain(gain)
        case .spectral(let gain): _ = editSpectralBand(gainDB: gain)
        case .restoration(let edit):
            if !restoreAudio(edit) { statusMessage = "Choose a valid range on the original track to repeat this repair." }
        case .effect:
            let sel = snapshot.selection
            guard sel.hasTimeRange else {
                statusMessage = "Select audio on the original track to repeat this edit."
                return
            }
            _ = applyEffectTargeted(pluginId: last.id, trackId: last.track, t0: sel.t0, t1: sel.t1,
                                    f0: sel.f0, f1: sel.f1, paramsJson: last.parameters)
        }
    }

    func captureNoisePrint(trackID: Int64 = -1) {
        let sel = snapshot.selection
        guard sel.hasTimeRange else {
            errorMessage = "Select a noise-only region on the timeline first to capture Noise Print"
            return
        }
        let ok = au_noise_reduction_capture_profile_targeted(trackID, sel.t0, sel.t1)
        reportLastErrorIf(ok, successMsg: "Captured Noise Print (\(String(format: "%.2fs", sel.duration)))")
        refreshSnapshot()
    }

    func addRealtimeEffect(trackId: Int64, pluginId: String) {
        let slot = pluginId.withCString { au_rtfx_add(trackId, $0) }
        reportLastErrorIf(slot >= 0, successMsg: "Added FX to \(trackId < 0 ? "Master Bus" : "Track")")
        if slot >= 0 {
            selectedRackSlotIndex = Int(slot)
        }
        refreshSnapshot()
    }

    func removeRealtimeEffect(trackId: Int64, slotIndex: Int) {
        let ok = au_rtfx_remove(trackId, Int32(slotIndex))
        reportLastErrorIf(ok, successMsg: "Removed FX slot")
        if ok {
            if let sel = selectedRackSlotIndex {
                if sel == slotIndex { selectedRackSlotIndex = nil }
                else if sel > slotIndex { selectedRackSlotIndex = sel - 1 }
            }
            rackParamsGeneration &+= 1
        }
        refreshSnapshot()
    }

    func moveRealtimeEffect(trackId: Int64, from: Int, to: Int) {
        let ok = au_rtfx_move(trackId, Int32(from), Int32(to))
        reportLastErrorIf(ok)
        if ok {
            if let sel = selectedRackSlotIndex {
                if sel == from {
                    selectedRackSlotIndex = to
                } else if from < sel && to >= sel {
                    selectedRackSlotIndex = sel - 1
                } else if from > sel && to <= sel {
                    selectedRackSlotIndex = sel + 1
                }
            }
            rackParamsGeneration &+= 1
        }
        refreshSnapshot()
    }

    func toggleRealtimeSlotActive(trackId: Int64, slotIndex: Int, active: Bool) {
        reportLastErrorIf(au_rtfx_set_slot_active(trackId, Int32(slotIndex), active))
        refreshSnapshot()
    }

    func toggleRealtimeRackActive(trackId: Int64, active: Bool) {
        reportLastErrorIf(au_rtfx_set_rack_active(trackId, active))
        refreshSnapshot()
    }

    func getEffectParams(pluginId: String, trackId: Int64? = nil, slotIndex: Int? = nil) -> EffectParamsResponse {
        if let tid = trackId, let si = slotIndex {
            return fetchJSON(au_rtfx_get_params_json(tid, Int32(si))) ?? EffectParamsResponse()
        }
        return pluginId.withCString { fetchJSON(au_effect_get_params_json($0)) } ?? EffectParamsResponse()
    }

    @discardableResult
    func setEffectParams(pluginId: String, paramsJson: String, trackId: Int64? = nil, slotIndex: Int? = nil) -> Bool {
        if let tid = trackId, let si = slotIndex {
            return paramsJson.withCString { au_rtfx_set_params_json(tid, Int32(si), $0) }
        } else {
            return pluginId.withCString { pid in
                paramsJson.withCString { au_effect_set_params_json(pid, $0) }
            }
        }
    }

    @discardableResult
    func flushRealtimeParams(trackId: Int64, slotIndex: Int) -> Bool {
        guard au_rtfx_flush_params(trackId, Int32(slotIndex)) else { return false }
        refreshHistory()
        return true
    }

    func loadEffectPreset(pluginId: String, preset: String, trackId: Int64? = nil, slotIndex: Int? = nil) -> Bool {
        if let tid = trackId, let si = slotIndex {
            guard preset.withCString({ au_rtfx_load_preset(tid, Int32(si), $0) }) else { return false }
            rackParamsGeneration &+= 1
            refreshHistory()
            return true
        } else {
            return pluginId.withCString { pid in
                preset.withCString { au_effect_load_preset(pid, $0) }
            }
        }
    }

    func saveEffectPreset(pluginId: String, preset: String, trackId: Int64? = nil, slotIndex: Int? = nil) -> Bool {
        if let tid = trackId, let si = slotIndex {
            return preset.withCString { au_rtfx_save_preset(tid, Int32(si), $0) }
        } else {
            return pluginId.withCString { pid in
                preset.withCString { au_effect_save_preset(pid, $0) }
            }
        }
    }

    func runNyquistPrompt(code: String) -> NyquistPromptResult {
        let sel = snapshot.selection
        let res: NyquistPromptResult? = code.withCString {
            fetchJSON(au_nyquist_run_prompt($0, sel.hasTimeRange ? sel.t0 : 0, sel.hasTimeRange ? sel.t1 : 0, sel.f0, sel.f1))
        }
        refreshSnapshot(invalidateWaveforms: true)
        return res ?? NyquistPromptResult(ok: false, output: "", error: "Nyquist execution failed")
    }

    func findClipping() {
        let sel = snapshot.selection
        let count = au_analyze_find_clipping(sel.hasTimeRange ? sel.t0 : 0, sel.hasTimeRange ? sel.t1 : 0, 3, 3)
        statusMessage = count > 0 ? "Found \(count) clipped regions (added to Clipping marker track)" : "No clipping detected"
        refreshSnapshot()
    }

    func scanRestorationRange() -> ClippingReport? {
        guard !telemetry.hasRecordingTake, let range = restorationRange, range.canProcess else { return nil }
        let report: ClippingReport? = fetchJSON(au_track_clipping_json(range.trackID, range.start, range.end))
        reportLastErrorIf(report != nil)
        return report
    }

    // MARK: - ITU-R BS.1770-4 Loudness & 4x True Peak Analysis + Normalization

    func resetLiveLoudness() {
        au_loudness_reset()
        clearLoudnessDisplay()
    }

    private func clearLoudnessDisplay() {
        telemetry.lufsMomentary = -70
        telemetry.lufsShortTerm = -70
        telemetry.lufsIntegrated = -70
        telemetry.lufsRange = 0
        telemetry.truePeakL = -120
        telemetry.truePeakR = -120
        telemetry.truePeakMax = -120
        telemetry.lufsHasSignal = false
        telemetry.lufsIncomplete = false
    }

    func analyzeLoudness(useSelection: Bool = true, selectedTracksOnly: Bool = false) -> LoudnessAnalysisResult? {
        let sel = snapshot.selection
        let t0 = (useSelection && sel.hasTimeRange) ? sel.t0 : 0.0
        let t1 = (useSelection && sel.hasTimeRange) ? sel.t1 : 0.0
        guard let raw = au_analyze_loudness_json(t0, t1, selectedTracksOnly) else { return nil }
        let str = String(cString: raw)
        au_engine_free_string(raw)
        guard let data = str.data(using: .utf8) else { return nil }
        return try? decoder.decode(LoudnessAnalysisResult.self, from: data)
    }

    @discardableResult
    func normalizeLoudness(
        targetLufs: Double,
        maxTruePeakDbtp: Double = -1.0,
        useSelection: Bool = true,
        selectedTracksOnly: Bool = false
    ) -> Bool {
        let sel = snapshot.selection
        let t0 = (useSelection && sel.hasTimeRange) ? sel.t0 : 0.0
        let t1 = (useSelection && sel.hasTimeRange) ? sel.t1 : 0.0
        let ok = au_loudness_normalize_target(t0, t1, targetLufs, maxTruePeakDbtp, selectedTracksOnly)
        reportLastErrorIf(ok, successMsg: String(format: "Applied loudness normalization (target %.1f LUFS, ceiling %.1f dBTP)", targetLufs, maxTruePeakDbtp))
        if ok {
            recordProvenance(
                actor: "loudness-engine",
                serverOrAgent: "ITU-R BS.1770-4",
                action: "Normalize Loudness",
                detail: String(format: "Target %.1f LUFS / ceiling %.1f dBTP (%@)", targetLufs, maxTruePeakDbtp, selectedTracksOnly ? "selected tracks" : "full mix")
            )
            refreshSnapshot(invalidateWaveforms: true)
        }
        return ok
    }

    // MARK: - AI & Agent Provenance Ledger + MCP Audio Export / Import Helpers

    static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("AudacityStudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var provenanceFileURL: URL {
        Self.appSupportDir.appendingPathComponent("provenance.json")
    }

    func loadProvenanceLedger() {
        guard let data = try? Data(contentsOf: provenanceFileURL),
              let loaded = try? decoder.decode([AIProvenanceEntry].self, from: data) else { return }
        provenanceLog = loaded
    }

    func recordProvenance(actor: String, serverOrAgent: String, action: String, detail: String, trackName: String? = nil) {
        let entry = AIProvenanceEntry(
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            actor: actor,
            serverOrAgent: serverOrAgent,
            action: action,
            detail: detail,
            trackName: trackName
        )
        provenanceLog.insert(entry, at: 0)
        if provenanceLog.count > 250 {
            provenanceLog = Array(provenanceLog.prefix(250))
        }
        if let data = try? JSONEncoder().encode(provenanceLog) {
            try? data.write(to: provenanceFileURL, options: .atomic)
        }
    }

    func clearProvenanceLedger() {
        provenanceLog.removeAll()
        try? FileManager.default.removeItem(at: provenanceFileURL)
    }

    /// Exports an audio snippet from the live session (Full Mix, Active Track, Time Selection, or Selected Clip)
    /// into a temporary WAV/MP3 file without mutating user track selection!
    func exportAudioSnippetForMCP(source: String, formatId: String = "WAV") -> URL? {
        guard !snapshot.tracks.filter(\.isWave).isEmpty else { return nil }
        let ext = formatId.lowercased() == "mp3" ? "mp3" : "wav"
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("audacity-mcp-inputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let outUrl = outDir.appendingPathComponent("mcp_in_\(UUID().uuidString.prefix(8)).\(ext)")

        let rate = max(8000.0, snapshot.sampleRate)
        let sel = snapshot.selection
        var useRange = false
        var selectedOnly = false
        var t0 = 0.0
        var t1 = 0.0
        var temporaryOnlyTrackId: Int64? = nil

        switch source {
        case "full_mix":
            useRange = false
            selectedOnly = false
        case "active_track":
            guard let tid = selectedTrack?.id else { return nil }
            temporaryOnlyTrackId = tid
            selectedOnly = true
        case "selection":
            guard sel.hasTimeRange else { return nil }
            useRange = true
            t0 = sel.t0
            t1 = sel.t1
        case "selected_clip":
            guard let tr = selectedTrack, let clip = selectedClip else { return nil }
            temporaryOnlyTrackId = tr.id
            useRange = true
            selectedOnly = true
            t0 = clip.start
            t1 = clip.end
        default:
            return nil
        }

        // Preserve & restore user's exact track selection so MCP input export never mutates UI selection!
        let priorSelection: [(Int64, Bool)] = snapshot.tracks.filter(\.isWave).map { ($0.id, $0.selected) }
        if let onlyId = temporaryOnlyTrackId {
            for (tid, _) in priorSelection {
                _ = au_track_set_selected(tid, tid == onlyId)
            }
        }
        defer {
            if temporaryOnlyTrackId != nil {
                for (tid, wasSel) in priorSelection {
                    _ = au_track_set_selected(tid, wasSel)
                }
            }
        }

        let ok = outUrl.path.withCString { p in
            formatId.withCString { f in
                au_export_audio_ex(p, f, rate, 2, useRange, selectedOnly, t0, t1, nil)
            }
        }
        return ok ? outUrl : nil
    }

    /// Imports an AI-generated audio file onto a new track at playhead, at 0:00, or replacing the active selection!
    @discardableResult
    func importGeneratedAudio(
        url: URL,
        placement: String, // "playhead" | "start" | "replace_selection"
        trackTitle: String,
        sourceServer: String,
        toolName: String,
        promptSummary: String
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "Generated audio file no longer exists on disk."
            return false
        }
        let hasSel = snapshot.selection.hasTimeRange
        let selStart = snapshot.selection.t0
        let selEnd = snapshot.selection.t1
        let insertTime: Double
        if placement == "replace_selection", hasSel {
            insertTime = selStart
        } else if placement == "playhead" {
            insertTime = max(0.0, telemetry.playhead)
        } else {
            insertTime = 0.0
        }

        // Import FIRST before mutating/deleting user selection so a corrupt file can NEVER destroy user audio!
        let beforeIds = Set(snapshot.tracks.map(\.id))
        let priorSelectedIds = Set(snapshot.tracks.filter { $0.isWave && $0.selected }.map(\.id))
        // The named import writes the track and clip titles before committing
        // one history state. Keep regular import for multi-stream files.
        let title = trackTitle.isEmpty ? url.deletingPathExtension().lastPathComponent : trackTitle
        let named = url.path.withCString { path in
            title.withCString { name in au_import_stems([path], [name], 1, insertTime) }
        }
        let ok = named || url.path.withCString { au_import_file($0, -1, insertTime) }
        reportLastErrorIf(ok, successMsg: "Imported AI audio: \(title)")
        if ok {
            refreshSnapshot(invalidateWaveforms: true)
            let newTrack = snapshot.tracks.first(where: { !beforeIds.contains($0.id) && $0.isWave })
            if placement == "replace_selection", hasSel, !priorSelectedIds.isEmpty {
                // Ensure newly imported track is NOT selected while split-deleting the replaced region on original track(s)
                if let nt = newTrack { _ = au_track_set_selected(nt.id, false) }
                for tid in priorSelectedIds { _ = au_track_set_selected(tid, true) }
                _ = au_edit_delete(selStart, selEnd, false)
                refreshSnapshot(invalidateWaveforms: true)
            }
            if let nt = newTrack {
                if !named { renameTrack(nt.id, name: title) }
                selectOnlyWaveTrack(nt.id)
            }
            recordProvenance(
                actor: "mcp-generator",
                serverOrAgent: sourceServer,
                action: toolName,
                detail: promptSummary.isEmpty ? url.lastPathComponent : promptSummary,
                trackName: trackTitle
            )
        }
        return ok
    }

    // MARK: - Tile-Cached Waveform & Spectrogram Buffers for Metal GPU

    func fetchWaveformSlice(
        trackId: Int64,
        clip: ClipModel,
        channel: Int,
        t0: Double? = nil,
        t1: Double? = nil,
        columns: Int
    ) -> WaveformSliceResult {
        tileCache.waveformSlice(
            trackId: trackId,
            clip: clip,
            channel: channel,
            t0: t0 ?? clip.start,
            t1: t1 ?? clip.end,
            targetColumns: columns
        )
    }

    func fetchTrackWaveformSlice(
        track: TrackModel,
        channel: Int,
        t0: Double,
        t1: Double,
        columns: Int
    ) -> WaveformSliceResult {
        tileCache.trackWaveformSlice(
            track: track,
            channel: channel,
            t0: t0,
            t1: t1,
            targetColumns: columns,
            generation: waveformCacheGeneration
        )
    }

    func trackEndTime(_ track: TrackModel) -> Double {
        let clipMax = (track.clips ?? []).map(\.end).max() ?? 0.0
        return max(clipMax, 0.0)
    }

    var activeTrackDuration: Double {
        if let tr = selectedTrack {
            let end = trackEndTime(tr)
            if end > 0.0 { return end }
        }
        return max(1.0, snapshot.duration)
    }

    func fetchSpectrogramSlice(
        trackId: Int64,
        clip: ClipModel?,
        channel: Int = -1,
        t0: Double,
        t1: Double,
        width: Int,
        height: Int
    ) -> SpectrogramSliceResult {
        tileCache.spectrogramSlice(
            trackId: trackId,
            clip: clip,
            channel: channel,
            t0: t0,
            t1: t1,
            width: width,
            height: height,
            fftSize: spectrogramFftSize,
            scaleMode: spectrogramScaleMode,
            sampleRate: snapshot.tracks.first(where: { $0.id == trackId })?.sampleRate ?? snapshot.sampleRate,
            generation: waveformCacheGeneration
        )
    }

    // MARK: - Active Selected Track / Clip Helpers

    var selectedTrack: TrackModel? {
        guard let id = selectedTrackId else { return nil }
        return snapshot.tracks.first(where: { $0.id == id && $0.isWave })
    }

    var selectedClip: ClipModel? {
        guard let id = selectedClipId else { return nil }
        return selectedTrack?.clips?.first(where: { $0.id == id })
    }

    var totalTimelineDuration: Double {
        max(16.0, monitorDuration + 6.0)
    }
}
