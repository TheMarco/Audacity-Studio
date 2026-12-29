import SwiftUI
import CAudacityEngine

struct PunchRecordingView: View {
    let store: StudioStore
    @State private var first = 0
    @State private var stereo = false
    @State private var passes = 1
    @State private var lead = 2.0
    @State private var tail = 1.0
    private var channels: Int { stereo ? 2 : 1 }
    private var capacity: Int { store.inputChannels }
    private var blocked: String? {
        guard let t = store.selectedTrack, let c = store.selectedClip, store.punchRange != nil else {
            return "Drag across the part of a single clip you want to replace, then open Punch Recording again."
        }
        if c.timeLocked == true || t.frozenUntil != nil { return "Unlock the clip and unfreeze the track first." }
        if c.stretchRatio != 1 || c.centShift != 0 { return "Render pitch and speed before punching into this clip." }
        if capacity < first + channels { return "Choose an available input in Audio Devices." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("Punch Recording",systemImage: "record.circle").font(.title2.bold())
            if let r = store.punchRange {
                Text("\(store.selectedClip?.name ?? "Recording")   ·   \(store.formatTime(r.lowerBound)) to \(store.formatTime(r.upperBound))")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Picker("Input", selection: $first) {
                    ForEach(0..<max(0, capacity-channels+1),id:\.self) { i in
                        Text(stereo ? "Channels \(i+1) + \(i+2)" : "Channel \(i+1)").tag(i)
                    }
                }
                if store.selectedTrack?.channels == 2 && capacity > 1 {
                    Toggle("Stereo pair",isOn:$stereo).onChange(of: stereo) { _, value in
                        if value { first = min(first,capacity-2) }
                    }
                }
            }
            HStack {
                Stepper("Passes    \(passes)",value:$passes,in:1...16)
                Spacer(minLength: 32)
                Text(passes == 1 ? "One replacement" : "Loop the selection \(passes) times")
                    .foregroundStyle(.secondary)
            }
            roll("Lead-in",value:$lead)
            roll("Tail",value:$tail)
            if let r = store.punchRange {
                let duration = min(lead,r.lowerBound) + (r.upperBound-r.lowerBound)*Double(passes) + tail
                Text("Capture \(store.formatTime(duration,duration:true)) · Count-in \(store.metronome.bars) \(store.metronome.bars == 1 ? "bar" : "bars")")
                    .font(.callout.monospacedDigit()).foregroundStyle(StudioTheme.auditionCyan)
            }
            Text("The original drops out between the punch points. Studio records the lead-in and tail too. Choose a take after recording or keep the original. Other armed inputs are skipped for this recording.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let reason = blocked { Text(reason).foregroundStyle(.orange) }
            if let message = store.errorMessage { Text(message).foregroundStyle(.red) }
            Divider()
            HStack {
                if (store.selectedClip?.takeFolders ?? 0) > 0 {
                    Button("Choose Takes…") { store.activeSheet = .takeEditor }
                }
                Spacer()
                Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button(passes == 1 ? "Record Punch" : "Record \(passes) Takes") {
                    store.startPunch(first:first,channels:channels,passes:passes,lead:lead,tail:tail)
                }.disabled(blocked != nil).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width:485)
    }
    private func roll(_ name: String,value: Binding<Double>) -> some View {
        HStack {
            Text(name).frame(width:60,alignment:.leading)
            Slider(value:value,in:0...30,step:0.1).accessibilityLabel(name)
            Text("\(value.wrappedValue,specifier:"%.1f") s").monospacedDigit().frame(width:60,alignment:.trailing)
        }
    }
}

struct TakeEditorView: View {
    let store: StudioStore
    @State private var index = 0
    @State private var folders: [TakeFolder] = []
    @State private var peaks: [Int: [Float]] = [:]
    @State private var cuts: [[Int]] = []
    @State private var previous: [[[Int]]] = []
    @State private var drag: (source:Int,a:Int,b:Int)?
    @State private var join = 5.0
    @State private var peakScale: Float = 0.02
    @State private var showPhrase = false
    @State private var phraseSource = 1
    @State private var from = "0"
    @State private var until = "0"
    @State private var note = ""
    @State private var listening = false
    private var track: Int64 { store.selectedTrackId ?? -1 }
    private var clip: Int64 { store.selectedClipId ?? -1 }
    private var folder: TakeFolder? { folders.indices.contains(index) ? folders[index] : nil }
    private func title(_ source: Int) -> String { source == 0 ? "Original" : "Take \(source)" }
    private func stop() {
        if listening { _ = au_transport_stop(); listening = false }
    }
    private func selectFolder() {
        stop()
        guard let f = folder else { return }
        previous = []
        drag = nil
        cuts = f.cuts
        phraseSource = 1
        from = "0"
        until = String(f.frames)
        join = f.join
        note = ""
    }
    private func choose(_ source: Int,_ a: Int,_ b: Int) {
        guard let f = folder, f.fits else { return }
        if a != b {
            phraseSource = source
            from = String(min(a,b))
            until = String(max(a,b))
        }
        let updated = TakeFolder.choose(source,from:a,until:b,length:f.frames,over:cuts)
        guard updated != cuts else { return }
        if updated.count > 1024 { note = "Use up to 1024 phrases per recording."; return }
        stop()
        if previous.count >= 128 { previous.removeFirst() }
        previous.append(cuts)
        cuts = updated
        note = ""
    }
    private func render(preview: Bool) {
        stop()
        guard let data = try? JSONEncoder().encode(cuts) else { return }
        let json = String(decoding:data,as:UTF8.self)
        guard au_take_comp(track,clip,Int32(index),json,join,preview) else {
            note = String(cString:au_engine_last_error()); return
        }
        if preview {
            listening = true
            note = ""
        } else {
            store.refreshSnapshot(invalidateWaveforms:true)
            store.statusMessage = "Takes applied · Undo to restore the previous choice"
            store.activeSheet = nil
        }
    }
    private func extract(_ source: Int) {
        stop()
        guard au_take_extract(track,clip,Int32(index),Int32(source),true) else {
            note = String(cString:au_engine_last_error()); return
        }
        store.refreshSnapshot(invalidateWaveforms:true)
        store.statusMessage = "Copied \(title(source)) to a muted track"
        store.activeSheet = nil
    }

    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Label("Choose Takes",systemImage:"square.stack.3d.up").font(.title2.bold())
                Spacer()
                if !folders.isEmpty {
                    Picker("Recording",selection:$index) {
                        ForEach(folders.indices,id:\.self) { i in
                            Text("\(i+1) · \(store.formatTime(folders[i].time)) · \(folders[i].passes) \(folders[i].passes == 1 ? "take" : "takes")").tag(i)
                        }
                    }.frame(width:305).onChange(of:index) { _,_ in selectFolder() }
                }
            }
            if let f = folder {
                Text("Drag across a waveform to choose a phrase. Click a take name to use the whole pass.")
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Punch").foregroundStyle(.secondary).frame(width:85,alignment:.leading)
                    Text(store.formatTime(f.time))
                    Spacer()
                    Button { showPhrase.toggle() } label: {
                        Label("Set Phrase", systemImage: showPhrase ? "chevron.up" : "chevron.down")
                    }.disabled(!f.fits).buttonStyle(.borderless)
                        .help("Choose a range by sample frame")
                    Spacer()
                    Text(store.formatTime(f.time+Double(f.frames)/Double(f.rate)))
                }.font(.caption.monospacedDigit())
                if showPhrase && f.fits { phraseFields(f) }
                ScrollView {
                    VStack(spacing:6) {
                        ForEach(0...f.passes,id:\.self) { source in
                            HStack(spacing:10) {
                                Button(title(source)) { choose(source,0,f.frames) }
                                    .disabled(!f.fits).frame(width:82,alignment:.leading)
                                lane(source,f)
                            }
                        }
                    }.padding(.trailing,8)
                }.frame(height: min(showPhrase ? 274 : 344,CGFloat((f.passes+1)*58)))
                HStack {
                    Text("Smooth joins")
                    Slider(value:$join,in:0...50,step:1).frame(width:150).accessibilityLabel("Join duration")
                        .onChange(of:join) { _,_ in stop() }
                    Text("\(Int(join)) ms").monospacedDigit().frame(width:54,alignment:.leading)
                    Spacer()
                    Button("Undo Choice") {
                        stop()
                        if let old = previous.popLast() { cuts = old }
                    }.disabled(previous.isEmpty)
                    Menu("Copy to Muted Track") {
                        ForEach(0...f.passes,id:\.self) { source in
                            Button(title(source)) { extract(source) }
                        }
                    }.fixedSize().help("Includes lead-in on the first take and tail on the last")
                }
                if !f.fits {
                    Text(f.detached == true ?
                         "An edit changed the punch range. Copy a take to a muted track, or undo the edit first." :
                         "Restore the full punch range, unlock the clip and unfreeze its track to apply. You can still copy a take.")
                        .foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                }
                if !note.isEmpty { Text(note).foregroundStyle(.orange) }
                Divider()
                HStack {
                    Button(listening && store.telemetry.playing ? "Stop" : "Preview Joins") {
                        if listening && store.telemetry.playing { stop() } else { render(preview:true) }
                    }.disabled(!f.fits)
                    Text("All takes stay in the project.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Close") { stop(); store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                    Button("Apply Choices") { render(preview:false) }
                        .keyboardShortcut(.defaultAction).disabled(!f.fits || cuts.isEmpty)
                }
            } else {
                Text("Select a clip with recorded takes.")
                Button("Close") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width:745)
            .onAppear {
                folders = TakeFolder.read(track,clip)
                index = max(0,folders.count-1)
                selectFolder()
            }
            .onDisappear { stop() }
            .task(id:folder == nil ? nil : index) {
                peakScale = 0.02
                peaks = [:]
                guard let f = folder else { return }
                let lane = track, part = clip, group = index
                for source in 0...f.passes {
                    guard !Task.isCancelled else { return }
                    let samples = await Task.detached(priority:.userInitiated) {
                        TakeFolder.peaks(lane,part,group,source)
                    }.value
                    guard !Task.isCancelled else { return }
                    peakScale = max(peakScale,samples.max() ?? 0)
                    peaks[source] = samples
                }
            }
    }

    private func phraseFields(_ f: TakeFolder) -> some View {
        let a = Int(from) ?? -1, b = Int(until) ?? -1
        return HStack {
            Picker("Source",selection:$phraseSource) {
                ForEach(0...f.passes,id:\.self) { source in Text(title(source)).tag(source) }
            }.labelsHidden().accessibilityLabel("Phrase source").frame(width:108)
            Text("Frames")
            TextField("Start",text:$from).accessibilityLabel("Start frame").frame(width:100)
            Text("to")
            TextField("End",text:$until).accessibilityLabel("End frame, exclusive").frame(width:100)
            Text("of \(f.frames)").foregroundStyle(.secondary)
            Spacer()
            Button("Use Phrase") { choose(phraseSource,a,b) }
                .disabled(a < 0 || a >= b || b > f.frames)
        }.monospacedDigit().help("Frame 0 is the punch start. The end frame belongs to the next phrase.")
    }

    private func lane(_ source: Int,_ f: TakeFolder) -> some View {
        GeometryReader { proxy in
            let frame: (CGFloat) -> Int = { x in
                Int((max(0,min(1,x / max(1,proxy.size.width))) * CGFloat(f.frames)).rounded())
            }
            let data = peaks[source] ?? []
            let choices = drag.map { TakeFolder.choose($0.source,from:$0.a,until:$0.b,length:f.frames,over:cuts) } ?? cuts
            Canvas { ctx,size in
                let width = size.width, center = size.height/2
                ctx.fill(Path(CGRect(origin:.zero,size:size)),with:.color(.black.opacity(0.47)))
                var selected = Path()
                for (i,part) in choices.enumerated() where part[1] == source {
                    let end = i+1 < choices.count ? choices[i+1][0] : f.frames
                    let scale = width/CGFloat(f.frames)
                    let area = CGRect(x:CGFloat(part[0])*scale,y:0,width:CGFloat(end-part[0])*scale,height:size.height)
                    selected.addRect(area)
                }
                var path = Path()
                let peak = peakScale
                for (i,x) in data.enumerated() {
                    let left = CGFloat(i)*width/CGFloat(data.count)
                    let h = max(0.5,CGFloat(x/peak)*(center-5))
                    path.move(to:CGPoint(x:left,y:center-h))
                    path.addLine(to:CGPoint(x:left,y:center+h))
                }
                ctx.stroke(path,with:.color(.white.opacity(0.31)),lineWidth:0.7)
                if !selected.isEmpty {
                    let ink = StudioTheme.auditionCyan
                    ctx.fill(selected,with:.color(ink.opacity(0.23)))
                    var highlighted = ctx
                    highlighted.clip(to:selected)
                    highlighted.stroke(path,with:.color(ink),lineWidth:0.78)
                    highlighted.stroke(selected,with:.color(ink),lineWidth:3)
                }
            }.clipShape(RoundedRectangle(cornerRadius:6)).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:1).onChanged { event in
                    if f.fits { drag = (source,frame(event.startLocation.x),frame(event.location.x)) }
                }.onEnded { event in
                    drag = nil
                    choose(source,frame(event.startLocation.x),frame(event.location.x))
                })
                .accessibilityElement()
                .accessibilityLabel("\(title(source)) waveform")
                .accessibilityValue(choices.enumerated().compactMap { i,part in
                    guard part[1] == source else { return nil as String? }
                    let end = i+1 < choices.count ? choices[i+1][0] : f.frames
                    return "Frames \(part[0]) to \(end)"
                }.joined(separator:", "))
                .accessibilityAction(named:"Use entire pass") { choose(source,0,f.frames) }
        }.frame(height:52)
    }
}
