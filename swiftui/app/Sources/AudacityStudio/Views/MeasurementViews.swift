import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SelectionStatisticsView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var processed = false
    @State private var analysis: AudioMeasurement?
    @State private var start = 0.0
    @State private var error = ""

    private func measure() {
        analysis = nil
        let selection = store.snapshot.selection
        guard let track = store.selectedTrack, let clips = track.clips, !clips.isEmpty else {
            error = "Choose a track containing audio."; return
        }
        start = selection.hasTimeRange ? selection.t0 : clips.map(\.start).min() ?? 0
        let end = selection.hasTimeRange ? selection.t1 : clips.map(\.end).max() ?? start
        guard end > start else { error = "Select some audio."; return }
        do {
            analysis = try store.measureSelection(track: track, range: start..<end, processed: processed)
            error = ""
        } catch { self.error = error.localizedDescription }
    }

    private func locate(_ sample: Int, rate: Int) {
        store.centerOnSample((round(start * Double(rate)) + Double(sample)) / Double(rate))
        dismiss()
    }
    private func positionButton(_ value: Double, _ index: Int, rate: Int) -> some View {
        Button { locate(index, rate: rate) } label: {
            VStack(alignment: .trailing) {
                Text(String(format: "%+.6f", value))
                Text("at \(index)").font(.caption)
            }
        }.buttonStyle(.plain).foregroundStyle(StudioTheme.auditionCyan).help("Jump to sample \(index) in this range")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Selection Statistics").font(.title2.bold())
            Text(store.selectedTrack?.name ?? "").lineLimit(1)
            Picker("Measurement", selection: $processed) {
                Text("Raw track").tag(false)
                Text("After track and master FX").tag(true)
            }.pickerStyle(.segmented).onChange(of: processed) { _, _ in measure() }
            if let m = analysis {
                Text("\(m.frames) samples · \(m.rate) Hz · \(String(format: "%.6f", start)) s start").monospacedDigit()
                Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 12) {
                    GridRow {
                        Text("Channel"); Text("Minimum"); Text("Maximum"); Text("Peak"); Text("RMS"); Text("DC"); Text("Clipped")
                    }.font(.caption.bold()).foregroundStyle(.secondary)
                    ForEach(m.stats.indices, id: \.self) { i in
                        let c = m.stats[i]
                        GridRow {
                            Text(m.channels == 1 ? "Mono" : (i == 0 ? "Left" : "Right"))
                            positionButton(c.minimum, c.minAt, rate: m.rate)
                            positionButton(c.maximum, c.maxAt, rate: m.rate)
                            positionButton(c.peak, c.peakAt, rate: m.rate)
                            Text(String(format: "%.6f", c.rms))
                            Text(String(format: "%+.6f", c.dc))
                            Text("\(c.clipped)")
                        }
                    }
                }.font(.system(.body, design: .monospaced))
                Text("Values are linear. Clipped counts samples at or above full scale. Click an extreme to jump to that sample. Positions start at zero within this range.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Copy Report") {
                    guard let analysis else { return }
                    let board = NSPasteboard.general
                    board.clearContents()
                    board.setString("Start (s)\t\(start)\t\(processed ? "Post FX" : "Raw")\n" + analysis.channelReport, forType: .string)
                }.disabled(analysis == nil)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 740).onAppear { measure() }
    }
}

struct MatchFilesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [LoudnessFile] = []
    @State private var target = -16.0
    @State private var ceiling = -1.0
    @State private var running = false
    @State private var stop = false
    @State private var notice = "Add files or choose a folder to measure the original audio."
    @State private var lastMatch = false

    private func add() {
        let pick = NSOpenPanel()
        pick.allowsMultipleSelection = true
        pick.canChooseDirectories = true
        pick.canChooseFiles = true
        guard pick.runModal() == .OK else { return }
        let input = pick.urls.flatMap { url -> [URL] in
            guard url.hasDirectoryPath else { return [url] }
            return ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .filter { ["wav","aif","aiff","flac","caf","mp3","ogg","opus","w64","au"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        for file in input where !rows.contains(where: { $0.source == file }) { rows.append(LoudnessFile(source: file)) }
        let count = rows.count == 1 ? "1 file" : "\(rows.count) files"
        notice = "\(count) · Outputs are new 24-bit WAVs. The source sample rate and channel count are preserved."
    }
    private func run(match: Bool, retry: Bool = false) {
        var folder: URL?
        if match {
            let picker = NSOpenPanel()
            picker.canChooseDirectories = true
            picker.canChooseFiles = false
            picker.canCreateDirectories = true
            picker.prompt = "Save Matched Copies"
            guard picker.runModal() == .OK, let url = picker.url else { return }
            folder = url
        }
        let targetValue = target, limit = ceiling
        lastMatch = match
        stop = false
        running = true
        Task { @MainActor in
            defer { running = false }
            for i in rows.indices where rows[i].copy == nil && (!retry || rows[i].error != nil) {
                if stop { break }
                let source = rows[i].source
                let out = folder.map { DeliveryPreset.unique(DeliveryPreset.clean(source.deletingPathExtension().lastPathComponent) + " - Matched.wav", in: $0) }
                notice = "\(i+1) of \(rows.count) · \(source.lastPathComponent)"
                rows[i].error = nil
                do {
                    let value = try await Task.detached(priority: .userInitiated) {
                        try AudioMeasurement.file(source, copy: out, target: targetValue, ceiling: limit)
                    }.value
                    rows[i].report = value
                    if value.written == true { rows[i].copy = out }
                } catch {
                    rows[i].error = error.localizedDescription
                }
            }
            notice = "\(rows.filter { $0.copy != nil }.count) copies saved · \(rows.filter { $0.error != nil }.count) failed · \(rows.filter { $0.report?.warning.isEmpty == false }.count) warnings"
        }
    }
    private func saveReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Loudness.csv"
        if panel.runModal() == .OK, let url = panel.url {
            do { try LoudnessFile.csv(rows, target: target, ceiling: ceiling).write(to: url, atomically: true, encoding: .utf8) }
            catch { notice = error.localizedDescription }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Match Loudness Across Files").font(.title2.bold())
            Text("Studio applies constant gain, then reopens each copy to verify LUFS and true peak. A peak limit can prevent a full match. Files under 400 ms or below the meter gate are skipped.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Add Files or Folder…") { add() }
                Button("Clear") { rows.removeAll(); notice = "" }
                Spacer()
                Group {
                    Stepper("Target \(target, specifier: "%.1f") LUFS", value: $target, in: -60 ... -5, step: 0.5)
                    Stepper("Limit \(ceiling, specifier: "%.1f") dBTP", value: $ceiling, in: -30 ... 0, step: 0.5)
                }.disabled(rows.contains { $0.copy != nil })
            }.disabled(running).monospacedDigit()
            List(rows) { row in
                HStack(alignment: .top) {
                    VStack(alignment: .leading) {
                        Text(row.source.lastPathComponent).lineLimit(1).help(row.source.path)
                        if let m = row.report { Text("\(m.format) · \(m.rate) Hz · \(m.channels) ch").font(.caption).foregroundStyle(.secondary) }
                    }.frame(width: 275, alignment: .leading)
                    if let m = row.report {
                        Text(m.signal ? String(format: "%.1f LUFS   %.2f dBTP", m.lufs, m.truePeak) : "Below gate").monospacedDigit()
                    }
                    Spacer()
                    Text(row.message).foregroundStyle(row.error != nil || row.report?.warning.isEmpty == false ? Color.orange : .primary)
                    if let url = row.copy {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }.help(url.path)
                    }
                }.padding(.vertical, 4)
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView("Choose audio to compare", systemImage:"waveform.badge.plus",
                        description: Text("Add files or a folder, then scan to see loudness and true peak before exporting copies."))
                }
            }
            Text(notice).font(.callout).lineLimit(2)
            HStack {
                if running { ProgressView().controlSize(.small); Spacer(); Button("Stop after file") { stop = true } }
                else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Export CSV…") { saveReport() }.disabled(rows.isEmpty)
                    Spacer()
                    if rows.contains(where: { $0.error != nil }) { Button("Retry failed…") { run(match: lastMatch, retry: true) } }
                    Button("Scan") { run(match: false) }.disabled(rows.isEmpty)
                    Button("Match & Verify…") { run(match: true) }.buttonStyle(.borderedProminent).disabled(rows.isEmpty)
                }
            }
        }.frame(width: 780, height: 480).padding(20).interactiveDismissDisabled(running)
    }
}
