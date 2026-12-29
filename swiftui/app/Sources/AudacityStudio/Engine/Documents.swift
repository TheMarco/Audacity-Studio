import SwiftUI
import CAudacityEngine
import AVFoundation

/// The project's undo stack, transport and time selection live in AU3. Store
/// only the view state and a short tab label for each inactive document.
struct DocumentViewState {
    var title, alias: String
    var dirty: Bool
    var mode: EditorMode
    var focus, clip: Int64?
    var also: Set<ClipAddress>
    var channel: WaveChannel
    var ranges: [Range<Double>]
    var waveStart, waveEnd: Double
    var spectral: Bool
    var scale, scroll: CGFloat
    var lastEdit: StudioStore.LastEdit?
    var media: [MediaPoolItem]
    var armed, envelopes, spectra: Set<Int64>
    var inputs: [InputAssignment]
    var grid: SnapDivision
    var anchor: Double?
    var groupsSuspended, master: Bool
    var rackSlot: Int?

    @MainActor init(_ store: StudioStore) {
        title = store.documentName
        alias = store.documentAlias
        dirty = store.snapshot.dirty
        mode = store.editorMode
        focus = store.selectedTrackId
        clip = store.selectedClipId
        also = store.additionalClips
        channel = store.editingChannel
        ranges = store.collectedRanges
        waveStart = store.waveformViewStartFrac
        waveEnd = store.waveformViewEndFrac
        spectral = store.showSpectralDisplay
        scale = store.pixelsPerSecond
        scroll = store.multitrackScrollOffset
        lastEdit = store.lastEffect
        media = store.mediaPool
        armed = store.armedTrackIds
        inputs = store.recordInputs
        envelopes = store.expandedAutomationTracks
        spectra = store.expandedSpectralTracks
        grid = store.snapDivision
        anchor = store.selectionAnchor
        groupsSuspended = store.suspendGroups
        master = store.rackTargetMaster
        rackSlot = store.selectedRackSlotIndex
    }

    @MainActor func restore(_ store: StudioStore) {
        store.documentAlias = alias
        store.switchEditorMode(mode)
        store.selectedTrackId = focus
        store.selectedClipId = clip
        store.additionalClips = also
        store.editingChannel = channel
        store.collectedRanges = ranges
        store.waveformViewStartFrac = waveStart
        store.waveformViewEndFrac = waveEnd
        store.showSpectralDisplay = spectral
        store.pixelsPerSecond = scale
        store.requestScroll(toX: scroll)
        store.lastEffect = lastEdit
        store.mediaPool = media
        store.armedTrackIds = armed
        store.recordInputs = inputs
        store.expandedAutomationTracks = envelopes
        store.expandedSpectralTracks = spectra
        store.snapDivision = grid
        store.selectionAnchor = anchor
        store.suspendGroups = groupsSuspended
        store.rackTargetMaster = master
        store.selectedRackSlotIndex = rackSlot
    }
}

@MainActor extension StudioStore {
    var documentName: String {
        if !snapshot.path.isEmpty { return snapshot.projectName }
        if !documentAlias.isEmpty { return documentAlias }
        if snapshot.tracks.count == 1, let track = snapshot.tracks.first, !track.name.isEmpty { return track.name }
        return snapshot.projectName
    }

    @discardableResult
    func newDocument(rate: Double = 48000, title: String = "", mode: EditorMode = .multitrack) -> Bool {
        guard !telemetry.hasRecordingTake, refreshSnapshot() else { return false }
        let old = au_document_current()
        let previous = DocumentViewState(self)
        let id = au_document_new(rate)
        guard id > 0 else { reportLastErrorIf(false); return false }
        inactiveDocuments[old] = previous
        if documentOrder.isEmpty { documentOrder = [old] }
        documentOrder.append(id)
        currentDocument = id
        resetWorkspaceUIState()
        documentAlias = title
        switchEditorMode(mode)
        refreshSnapshot(invalidateWaveforms: true)
        return true
    }

    @discardableResult
    func activateDocument(_ id: Int64, discard: Bool = false) -> Bool {
        guard !telemetry.hasRecordingTake, let next = inactiveDocuments[id], refreshSnapshot() else { return false }
        let old = currentDocument
        let previous = DocumentViewState(self)
        guard au_document_activate(id, discard) else { reportLastErrorIf(false); return false }
        if discard { documentOrder.removeAll { $0 == old } }
        else { inactiveDocuments[old] = previous }
        inactiveDocuments.removeValue(forKey: id)
        currentDocument = id
        resetWorkspaceUIState()
        next.restore(self)
        refreshSnapshot(invalidateWaveforms: true, restoringDocument: true)
        statusMessage = documentName
        return true
    }

    func closeDocument() {
        guard documentOrder.count > 1, !telemetry.hasRecordingTake,
              let index = documentOrder.firstIndex(of: currentDocument),
              confirmDiscardUnsavedChangesIfNeeded(actionName: "closing this tab") else { return }
        activateDocument(documentOrder[index > 0 ? index - 1 : 1], discard: true)
    }

    func confirmAllDocuments(actionName: String) -> Bool {
        guard confirmDiscardUnsavedChangesIfNeeded(actionName: actionName) else { return false }
        // Defer destruction until the last confirmation. Cancel at any point
        // leaves even a previously declined document open.
        let first = currentDocument
        for id in documentOrder where id != first && inactiveDocuments[id]?.dirty == true {
            guard activateDocument(id), confirmDiscardUnsavedChangesIfNeeded(actionName: actionName) else { return false }
        }
        return true
    }

    func openWaveforms() {
        let panel = NSOpenPanel()
        panel.title = "Open Each File in a New Tab"
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for file in panel.urls {
                guard openInTab(file) else { break }
            }
        }
    }

    func pasteToNew() {
        var info = AUClipboardInfo()
        guard au_clipboard_info(&info), info.tracks > 0 else {
            errorMessage = "Copy an audio selection first."
            return
        }
        _ = withNewDocument(title: "Pasted Audio", rate: info.rate,
                            mode: info.tracks > 1 ? .multitrack : .waveform) { au_edit_paste(0) }
    }

    func withNewDocument(title: String, rate: Double = 48000, mode: EditorMode = .multitrack,
                         load: () -> Bool) -> Bool {
        let original = au_document_current()
        guard newDocument(rate: rate, title: title, mode: mode) else { return false }
        guard load() else {
            let error = String(cString: au_engine_last_error())
            activateDocument(original, discard: true)
            errorMessage = error.isEmpty ? "Couldn’t open \(title)." : error
            return false
        }
        refreshSnapshot(invalidateWaveforms: true)
        fitSessionToViewport()
        return true
    }
}

struct DocumentShelf {
    struct Entry: Codable, Identifiable {
        let id: UUID
        let name: String
        let date: Date
        let template: Bool
        let tracks: Int
        let audio: String
        let input: String
        let effects: [String: String]
        let duration: Double
        var summary: String {
            "\(tracks) tracks · " + (template ? audio : String(format: "%.2f s", duration))
        }
    }

    var folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AudacityStudio/Versions", isDirectory: true)

    func url(_ entry: Entry) -> URL {
        folder.appendingPathComponent(entry.id.uuidString).appendingPathExtension("aup3")
    }

    func entries() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date > $1.date }
    }

    func remove(_ entry: Entry) throws {
        let file = url(entry)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        try FileManager.default.removeItem(at: file.deletingPathExtension().appendingPathExtension("json"))
    }

    @MainActor func save(_ store: StudioStore, name: String, template: Bool, intro: Int64?) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !store.telemetry.hasRecordingTake else { throw CocoaError(.fileWriteInvalidFileName) }
        let tracks = store.snapshot.tracks
        let keep = template ? tracks.first { $0.isWave && $0.id == intro } : nil
        let slots = tracks.flatMap { $0.rack?.slots ?? [] } + store.snapshot.masterRack.slots
        let entry = Entry(id: UUID(), name: title, date: Date(), template: template, tracks: tracks.count,
                          audio: keep.map { "Includes \($0.name)" } ?? "No audio",
                          input: store.deviceConfig.recordingDevice,
                          effects: Dictionary(slots.map { ($0.pluginId, $0.name) }, uniquingKeysWith: { a,_ in a }),
                          duration: store.snapshot.duration)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = url(entry)
        guard au_document_snapshot(file.path, !template, keep?.id ?? -1) else {
            throw NSError(domain: "Studio", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: au_engine_last_error())])
        }
        do {
            try JSONEncoder().encode(entry).write(to: file.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}
