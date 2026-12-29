import SwiftUI
import AVFoundation
import CAudacityEngine

struct JoinPoint: Identifiable {
    let track: Int64
    let a: ClipModel
    let b: ClipModel
    let previous: ClipModel?
    var id: Int64 { a.id }
    var center: Double { (a.end+b.start)/2 }
    var maximum: Double { min(center-a.start,b.end-center)*2 }
    var shared: Double { max(0, min(a.seqEnd - b.seqStart,maximum)) }

    static func find(_ track: TrackModel) -> [Self] {
        let clips = (track.clips ?? []).sorted { $0.start < $1.start }
        guard clips.count > 1 else { return [] }
        let tolerance = 0.55 / (track.sampleRate ?? 48000)
        var joins: [Self] = []
        for i in 0..<(clips.count-1) {
            let a = clips[i]
            if a.transitionShape != nil { continue }
            let next = clips[i+1]
            let previous = next.transitionShape == nil ? nil : next
            let j = i + (previous == nil ? 1 : 2)
            guard j < clips.count, clips[j].transitionShape == nil,
                  abs(a.end-next.start) < tolerance,
                  abs((previous?.end ?? a.end)-clips[j].start) < tolerance else { continue }
            joins.append(Self(track: track.id,a: a,b: clips[j],previous: previous))
        }
        return joins
    }
}

@MainActor extension StudioStore {
    func showTransition(_ track: TrackModel, at time: Double) {
        guard !telemetry.hasRecordingTake else { return }
        guard let point = JoinPoint.find(track).min(by: { abs($0.center-time) < abs($1.center-time) }) else {
            statusMessage = "Place two clips edge to edge on one track, then edit the crossfade."
            return
        }
        activeSheet = .transition(point)
    }
}

struct TransitionView: View {
    @Bindable var store: StudioStore
    let point: JoinPoint
    @Environment(\.dismiss) private var dismiss
    @State private var widthText = ""
    @State private var outgoing = 1
    @State private var incoming = 1
    @State private var linked = true
    @State private var player: AVAudioPlayer?
    @State private var notice = ""
    @State private var audition = false

    private let laws = ["Linear", "Equal power", "Slow start", "Fast start"]
    private var width: Double { (Double(widthText) ?? 0) / 1000 }
    private var valid: Bool { width >= 0.001 && width < point.maximum && width <= 60 }
    private var rightLaw: Int { linked ? outgoing : incoming }

    private func curve(_ law: Int, _ x: Double) -> Double {
        switch law { case 1: sin(x * .pi / 2); case 2: x*x; case 3: 1-(1-x)*(1-x); default: x }
    }
    private var graph: some View {
        Canvas { context, size in
            for i in 1...7 {
                var line = Path()
                let x = size.width*CGFloat(i)/8
                line.move(to: CGPoint(x: x,y: 0))
                line.addLine(to: CGPoint(x: x,y: size.height))
                context.stroke(line, with: .color(.white.opacity(i == 4 ? 0.25 : 0.08)), lineWidth: 1)
            }
            for side in 0...1 {
                var path = Path()
                for i in 0...160 {
                    let x = Double(i)/160
                    let f = point.shared <= 0 ? min(1,max(0,side == 0 ? 1-x*2 : x*2-1)) : (side == 0 ? 1-x : x)
                    let y = curve(side == 0 ? outgoing : rightLaw, f)
                    let p = CGPoint(x: x*size.width, y: 6+(1-y)*(size.height-12))
                    if i == 0 { path.move(to:p) } else { path.addLine(to:p) }
                }
                context.stroke(path, with: .color(side == 0 ? StudioTheme.auditionCyan : .orange), lineWidth: 2)
            }
        }.frame(height: 130).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
    }

    private func render(_ file: URL?) -> Bool {
        notice = ""
        let ok = au_transition(point.track,point.a.id,point.b.id,point.previous?.id ?? -1,
                               point.center-width/2,point.center+width/2,Int32(outgoing),Int32(rightLaw),file?.path)
        if !ok { notice = String(cString: au_engine_last_error()) }
        return ok
    }
    private func listen() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at:file) }
        guard render(file) else { audition = false; return }
        do {
            let next = try AVAudioPlayer(data: Data(contentsOf:file))
            next.numberOfLoops = -1
            next.prepareToPlay()
            if let player { next.currentTime = min(player.currentTime, max(0,next.duration-0.005)) }
            player?.stop()
            guard next.play() else { audition = false; notice = "Cannot start audio preview."; return }
            player = next
        } catch { audition = false; notice = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Crossfade").font(.title2.bold())
            HStack {
                Text(point.a.name).foregroundStyle(StudioTheme.auditionCyan).lineLimit(1)
                Spacer()
                Text(store.formatTime(point.center)).monospacedDigit()
                Spacer()
                Text(point.b.name).foregroundStyle(.orange).lineLimit(1)
            }
            graph
            HStack {
                Picker("Out", selection: $outgoing) {
                    ForEach(laws.indices,id: \.self) { Text(laws[$0]).tag($0) }
                }
                Toggle("Link", isOn: $linked)
                Picker("In", selection: Binding(get: { rightLaw }, set: { incoming = $0 })) {
                    ForEach(laws.indices,id: \.self) { Text(laws[$0]).tag($0) }
                }.disabled(linked)
            }
            HStack {
                Text("Width")
                Slider(value: Binding(get: { min(max(1,width*1000),maxMS) }, set: { widthText = String(Int($0)) }),
                       in: 1...maxMS, step: 1)
                TextField("ms",text: $widthText).frame(width: 80)
                Text("ms")
            }
            if point.shared <= 0 {
                Text("No overlapping source audio. Each side fades to the cut. Trim the sources to leave handles for a full blend.").font(.callout)
            } else {
                Text("Shared source handles · \(point.shared*1000, specifier: "%.1f") ms").font(.callout)
            }
            if !notice.isEmpty || !valid { Text(valid ? notice : "Enter 1 to \(Int(maxMS)) ms.").foregroundStyle(.orange) }
            HStack {
                Button(audition ? "Stop preview" : "Loop preview") { audition.toggle() }.disabled(!valid && !audition)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    player?.stop()
                    audition = false
                    if render(nil) { store.refreshSnapshot(invalidateWaveforms:true); dismiss() }
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!valid)
            }
        }
        .padding(20).frame(width: 520).onAppear {
            let shape = point.previous?.transitionShape ?? 5
            outgoing = shape % 4
            incoming = shape / 4
            linked = outgoing == incoming
            let selection = store.snapshot.selection
            let suggested = selection.hasTimeRange && selection.t0 < point.center && point.center < selection.t1
                ? selection.t1-selection.t0 : 0.25
            widthText = String(format:"%.3f",min(maxMS,1000*(point.previous?.duration ?? suggested)))
        }.onDisappear { player?.stop() }
        .task(id:"\(audition)-\(widthText)-\(outgoing)-\(rightLaw)") {
            guard audition && valid else { player?.stop(); return }
            try? await Task.sleep(for:.milliseconds(130))
            if !Task.isCancelled { listen() }
        }
    }
    private var maxMS: Double { max(2,min(60000,floor(point.maximum*1000-0.05))) }
}
