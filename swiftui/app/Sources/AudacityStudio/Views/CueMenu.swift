import SwiftUI
import CAudacityEngine

struct TimelineCue: Equatable {
    var title: String
    var start: Double
    var end: Double
    var kind: Int32 = 0
}

@MainActor extension StudioStore {
    func addCues(_ values: [TimelineCue], name: String) -> Bool {
        guard !values.isEmpty, !telemetry.hasRecordingTake else { return false }
        let titles = values.map { $0.title as NSString }
        let ok = withExtendedLifetime(titles) {
            let list = zip(values, titles).map { item, text in
                AUCue(t0: item.start, t1: item.end, title: text.utf8String, kind: item.kind)
            }
            return au_label_add_set(name, list, Int32(list.count))
        }
        reportLastErrorIf(ok, successMsg: "Added \(values.count) markers")
        refreshSnapshot()
        return ok
    }

    func jumpToCue(_ label: LabelModel) {
        setSelection(t0: label.t0, t1: label.t1)
        seek(to: label.t0)
        if editorMode == .multitrack {
            requestScroll(toX: max(0, CGFloat(label.t0) * pixelsPerSecond - lastViewportWidth * 0.3))
        } else if activeTrackDuration > 0 {
            let span = waveformViewEndFrac - waveformViewStartFrac
            waveformViewStartFrac = min(1 - span, max(0, label.t0 / activeTrackDuration - 0.3 * span))
            waveformViewEndFrac = waveformViewStartFrac + span
        }
    }
}

struct CueMenu: View {
    @Bindable var store: StudioStore
    let lane: Int64
    let marker: LabelModel

    private func update(kind: Int? = nil, mode: Int32 = -1) {
        let clip = store.selectedTrack?.clips?.first {
            $0.start <= marker.t0 && $0.end > marker.t0 && $0.end >= marker.t1
        }
        let ok = au_label_properties(lane, marker.id, Int32(kind ?? marker.cueKind ?? 0),
                                     mode, store.selectedTrackId ?? -1, clip?.id ?? -1)
        store.reportLastErrorIf(ok)
        store.refreshSnapshot()
    }

    var body: some View {
        Menu {
            Button("Attach to Clip on Focused Track") { update(mode: 2) }
            Button("Pin to Timeline") { update(mode: 1) }
            Button("Follow Ripple Settings") { update(mode: 0) }
            Divider()
            ForEach(LabelModel.kinds.indices, id: \.self) { i in
                Button { update(kind: i) } label: {
                    if i == (marker.cueKind ?? 0) { Label(LabelModel.kinds[i], systemImage: "checkmark") }
                    else { Text(LabelModel.kinds[i]) }
                }
            }
        } label: {
            Image(systemName: marker.cueMode == 2 ? "link" : marker.cueMode == 1 ? "pin.fill" : "flag.fill")
                .foregroundStyle(StudioTheme.soloYellow)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Marker type and timing")
        .help(marker.cueMode == 2 ? "Follows the marked audio through moves and splits. Trimming it away pins this marker."
              : marker.cueMode == 1 ? "Pinned at this time" : "Moves when ripple includes markers")
    }
}
