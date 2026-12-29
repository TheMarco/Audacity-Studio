import SwiftUI
import CAudacityEngine
import StemKit

struct SpectralStroke: Codable, Sendable {
    var dt: Double
    var dy: Double
    var erase: Bool
    var points: [[Double]]
}

struct SpectralBrushView: View {
    @Bindable var store: StudioStore
    @Environment(\.dismiss) private var dismiss
    @State private var region: AudioRegion?
    @State private var strokes = [SpectralStroke]()
    @State private var drawing = false
    @State private var erase = false
    @State private var radius = 9.0
    @State private var feather = 0.5
    @State private var gain = -24.0
    @State private var operation = "reduce"
    @State private var channel = WaveChannel.both
    @State private var message = "Paint over a sound. Hold Option to erase. Solo Mask plays only the painted frequencies."
    @State private var player = AudioComparison()
    @State private var work: Task<Void,Never>?
    @State private var cursor: CGPoint?
    private let area = CGSize(width:714,height:310)
    private var ready: Bool { work == nil && strokes.contains { !$0.erase } && !drawing }

    private func prepare() {
        guard let t = store.selectedTrack else { return }
        let s = store.snapshot.selection
        let clips = t.clips ?? []
        let clip = s.hasTimeRange ? clips.first { $0.start <= s.t0 + 1e-7 && $0.end >= s.t1 - 1e-7 } :
            (store.selectedClip ?? clips.first { $0.start <= store.telemetry.playhead && $0.end > store.telemetry.playhead } ?? clips.first)
        guard let c = clip, let r = AudioRegion(track:t,clip:c,projectRate:store.snapshot.sampleRate,
            from:s.hasTimeRange ? max(c.start,s.t0) : c.start, to:s.hasTimeRange ? min(c.end,s.t1) : c.end) else {
            message = "Choose a time range inside one clip to use the brush."
            return
        }
        channel = r.channels == 1 ? .both : store.editingChannel
        region = r
    }

    private func run(_ command: String) {
        guard ready, let r = region else { return }
        player.pause()
        var start = r.frames,end = 0
        for line in strokes {
            for p in line.points {
                start = min(start,Int(floor(p[0]-line.dt)))
                end = max(end,Int(ceil(p[0]+line.dt)))
            }
        }
        let a = max(0,start-3*r.rate/10), b = min(r.frames,end+3*r.rate/10)
        guard b>a, (b-a)*r.channels < 64_000_000 else {
            message = "Select a shorter passage before painting."
            return
        }
        let relative = strokes.map { line in
            SpectralStroke(dt:min(line.dt,Double(b-a)),dy:line.dy,erase:line.erase,
                           points:line.points.map { [$0[0]-Double(a),$0[1]] })
        }
        let job = RepairJob(action:"spectral",frames:b-a,rate:r.rate,channels:r.channels,
                            operation:command == "solo" ? "solo" : operation,strokes:relative,
                            feather:feather,gain:gain,channel:channel.rawValue)
        work = Task {
            defer { work = nil }
            do {
                let raw = try RepairReview.samples(r,a..<b)
                var pcm = raw
                if command != "original" {
                    pcm = try await Task.detached(priority:.userInitiated) {
                        var output = raw
                        _ = try job.run(&output)
                        return output
                    }.value
                }
                try Task.checkCancellation()
                if command == "apply" {
                    guard pcm != raw else { throw StemFailure("The painted area has no audible change.") }
                    try ClipPatch.apply([ClipPatch(r,first:a,samples:pcm)],title:"Spectral Brush")
                    store.refreshSnapshot(invalidateWaveforms:true)
                    store.statusMessage = "Spectral repair applied · Undo to restore"
                    dismiss()
                } else {
                    try player.audition(pcm,channels:r.channels,rate:r.rate)
                    message = command == "original" ? "Original audio" : command == "solo" ?
                        "Only the sound under the mask" : "Previewing the repair"
                }
            } catch is CancellationError {
                message = "Stopped."
            } catch { message = error.localizedDescription }
        }
    }
    private func point(_ p: CGPoint, _ frames: Int) -> [Double] {
        [max(0,min(1,p.x/area.width))*Double(frames),max(0,min(1,1-p.y/area.height))]
    }
    private func paint(_ r: AudioRegion, _ p: CGPoint) {
        let next = point(p,r.frames)
        if !drawing {
            drawing = true
            player.pause()
            strokes.append(SpectralStroke(dt:max(1,radius*Double(r.frames)/area.width),dy:radius/area.height,
                erase:erase || NSEvent.modifierFlags.contains(.option),points:[next]))
        } else if let last = strokes.last?.points.last,
                  hypot((next[0]-last[0])*area.width/Double(r.frames),(next[1]-last[1])*area.height) > 0.7 {
            strokes[strokes.count-1].points.append(next)
        }
    }

    private func plot(_ r: AudioRegion) -> some View {
        let result = store.tileCache.spectrogramSlice(trackId:r.id,clip:r.source.clip,channel:Int(channel.rawValue),
            t0:r.start,t1:r.end,width:1024,height:360,fftSize:2048,scaleMode:1,
            sampleRate:Double(r.rate),generation:store.waveformCacheGeneration)
        return ZStack {
            MetalSpectrogramView(pixels:result.pixels,texWidth:result.width,texHeight:result.height,
                revision:result.revision,colormap:store.spectrogramColormap,selectionNormalized:nil)
                .allowsHitTesting(false)
            Canvas { context,size in
                for s in strokes {
                    var path = Path()
                    for (k,v) in s.points.enumerated() {
                        let p = CGPoint(x:v[0]/Double(r.frames)*size.width,y:(1-v[1])*size.height)
                        if k == 0 { path.move(to:p);path.addLine(to:CGPoint(x:p.x+0.001,y:p.y)) }
                        else { path.addLine(to:p) }
                    }
                    var brush = context
                    brush.blendMode = s.erase ? .destinationOut : .normal
                    brush.opacity = s.erase ? 0.9 : 0.25
                    for amount in [0.0,0.22,0.5,0.85] {
                        let width = 2*s.dy*size.height*(1-feather*amount)
                        brush.stroke(path,with:.color(.cyan),style:StrokeStyle(lineWidth:width,lineCap:.round,lineJoin:.round))
                    }
                }
                if let p = cursor {
                    context.stroke(Path(ellipseIn:CGRect(x:p.x-radius,y:p.y-radius,width:2*radius,height:2*radius)),
                                   with:.color(erase ? .orange : .white),lineWidth:1)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase { case .active(let p): cursor = p; case .ended: cursor = nil }
            }
            .gesture(DragGesture(minimumDistance:0).onChanged { paint(r,$0.location) }.onEnded { _ in drawing = false })
        }.frame(width:area.width,height:area.height).clipped().disabled(work != nil)
    }

    private func controls(_ r: AudioRegion) -> some View {
        HStack {
            Picker("Action",selection:$operation) {
                Text("Attenuate").tag("reduce")
                Text("Interpolate").tag("interpolate")
            }.labelsHidden().pickerStyle(.segmented).frame(width:200)
            if operation == "reduce" {
                Slider(value:$gain,in:-96 ... -1,step:1).frame(width:97)
                Text("\(Int(gain)) dB").frame(width:48)
            }
            Spacer()
            if r.channels == 2 {
                Picker("Channel",selection:$channel) {
                    ForEach(WaveChannel.allCases,id:\.self) { Text($0.title).tag($0) }
                }.frame(width:153)
            }
            Button("Undo Stroke") { player.pause(); _ = strokes.popLast() }.disabled(strokes.isEmpty).keyboardShortcut("z")
        }.disabled(work != nil)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label("Spectral Brush",systemImage:"paintbrush.pointed").font(.title2.bold())
                Spacer()
                Button("Cancel") { work?.cancel(); player.pause(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let r = region {
                controls(r)
                HStack {
                    Text("Radius \(Int(radius)) px").monospacedDigit()
                    Slider(value:$radius,in:2...40,step:1).frame(width:115)
                    Text("Feather \(Int(feather*100))%").monospacedDigit()
                    Slider(value:$feather,in:0...1).frame(width:115)
                    Spacer()
                    Toggle("Eraser",isOn:$erase).toggleStyle(.button)
                    Button("Clear") { player.pause(); strokes = [] }
                }.disabled(work != nil)
                plot(r)
                HStack {
                    Text(store.formatTime(r.start))
                    Spacer()
                    if let p = cursor {
                        let sample = point(p,r.frames)
                        let hz = 20 * pow(Double(r.rate)/40,sample[1])
                        Text(store.formatTime(r.start+sample[0]/Double(r.rate)) + " · \(Int(hz)) Hz")
                    } else { Text("20 Hz to \(r.rate/2) Hz · Logarithmic") }
                    Spacer()
                    Text(store.formatTime(r.end))
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(message).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                Group {
                    Button("Original") { run("original") }
                    Button("Solo Mask") { run("solo") }
                    Button("Preview Repair") { run("repair") }
                }.disabled(!ready)
                Button("Stop") { work?.cancel(); player.pause(); message = "Stopped." }
                Spacer()
                Button("Apply") { run("apply") }.buttonStyle(.borderedProminent).disabled(!ready)
            }
        }.frame(width:area.width).padding(20)
            .onAppear { if store.telemetry.playing { store.stopTransport() }; prepare() }
            .onDisappear { work?.cancel();player.pause() }
    }
}
