import SwiftUI
import AppKit
import Accelerate
import UniformTypeIdentifiers
import CAudacityEngine

@Observable
@MainActor
final class StudioStore {
    // MARK: - Core Engine State
    var isEngineReady: Bool = false
    var snapshot: ProjectSnapshot = ProjectSnapshot()
    var transport: TransportState = TransportState()
    var meters: MeterSnapshot = MeterSnapshot()
    var masterPeakHoldL: Float = -120
    var masterPeakHoldR: Float = -120
    var masterClipped: Bool = false

    // Live scope samples for real-time FFT & Phase Correlation Scope
    var scopeLeft: [Float] = Array(repeating: 0, count: 1024)
    var scopeRight: [Float] = Array(repeating: 0, count: 1024)
    var liveSpectrumDb: [Float] = Array(repeating: -96, count: 128)
    var stereoCorrelation: Float = 1.0

    // Catalogs from AU3 Engine
    var effects: [EffectDescriptor] = []
    var exportFormats: [ExportFormatModel] = []
    var devices: AudioDevicesResponse = AudioDevicesResponse(hosts: [], outputs: [], inputs: [])
    var deviceConfig: AudioDeviceConfig = AudioDeviceConfig()

    // MARK: - Adobe Audition Workspace & Tool State
    var editorMode: EditorMode = .multitrack
    var activeTool: EditTool = .move
    var activeSidebarTab: SidebarTab = .effects
    var activeBottomTab: BottomDockTab = .mixer
    var workspacePreset: WorkspacePreset = .multitrack
    var showSidebar: Bool = true
    var showBottomDock: Bool = true
    var showSpectralDisplay: Bool = false
    var spectralSplitRatio: CGFloat = 0.48
    var spectrogramColormap: Int = 0         // 0=Audition Magma, 1=Cyan Thermal, 2=Grayscale
    var spectrogramFftSize: Int = 1024
    var spectrogramScaleMode: Int = 1        // 0=Linear, 1=Logarithmic, 2=Mel

    // Timeline Zoom, Scroll & Snap
    var pixelsPerSecond: CGFloat = 95.0
    var scrollOffsetSeconds: Double = 0.0
    var trackHeight: CGFloat = 112.0
    var snapEnabled: Bool = true
    var snapDivisionBeats: Double = 0.5      // 1/8th note default
    var timeFormat: TimeDisplayFormat = .hmsMs
    var loopEnabled: Bool = false
    var recordOverdub: Bool = true
    var recordNewTrack: Bool = false
    var armedTrackIds: Set<Int64> = []
    var expandedAutomationTracks: Set<Int64> = []
    var expandedSpectralTracks: Set<Int64> = []

    // Selection & Focus
    var selectedTrackId: Int64? = nil
    var selectedClipId: Int64? = nil
    var rackTargetMaster: Bool = false
    var lastAppliedEffectId: String? = nil

    // Media Pool (Files panel)
    var mediaPool: [MediaPoolItem] = []

    // Sheets & Auxiliary Windows
    var activeEffectSheet: ActiveEffectSheet? = nil
    var showNyquistPromptSheet: Bool = false
    var showPlotSpectrumSheet: Bool = false
    var showContrastSheet: Bool = false
    var showExportSheet: Bool = false
    var showImportRawSheet: Bool = false
    var showMetadataSheet: Bool = false
    var showMacrosSheet: Bool = false
    var showPreferencesSheet: Bool = false
    var showEffectPickerPopover: Bool = false
    var effectPickerTargetTrackId: Int64? = nil // nil = Master Bus (-1)

    // Status & Toast
    var statusMessage: String = "Ready"
    var errorMessage: String? = nil
    var waveformCacheGeneration: Int = 0

    // High-speed local peak/spectrogram cache (keyed by clip/version/cols)
    private var peakCache: [String: [Float]] = [:]
    private var specCache: [String: [Float]] = [:]
    private var pollTimer: Timer?
    private let decoder = JSONDecoder()

    // MARK: - Lifecycle

    func bootEngine() {
        guard !isEngineReady else { return }

        // Resolve Audacity share/ directory (bundled inside .app OR upstream source tree)
        let resDir = resolveResourcesDirectory()
        let ok = resDir.withCString { au_engine_init($0) }
        if !ok {
            errorMessage = String(cString: au_engine_last_error())
            return
        }

        isEngineReady = true
        reloadCatalogs()
        refreshSnapshot()
        startPollingTimer()

        // Create a rich starter Multitrack session immediately if empty so user can play & test right away
        if snapshot.tracks.isEmpty {
            createStarterSession()
        }
        statusMessage = "Audacity Studio Engine Ready (\(effects.count) effects & plugins loaded)"
    }

    func shutdownEngine() {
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
        // Fallback for `swift run` during development: resolve relative to repo root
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
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickRealtimeState()
            }
        }
    }

    private func tickRealtimeState() {
        guard isEngineReady else { return }
        au_engine_pump_events()

        if let t: TransportState = fetchJSON(au_transport_state_json()) {
            let wasRec = transport.recording
            transport = t
            if wasRec && !t.recording {
                refreshSnapshot()
            }
        }

        if let m: MeterSnapshot = fetchJSON(au_meter_poll_json()) {
            meters = m
            // Smooth peak hold decay (-18 dB/sec)
            let decay: Float = 0.6
            masterPeakHoldL = max(m.master.peakL, masterPeakHoldL - decay)
            masterPeakHoldR = max(m.master.peakR, masterPeakHoldR - decay)
            if m.master.clipped { masterClipped = true }
        }

        // Read live master scope samples for real-time FFT + Phase Correlation
        if transport.playing || transport.monitoring || transport.recording {
            var bufL = [Float](repeating: 0, count: 1024)
            var bufR = [Float](repeating: 0, count: 1024)
            let got = bufL.withUnsafeMutableBufferPointer { pL in
                bufR.withUnsafeMutableBufferPointer { pR in
                    Int(au_meter_read_scope_samples(pL.baseAddress, pR.baseAddress, 1024))
                }
            }
            if got > 64 {
                scopeLeft = Array(bufL.prefix(got))
                scopeRight = Array(bufR.prefix(got))
                computeLiveFftAndPhase(left: scopeLeft, right: scopeRight)
            }
        } else {
            // Smoothly decay spectrum bars to floor when stopped
            for i in liveSpectrumDb.indices {
                liveSpectrumDb[i] = max(-96, liveSpectrumDb[i] - 3.5)
            }
        }
    }

    private func computeLiveFftAndPhase(left: [Float], right: [Float]) {
        let n = min(left.count, right.count)
        guard n >= 256 else { return }

        // Stereo phase correlation: sum(L*R) / sqrt(sum(L^2) * sum(R^2))
        var dot: Float = 0, sqL: Float = 0, sqR: Float = 0
        vDSP_dotpr(left, 1, right, 1, &dot, vDSP_Length(n))
        vDSP_dotpr(left, 1, left, 1, &sqL, vDSP_Length(n))
        vDSP_dotpr(right, 1, right, 1, &sqR, vDSP_Length(n))
        let denom = sqrt(max(1e-12, sqL * sqR))
        stereoCorrelation = max(-1, min(1, dot / denom))

        // Fast 512-point vDSP FFT for live RTA spectrum bars
        let fftN = 512
        let log2n = vDSP_Length(9)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return }
        defer { vDSP_destroy_fftsetup(setup) }

        var mono = [Float](repeating: 0, count: fftN)
        for i in 0..<min(fftN, n) {
            let win = 0.5 * (1.0 - cos(2.0 * Float.pi * Float(i) / Float(fftN - 1)))
            mono[i] = 0.5 * (left[i] + right[i]) * win
        }

        var realp = [Float](repeating: 0, count: fftN / 2)
        var imagp = [Float](repeating: 0, count: fftN / 2)
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                mono.withUnsafeBytes { raw in
                    let typed = raw.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(typed.baseAddress!, 2, &split, 1, vDSP_Length(fftN / 2))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                var mags = [Float](repeating: 0, count: fftN / 2)
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(fftN / 2))

                let bars = 128
                var out = [Float](repeating: -96, count: bars)
                let scale = 1.0 / Float(fftN * fftN)
                for b in 0..<bars {
                    // Logarithmic bin mapping across 1..255
                    let frac = Float(b) / Float(bars - 1)
                    let bin = Int(pow(Float(fftN / 2 - 1), frac))
                    let clamped = max(1, min(fftN / 2 - 1, bin))
                    let p = max(1e-12, mags[clamped] * scale)
                    let db = max(-96, min(0, 10.0 * log10(p) + 12.0))
                    out[b] = max(db, liveSpectrumDb[b] - 2.5)
                }
                liveSpectrumDb = out
            }
        }
    }

    // MARK: - JSON Helpers

    private func fetchJSON<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?) -> T? {
        guard let ptr else { return nil }
        defer { au_engine_free_string(ptr) }
        let data = Data(bytes: ptr, count: strlen(ptr))
        return try? decoder.decode(T.self, from: data)
    }

    private func fetchString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "" }
        defer { au_engine_free_string(ptr) }
        return String(cString: ptr)
    }

    func reloadCatalogs() {
        effects = fetchJSON(au_effects_list_json()) ?? []
        exportFormats = fetchJSON(au_export_formats_json()) ?? []
        devices = fetchJSON(au_devices_list_json()) ?? AudioDevicesResponse(hosts: [], outputs: [], inputs: [])
        deviceConfig = fetchJSON(au_devices_get_config_json()) ?? AudioDeviceConfig()
    }

    func refreshSnapshot(invalidateWaveforms: Bool = false) {
        if let snap: ProjectSnapshot = fetchJSON(au_state_snapshot_json()) {
            snapshot = snap
            if selectedTrackId == nil || !snap.tracks.contains(where: { $0.id == selectedTrackId }) {
                selectedTrackId = snap.tracks.first(where: { $0.isWave })?.id
            }
            if let stId = selectedTrackId,
               let tr = snap.tracks.first(where: { $0.id == stId }),
               (selectedClipId == nil || !(tr.clips ?? []).contains(where: { $0.id == selectedClipId })) {
                selectedClipId = tr.clips?.first?.id
            }
        }
        if invalidateWaveforms {
            peakCache.removeAll()
            specCache.removeAll()
            waveformCacheGeneration += 1
        }
    }

    private func reportLastErrorIf(_ ok: Bool, successMsg: String? = nil) {
        if ok {
            errorMessage = nil
            if let s = successMsg { statusMessage = s }
        } else {
            let err = String(cString: au_engine_last_error())
            errorMessage = err.isEmpty ? "Operation failed" : err
        }
    }

    // MARK: - Starter Multitrack Demo Session (Real AU3 Audio!)

    func createStarterSession() {
        _ = au_project_new(48000.0)
        _ = au_project_set_tempo(120.0)

        // Track 1: Warm Pad Chord Tone (stereo, with fade-in + volume envelope + Reverb rack slot!)
        let t1 = au_track_add_wave("Warm Pad", 2, 48000.0)
        _ = au_track_set_color(t1, 0)
        selectOnlyWaveTrack(t1)
        _ = au_effect_apply("builtin:Tone", 0.0, 8.0, -1, -1, "{\"Frequency\":220.0,\"Amplitude\":0.38}")
        _ = au_rtfx_add(t1, "builtin:Reverb")

        // Track 2: Harmonic Sweep Chirp (stereo, split into 2 clips with smooth crossfade!)
        let t2 = au_track_add_wave("Synth Lead", 2, 48000.0)
        _ = au_track_set_color(t2, 1)
        selectOnlyWaveTrack(t2)
        _ = au_effect_apply("builtin:Chirp", 1.0, 7.0, -1, -1, "{\"StartFreq\":330.0,\"EndFreq\":660.0,\"StartAmp\":0.32,\"EndAmp\":0.28}")
        _ = au_clip_split_at(t2, 4.0)
        _ = au_track_set_pan(t2, -0.25)

        // Track 3: Percussion / Texture Bed (stereo pink/white noise shaped with fades & pan)
        let t3 = au_track_add_wave("Texture Bed", 2, 48000.0)
        _ = au_track_set_color(t3, 2)
        selectOnlyWaveTrack(t3)
        _ = au_effect_apply("builtin:Noise", 0.5, 7.5, -1, -1, "{\"Type\":1,\"Amplitude\":0.16}")
        _ = au_track_set_gain_db(t3, -6.0)
        _ = au_track_set_pan(t3, 0.25)

        // Track 4: Markers / Labels track
        let lbl = au_track_add_label("Session Markers")
        _ = au_label_add(lbl, 0.0, 0.0, "Intro")
        _ = au_label_add(lbl, 2.0, 6.0, "Main Theme")
        _ = au_label_add(lbl, 6.0, 8.0, "Outro")

        // Add Master Bus Limiter in Real-Time Effects Rack!
        _ = au_rtfx_add(-1, "builtin:Limiter")

        refreshSnapshot(invalidateWaveforms: true)

        // Apply studio fades & automation curve on Track 1 clip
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
        statusMessage = "Multitrack Demo Session Ready — Press Space to Play or Drag Audio Files In"
    }

    // MARK: - Workspace Presets

    func applyWorkspace(_ preset: WorkspacePreset) {
        workspacePreset = preset
        switch preset {
        case .multitrack:
            editorMode = .multitrack
            showSidebar = true
            showBottomDock = true
            activeBottomTab = .mixer
            showSpectralDisplay = false
        case .waveform:
            editorMode = .waveform
            showSidebar = true
            activeSidebarTab = .effects
            showBottomDock = true
            activeBottomTab = .analysis
            showSpectralDisplay = true
        case .mastering:
            editorMode = .multitrack
            showSidebar = true
            activeSidebarTab = .effects
            rackTargetMaster = true
            showBottomDock = true
            activeBottomTab = .analysis
            showSpectralDisplay = true
        case .podcast:
            editorMode = .multitrack
            showSidebar = true
            activeSidebarTab = .markers
            showBottomDock = true
            activeBottomTab = .mixer
            showSpectralDisplay = false
        }
    }

    // MARK: - Snap & Selection

    func snappedTime(_ raw: Double) -> Double {
        let clamped = max(0.0, raw)
        guard snapEnabled else { return clamped }
        let bpm = max(20.0, snapshot.tempo)
        let stepSec = (60.0 / bpm) * snapDivisionBeats
        guard stepSec > 1e-4 else { return clamped }
        return (clamped / stepSec).rounded() * stepSec
    }

    func setSelection(t0: Double, t1: Double, f0: Double = -1, f1: Double = -1) {
        _ = au_selection_set(t0, t1, f0, f1)
        snapshot.selection = SelectionModel(t0: min(t0, t1), t1: max(t0, t1), f0: f0, f1: f1)
    }

    func selectOnlyWaveTrack(_ id: Int64) {
        for tr in snapshot.tracks where tr.isWave {
            _ = au_track_set_selected(tr.id, tr.id == id)
        }
        selectedTrackId = id
        for i in snapshot.tracks.indices {
            if snapshot.tracks[i].isWave {
                snapshot.tracks[i].selected = (snapshot.tracks[i].id == id)
            }
        }
    }

    // MARK: - Transport Controls

    func togglePlayPause() {
        if transport.playing {
            _ = au_transport_pause(!transport.paused)
        } else if transport.recording {
            stopTransport()
        } else {
            let sel = snapshot.selection
            let start = sel.hasTimeRange ? sel.t0 : transport.playhead
            let end = sel.hasTimeRange ? sel.t1 : 0.0
            let ok = au_transport_play(start, end, loopEnabled)
            reportLastErrorIf(ok, successMsg: "Playing")
        }
    }

    func stopTransport() {
        _ = au_transport_stop()
        statusMessage = "Stopped"
        refreshSnapshot()
    }

    func seek(to seconds: Double) {
        let clamped = max(0.0, seconds)
        transport.playhead = clamped
        _ = au_transport_seek(clamped)
    }

    func toggleRecord() {
        if transport.recording {
            stopTransport()
            refreshSnapshot(invalidateWaveforms: true)
        } else {
            let ok = au_transport_record(transport.playhead, recordOverdub, recordNewTrack, 2)
            reportLastErrorIf(ok, successMsg: "Recording…")
            refreshSnapshot()
        }
    }

    func toggleMonitoring() {
        if transport.monitoring {
            _ = au_transport_stop_monitoring()
        } else {
            _ = au_transport_start_monitoring()
        }
    }

    func setPlaybackSpeed(_ speed: Double) {
        _ = au_transport_set_speed(speed)
        transport.speed = speed
    }

    // MARK: - Project & File Operations

    func newProject(sampleRate: Double = 48000.0) {
        let ok = au_project_new(sampleRate)
        reportLastErrorIf(ok, successMsg: "Created New Project (\(Int(sampleRate)) Hz)")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func openProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Audacity Project"
        panel.allowedContentTypes = [UTType(filenameExtension: "aup3") ?? .data, UTType(filenameExtension: "aup4") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let ok = url.path.withCString { au_project_open($0) }
            reportLastErrorIf(ok, successMsg: "Opened \(url.lastPathComponent)")
            refreshSnapshot(invalidateWaveforms: true)
        }
    }

    func saveProject(saveAs: Bool = false) {
        if !saveAs && !snapshot.path.isEmpty {
            let ok = au_project_save()
            reportLastErrorIf(ok, successMsg: "Saved project")
            refreshSnapshot()
            return
        }
        let panel = NSSavePanel()
        panel.title = "Save Audacity Project"
        panel.nameFieldStringValue = "Session.aup3"
        panel.allowedContentTypes = [UTType(filenameExtension: "aup3") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            let ok = url.path.withCString { au_project_save_as($0) }
            reportLastErrorIf(ok, successMsg: "Saved \(url.lastPathComponent)")
            refreshSnapshot()
        }
    }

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

    func importAudioURL(_ url: URL, targetTrackId: Int64 = -1, insertTime: Double = 0.0) {
        if !mediaPool.contains(where: { $0.url == url }) {
            mediaPool.append(MediaPoolItem(url: url))
        }
        let ok = url.path.withCString { au_import_file($0, targetTrackId, insertTime) }
        reportLastErrorIf(ok, successMsg: "Imported \(url.lastPathComponent)")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func importLabelsPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Labels (.txt / .srt / .vtt)"
        panel.allowedContentTypes = [.plainText, .data]
        if panel.runModal() == .OK, let url = panel.url {
            let ok = url.path.withCString { au_import_labels($0) }
            reportLastErrorIf(ok, successMsg: "Imported labels from \(url.lastPathComponent)")
            refreshSnapshot()
        }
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
        if id >= 0 {
            selectedTrackId = id
            statusMessage = "Added \(name)"
        }
        refreshSnapshot()
    }

    func addLabelTrack() {
        let id = "Markers".withCString { au_track_add_label($0) }
        if id >= 0 { statusMessage = "Added Marker Track" }
        refreshSnapshot()
    }

    func deleteTrack(_ id: Int64) {
        _ = au_track_delete(id)
        refreshSnapshot()
    }

    func duplicateTrack(_ id: Int64) {
        _ = au_track_duplicate(id)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func renameTrack(_ id: Int64, name: String) {
        _ = name.withCString { au_track_rename(id, $0) }
        refreshSnapshot()
    }

    func setTrackColor(_ id: Int64, colorIndex: Int) {
        _ = au_track_set_color(id, Int32(colorIndex))
        refreshSnapshot()
    }

    func setTrackGainDb(_ id: Int64, gainDb: Float) {
        _ = au_track_set_gain_db(id, gainDb)
        if let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) {
            snapshot.tracks[idx].gainDb = gainDb
        }
    }

    func setTrackPan(_ id: Int64, pan: Float) {
        _ = au_track_set_pan(id, pan)
        if let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) {
            snapshot.tracks[idx].pan = pan
        }
    }

    func toggleMute(_ id: Int64) {
        guard let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) else { return }
        let next = !(snapshot.tracks[idx].mute ?? false)
        _ = au_track_set_mute(id, next)
        snapshot.tracks[idx].mute = next
    }

    func toggleSolo(_ id: Int64) {
        guard let idx = snapshot.tracks.firstIndex(where: { $0.id == id }) else { return }
        let next = !(snapshot.tracks[idx].solo ?? false)
        _ = au_track_set_solo(id, next)
        snapshot.tracks[idx].solo = next
    }

    func setMasterGainDb(_ db: Float) {
        _ = au_master_set_gain_db(db)
        snapshot.masterGainDb = db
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
    }

    // MARK: - Clip & Multitrack Tool Actions

    func moveClip(trackId: Int64, clipId: Int64, newStart: Double, destTrackId: Int64? = nil) {
        let ok = au_clip_move(trackId, clipId, max(0, newStart), destTrackId ?? trackId)
        reportLastErrorIf(ok)
        refreshSnapshot()
    }

    func trimClipLeft(trackId: Int64, clipId: Int64, newStart: Double) {
        _ = au_clip_trim_left(trackId, clipId, newStart)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func trimClipRight(trackId: Int64, clipId: Int64, newEnd: Double) {
        _ = au_clip_trim_right(trackId, clipId, newEnd)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func slipClip(trackId: Int64, clipId: Int64, deltaSeconds: Double) {
        _ = au_clip_slip(trackId, clipId, deltaSeconds)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func razorSplit(trackId: Int64, at time: Double) {
        let ok = au_clip_split_at(trackId, time)
        reportLastErrorIf(ok, successMsg: String(format: "Razor split at %.2fs", time))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func razorSplitAll(at time: Double) {
        let ok = au_clip_split_all_tracks_at(time)
        reportLastErrorIf(ok, successMsg: String(format: "Razor split all tracks at %.2fs", time))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func joinClips(trackId: Int64) {
        let sel = snapshot.selection
        let ok = au_clip_join(trackId, sel.hasTimeRange ? sel.t0 : 0, sel.hasTimeRange ? sel.t1 : 0)
        reportLastErrorIf(ok, successMsg: "Joined clips")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func deleteClip(trackId: Int64, clipId: Int64, ripple: Bool) {
        _ = au_clip_delete(trackId, clipId, ripple)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func duplicateClip(trackId: Int64, clipId: Int64) {
        _ = au_clip_duplicate(trackId, clipId, -1)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setClipStretch(trackId: Int64, clipId: Int64, ratio: Double) {
        _ = au_clip_set_stretch_ratio(trackId, clipId, ratio)
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setClipPitch(trackId: Int64, clipId: Int64, cents: Int) {
        _ = au_clip_set_pitch_cents(trackId, clipId, Int32(cents))
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setClipGainDb(trackId: Int64, clipId: Int64, db: Float) {
        _ = au_clip_set_gain_db(trackId, clipId, db)
        refreshSnapshot()
    }

    func applyClipFadeIn(trackId: Int64, clipId: Int64, duration: Double, curve: Int = 1) {
        _ = au_clip_apply_fade_in(trackId, clipId, duration, Int32(curve))
        refreshSnapshot()
    }

    func applyClipFadeOut(trackId: Int64, clipId: Int64, duration: Double, curve: Int = 1) {
        _ = au_clip_apply_fade_out(trackId, clipId, duration, Int32(curve))
        refreshSnapshot()
    }

    func crossfadeSelection(equalPower: Bool = true) {
        guard let tid = selectedTrackId else { return }
        let sel = snapshot.selection
        let ok: Bool
        if sel.hasTimeRange {
            ok = au_clip_crossfade(tid, sel.t0, sel.t1, equalPower)
        } else {
            // Auto-crossfade around playhead (+/- 0.25s)
            ok = au_clip_crossfade(tid, max(0, transport.playhead - 0.25), transport.playhead + 0.25, equalPower)
        }
        reportLastErrorIf(ok, successMsg: equalPower ? "Applied Equal-Power Crossfade" : "Applied Linear Crossfade")
        refreshSnapshot(invalidateWaveforms: true)
    }

    // MARK: - Range Editing & Automation & Markers & History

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
        reportLastErrorIf(au_edit_paste(transport.playhead), successMsg: "Pasted audio")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func deleteSelection(ripple: Bool) {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_delete(sel.t0, sel.t1, ripple), successMsg: ripple ? "Ripple Deleted" : "Split Deleted")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func silenceSelection() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_silence(sel.t0, sel.t1), successMsg: "Silenced selection")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func trimToSelection() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else { return }
        reportLastErrorIf(au_edit_trim_to_selection(sel.t0, sel.t1), successMsg: "Trimmed to selection")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func setEnvelopePoint(trackId: Int64, clipId: Int64, time: Double, gain: Double) {
        _ = au_envelope_set_point(trackId, clipId, time, gain)
        refreshSnapshot()
    }

    func removeEnvelopePoint(trackId: Int64, clipId: Int64, index: Int) {
        _ = au_envelope_remove_point(trackId, clipId, Int32(index))
        refreshSnapshot()
    }

    func clearEnvelope(trackId: Int64, clipId: Int64) {
        _ = au_envelope_clear(trackId, clipId)
        refreshSnapshot()
    }

    func addMarker(title: String = "Marker") {
        let sel = snapshot.selection
        let t0 = sel.hasTimeRange ? sel.t0 : transport.playhead
        let t1 = sel.hasTimeRange ? sel.t1 : transport.playhead
        let lblTrackId = snapshot.tracks.first(where: { $0.isLabel })?.id ?? -1
        let id = title.withCString { au_label_add(lblTrackId, t0, t1, $0) }
        reportLastErrorIf(id >= 0, successMsg: "Added marker '\(title)'")
        refreshSnapshot()
    }

    func updateMarker(trackId: Int64, labelId: Int64, t0: Double, t1: Double, title: String) {
        _ = title.withCString { au_label_update(trackId, labelId, t0, t1, $0) }
        refreshSnapshot()
    }

    func deleteMarker(trackId: Int64, labelId: Int64) {
        _ = au_label_delete(trackId, labelId)
        refreshSnapshot()
    }

    func undo() {
        reportLastErrorIf(au_history_undo(), successMsg: "Undo")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func redo() {
        reportLastErrorIf(au_history_redo(), successMsg: "Redo")
        refreshSnapshot(invalidateWaveforms: true)
    }

    func jumpToHistory(_ index: Int) {
        _ = au_history_jump_to(Int32(index))
        refreshSnapshot(invalidateWaveforms: true)
    }

    // MARK: - Effects, Realtime Effects Rack, Noise Reduction & Nyquist

    func openEffectEditor(_ pluginId: String, trackId: Int64? = nil, slotIndex: Int? = nil) {
        activeEffectSheet = ActiveEffectSheet(pluginId: pluginId, trackId: trackId, slotIndex: slotIndex)
    }

    func applyEffect(pluginId: String, paramsJson: String? = nil) -> Bool {
        let sel = snapshot.selection
        let t0 = sel.hasTimeRange ? sel.t0 : 0.0
        let t1 = sel.hasTimeRange ? sel.t1 : 0.0
        let f0 = sel.hasSpectralRange ? sel.f0 : -1.0
        let f1 = sel.hasSpectralRange ? sel.f1 : -1.0
        let ok = pluginId.withCString { pid in
            if let pj = paramsJson {
                return pj.withCString { au_effect_apply(pid, t0, t1, f0, f1, $0) }
            }
            return au_effect_apply(pid, t0, t1, f0, f1, nil)
        }
        if ok {
            lastAppliedEffectId = pluginId
            let ename = effects.first(where: { $0.id == pluginId })?.name ?? pluginId
            statusMessage = "Applied \(ename)"
        } else {
            reportLastErrorIf(false)
        }
        refreshSnapshot(invalidateWaveforms: true)
        return ok
    }

    func repeatLastEffect() {
        guard let last = lastAppliedEffectId else { return }
        _ = applyEffect(pluginId: last)
    }

    func captureNoisePrint() {
        let sel = snapshot.selection
        guard sel.hasTimeRange else {
            errorMessage = "Select a noise-only region on the timeline first to capture Noise Print"
            return
        }
        let ok = au_noise_reduction_capture_profile(sel.t0, sel.t1)
        reportLastErrorIf(ok, successMsg: "Captured Noise Print (\(String(format: "%.2fs", sel.duration)))")
        refreshSnapshot()
    }

    func addRealtimeEffect(trackId: Int64, pluginId: String) {
        let slot = pluginId.withCString { au_rtfx_add(trackId, $0) }
        reportLastErrorIf(slot >= 0, successMsg: "Added FX to \(trackId < 0 ? "Master Bus" : "Track")")
        refreshSnapshot()
    }

    func removeRealtimeEffect(trackId: Int64, slotIndex: Int) {
        _ = au_rtfx_remove(trackId, Int32(slotIndex))
        refreshSnapshot()
    }

    func moveRealtimeEffect(trackId: Int64, from: Int, to: Int) {
        _ = au_rtfx_move(trackId, Int32(from), Int32(to))
        refreshSnapshot()
    }

    func toggleRealtimeSlotActive(trackId: Int64, slotIndex: Int, active: Bool) {
        _ = au_rtfx_set_slot_active(trackId, Int32(slotIndex), active)
        refreshSnapshot()
    }

    func toggleRealtimeRackActive(trackId: Int64, active: Bool) {
        _ = au_rtfx_set_rack_active(trackId, active)
        refreshSnapshot()
    }

    func getEffectParams(pluginId: String, trackId: Int64? = nil, slotIndex: Int? = nil) -> EffectParamsResponse {
        if let tid = trackId, let si = slotIndex {
            return fetchJSON(au_rtfx_get_params_json(tid, Int32(si))) ?? EffectParamsResponse()
        }
        return pluginId.withCString { fetchJSON(au_effect_get_params_json($0)) } ?? EffectParamsResponse()
    }

    func setEffectParams(pluginId: String, paramsJson: String, trackId: Int64? = nil, slotIndex: Int? = nil) {
        if let tid = trackId, let si = slotIndex {
            _ = paramsJson.withCString { au_rtfx_set_params_json(tid, Int32(si), $0) }
        } else {
            _ = pluginId.withCString { pid in
                paramsJson.withCString { au_effect_set_params_json(pid, $0) }
            }
        }
    }

    func loadEffectPreset(pluginId: String, preset: String) {
        _ = pluginId.withCString { pid in
            preset.withCString { au_effect_load_preset(pid, $0) }
        }
    }

    func saveEffectPreset(pluginId: String, preset: String) {
        _ = pluginId.withCString { pid in
            preset.withCString { au_effect_save_preset(pid, $0) }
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

    // MARK: - High-Speed Waveform & Spectrogram Buffers for Metal GPU

    func fetchWaveformPeaks(trackId: Int64, clip: ClipModel, channel: Int, columns: Int) -> [Float] {
        let cols = max(16, min(2048, columns))
        let key = "\(trackId)_\(clip.id)_\(clip.version)_\(channel)_\(cols)_\(Int(clip.start * 100))_\(Int(clip.end * 100))"
        if let cached = peakCache[key] { return cached }

        var buf = [Float](repeating: 0, count: cols * 3)
        let ok = buf.withUnsafeMutableBufferPointer { ptr in
            au_waveform_get_peaks(trackId, clip.id, Int32(channel), clip.start, clip.end, Int32(cols), ptr.baseAddress)
        }
        if ok {
            if peakCache.count > 256 { peakCache.removeAll() }
            peakCache[key] = buf
        }
        return buf
    }

    func fetchSpectrogramMatrix(trackId: Int64, clip: ClipModel?, t0: Double, t1: Double, width: Int, height: Int) -> [Float] {
        let w = max(32, min(1024, width))
        let h = max(32, min(512, height))
        let cid = clip?.id ?? -1
        let ver = clip?.version ?? Int64(waveformCacheGeneration)
        let key = "sp_\(trackId)_\(cid)_\(ver)_\(w)x\(h)_\(spectrogramFftSize)_\(spectrogramScaleMode)_\(Int(t0 * 100))_\(Int(t1 * 100))"
        if let cached = specCache[key] { return cached }

        var buf = [Float](repeating: 0, count: w * h)
        let ok = buf.withUnsafeMutableBufferPointer { ptr in
            au_spectrogram_compute(
                trackId, cid, 0, t0, t1,
                Int32(w), Int32(h),
                Int32(spectrogramFftSize), 3, Int32(spectrogramScaleMode),
                20.0, Float(snapshot.sampleRate * 0.5),
                -96.0, 0.0, ptr.baseAddress
            )
        }
        if ok {
            if specCache.count > 64 { specCache.removeAll() }
            specCache[key] = buf
        }
        return buf
    }

    // MARK: - Active Selected Track / Clip Helpers

    var selectedTrack: TrackModel? {
        guard let id = selectedTrackId else { return snapshot.tracks.first(where: { $0.isWave }) }
        return snapshot.tracks.first(where: { $0.id == id })
    }

    var selectedClip: ClipModel? {
        guard let tr = selectedTrack, let clips = tr.clips else { return nil }
        if let cid = selectedClipId, let found = clips.first(where: { $0.id == cid }) {
            return found
        }
        return clips.first
    }

    var totalTimelineDuration: Double {
        max(16.0, snapshot.duration + 6.0)
    }
}
