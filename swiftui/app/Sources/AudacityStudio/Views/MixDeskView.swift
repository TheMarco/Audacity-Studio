import SwiftUI
import CAudacityEngine

private struct OutputMenu: View {
    let buses: [MixBus]
    @Binding var output: Int
    var body: some View {
        Picker("Output", selection: $output) {
            Text("Main mix").tag(0)
            ForEach(buses) { Text($0.name).tag($0.id) }
        }.frame(width: 196)
    }
}

private struct BusStrip: View {
    @Binding var bus: MixBus
    let targets: [MixBus]
    let preview: Bool
    let remove: () -> Void
    @State private var peak = 0.0
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: bus.room == nil ? "point.3.connected.trianglepath.dotted" : "waveform")
                    .foregroundStyle(.teal)
                TextField("Bus name", text: $bus.name).frame(width: 152)
                OutputMenu(buses: targets, output: $bus.output)
                Toggle("M", isOn: $bus.mute).help("Mute this bus")
                Toggle("S", isOn: $bus.solo).help("Solo this bus and its inputs")
                Slider(value: $bus.gain, in: -60...12).accessibilityLabel("Bus gain")
                Text(String(format: "%+.1f dB", bus.gain)).monospacedDigit().frame(width: 72)
                Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                    .help("Remove this bus and its sends. Direct outputs return to Main mix.")
                    .disabled(preview)
            }.toggleStyle(.button)
            HStack {
                if let room = Binding($bus.room) {
                    Text("Room").font(.subheadline.bold())
                    Slider(value: room.mix, in: 0...1).frame(width: 100).accessibilityLabel("Wet mix")
                    Text("\(Int(room.wrappedValue.mix*100))% wet").frame(width: 65)
                    Slider(value: room.decay, in: 0.1...20).frame(width: 102).accessibilityLabel("Decay")
                    Text(String(format: "%.1f s", room.wrappedValue.decay)).frame(width: 44)
                }
                Spacer()
                ProgressView(value: min(1, peak)).frame(width: 170).tint(peak >= 1 ? .red : .green)
                    .accessibilityLabel("Bus level")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: bus) { _, next in
            if preview { _ = au_bus_control(Int32(next.id), next.gain, next.mute, next.solo) }
        }
        .task(id: preview) {
            peak = 0
            while preview && !Task.isCancelled {
                peak = max(peak * 0.82, au_bus_meter(Int32(bus.id)))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

private struct RouteStrip: View {
    let name: String
    let buses: [MixBus]
    @Binding var route: TrackRoute
    let automate: () -> Void
    var available: [MixBus] {
        buses.filter { b in b.id != route.output && !route.sends.contains { $0.bus == b.id } }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(name).lineLimit(1).font(.headline).frame(width: 184, alignment: .leading)
                OutputMenu(buses: buses.filter { b in !route.sends.contains { $0.bus == b.id } }, output: $route.output)
                Menu("Add Send") {
                    ForEach(available) { b in
                        Button(b.name) { route.sends.append(.init(bus: b.id)) }
                    }
                }.frame(width: 130).disabled(available.isEmpty)
                Spacer()
                Button("Automation", systemImage: "point.topleft.down.to.point.bottomright.curvepath", action: automate)
            }
            ForEach($route.sends) { $send in
                HStack {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    Text(buses.first { $0.id == send.bus }?.name ?? "Send").lineLimit(1).frame(width: 142, alignment: .leading)
                    Picker("Source", selection: $send.pre) {
                        Text("Pre-fader").tag(true)
                        Text("Post-fader").tag(false)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 192)
                    Slider(value: $send.gain, in: -60...12).accessibilityLabel("Send level")
                    Text(String(format: "%+.1f dB", send.gain)).monospacedDigit().frame(width: 75)
                    Button {
                        let target = send.bus
                        route.sends.removeAll { $0.bus == target }
                    } label: { Image(systemName: "minus.circle") }.help("Remove send")
                }.padding(.leading, 12)
            }
        }
    }
}

struct MixDeskView: View {
    let store: StudioStore
    @State private var plan: MixPlan
    @State private var tab: Int
    @State private var lane: Int
    @State private var key = MixerParameter.pan
    @State private var mode = AutomationMode.read
    @State private var armed = false
    @State private var playing = false
    @State private var playTime = 0.0
    @State private var pass = AutomationPass()
    @State private var focus: Int?
    @State private var message = ""

    init(store: StudioStore, automation: Bool) {
        self.store = store
        let mix = MixPlan(store.snapshot)
        _plan = State(initialValue: mix)
        _tab = State(initialValue: automation ? 1 : 0)
        _lane = State(initialValue: mix.tracks.firstIndex { $0.id == store.selectedTrack?.id } ?? 0)
    }

    private var range: ClosedRange<Double> {
        let sel = store.snapshot.selection
        return sel.hasTimeRange ? sel.t0...sel.t1 : 0...max(0.001, store.snapshot.duration)
    }
    private func track(_ id: Int64) -> TrackModel? { store.snapshot.tracks.first { $0.id == id } }
    private var fallback: Double { key == .pan ? Double(track(plan.tracks[lane].id)?.pan ?? 0) : 0 }
    private var points: [[Double]] {
        get { plan.tracks[lane].route[key] }
        nonmutating set { plan.tracks[lane].route[key] = newValue }
    }
    private func write(_ value: Double) {
        guard playing, armed, mode != .read else { return }
        pass.push(time: playTime, value: value)
        _ = au_mix_touch(plan.tracks[lane].id, key.rawValue, value, true)
    }
    private func release() {
        if pass.samples.isEmpty { return }
        points = pass.commit(over: points, release: playTime, parameter: key, fallback: fallback)
        _ = au_mix_touch(plan.tracks[lane].id, key.rawValue, 0, false)
        pass = AutomationPass()
        focus = nil
    }
    private func stop() {
        guard playing else { return }
        release()
        playing = false
        store.stopTransport()
    }
    private func start() {
        var copy = plan
        if tab == 1 && armed && points.isEmpty { copy.tracks[lane].route[key] = [[0, fallback]] }
        guard let json = copy.json, au_mix_configure(json, true, range.lowerBound, range.upperBound) else {
            message = String(cString: au_engine_last_error())
            return
        }
        message = ""
        playTime = range.lowerBound
        playing = true
    }
    private func apply() {
        stop()
        guard let json = plan.json, au_mix_configure(json, false, 0, 0) else {
            message = String(cString: au_engine_last_error())
            return
        }
        store.refreshSnapshot(invalidateWaveforms: false)
        store.statusMessage = "Updated routing and automation"
        store.activeSheet = nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("Mixer", systemImage: "slider.vertical.3").font(.title2.bold())
                Spacer()
                Picker("Mixer view", selection: $tab) {
                    Text("Routing & Sends").tag(0)
                    Text("Automation").tag(1)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 312).disabled(playing)
            }
            if tab == 0 { routing } else if !plan.tracks.isEmpty { automation }
            if !message.isEmpty { Text(message).foregroundStyle(.orange).lineLimit(2) }
            Divider()
            HStack {
                Button(playing ? "Stop" : "Play Mix", systemImage: playing ? "stop.fill" : "play.fill") {
                    if playing { stop() } else { start() }
                }.disabled(!playing && (!plan.valid || store.snapshot.duration <= 0))
                Text(String(format: "%.3f to %.3f s", range.lowerBound, range.upperBound))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { stop(); store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Apply Mix") { apply() }.keyboardShortcut(.defaultAction).disabled(!plan.valid)
            }
        }
        .padding(21).frame(width: 825, height: 560)
        .onDisappear { stop() }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, playing else { return }
                var state = AUTransportSnapshot()
                if !au_transport_poll_fast(&state) || !state.playing {
                    playTime = range.upperBound
                    stop()
                    return
                }
                playTime = min(range.upperBound, max(range.lowerBound, state.playhead))
            }
        }
    }

    private var routing: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Buses & returns").font(.headline)
                Spacer()
                Button("Add Bus", systemImage: "plus") { plan.addBus(room: false) }
                Button("Add Room Return", systemImage: "waveform") { plan.addBus(room: true) }
            }.disabled(playing || plan.buses.count >= 32)
            Text(playing ? "Bus level, mute and solo are live. Restart playback to hear routing and room changes." :
                "Route related tracks to a bus. Send a copy to a shared room for reverb. Solo includes child buses.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach($plan.buses) { $bus in
                        BusStrip(bus: $bus, targets: plan.buses.filter { !plan.leadsTo($0.id, bus.id) }, preview: playing) {
                            plan.removeBus(bus.id)
                        }
                        Divider()
                    }
                    Text("Track outputs").font(.headline)
                    ForEach($plan.tracks) { $t in
                        RouteStrip(name: track(t.id)?.name ?? "Track", buses: plan.buses, route: $t.route) {
                            lane = plan.tracks.firstIndex(where: { $0.id == t.id }) ?? 0
                            tab = 1
                        }.disabled(playing)
                        Divider()
                    }
                }.padding(.trailing, 10)
            }
            Text("Track exports include that track’s path through its buses, sends and the master. Pre-fader sends follow trim but ignore volume and pan.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }


    private var automation: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Picker("Track", selection: $lane) {
                    ForEach(plan.tracks.indices, id: \.self) { i in
                        Text(track(plan.tracks[i].id)?.name ?? "Track").tag(i)
                    }
                }
                Picker("Parameter", selection: $key) {
                    ForEach(MixerParameter.allCases) { Text($0.name).tag($0) }
                }.frame(width: 215)
                Picker("Mode", selection: $mode) {
                    ForEach(AutomationMode.allCases, id: \.self) { Text($0.rawValue) }
                }.frame(width: 132)
                Toggle("Arm", isOn: $armed).toggleStyle(.button).tint(.red).disabled(mode == .read)
            }.disabled(playing)
            .onChange(of: lane) { focus = nil; armed = false }
            .onChange(of: key) { focus = nil; armed = false }
            .onChange(of: mode) { armed = false }
            Text(mode == .read ? "Click the curve area to add a point. Drag it to change timing and level. Select a timeline range before opening Mixer to zoom in." :
                 mode == .touch ? "Arm, play and move the slider. Release to return to the existing curve." :
                 "Arm, play and move the slider. Its last value holds until you stop.")
                .foregroundStyle(.secondary).font(.callout).frame(height: 36)
            AutomationPlot(points: Binding(get: { points }, set: { points = $0 }), key: key,
                           fallback: fallback, range: range, focus: $focus, head: playing ? playTime : nil,
                           sample: pass.samples)
                .disabled(playing)
            HStack {
                if let i = focus, points.indices.contains(i), !playing {
                    Text(String(format: "%.3f s", points[i][0])).monospacedDigit()
                    Button("Delete Point") { points.remove(at: i); focus = nil }
                }
                Spacer()
                Text("\(points.count) points").foregroundStyle(.secondary)
                Button("Clear Lane") { points = []; focus = nil }.disabled(points.isEmpty || playing)
            }
            HStack {
                Text(key.label(currentValue)).monospacedDigit().frame(width: 85)
                Slider(value: Binding(get: { currentValue }, set: { value in
                    if playing { write(value) }
                    else if let i = focus, points.indices.contains(i) { points[i][1] = value }
                }), in: key.bounds, onEditingChanged: { down in
                    if !down && playing && mode == .touch { release() }
                }).accessibilityLabel(key.name)
                    .disabled(playing ? !armed || mode == .read : focus == nil)
            }
            Text("Pan replaces the track’s pan. Trim and the 1.5 s room follow track effects, including frozen audio. Apply Mix saves the entire pass as one edit.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var currentValue: Double {
        if let value = pass.samples.last?.last { return value }
        if !playing, let i = focus, points.indices.contains(i) { return points[i][1] }
        return key.value(points, at: playing ? playTime : range.lowerBound, fallback: fallback)
    }
}

private struct AutomationPlot: View {
    @Binding var points: [[Double]]
    let key: MixerParameter
    let fallback: Double
    let range: ClosedRange<Double>
    @Binding var focus: Int?
    let head: Double?
    let sample: [[Double]]
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width - 20), h = max(1, geo.size.height - 20)
            let span = max(0.000001, range.upperBound - range.lowerBound)
            let lo = key.bounds.lowerBound, height = key.bounds.upperBound - lo
            let pt: (Double,Double) -> CGPoint = { t, v in
                CGPoint(x: 10 + w * (t - range.lowerBound) / span, y: 10 + h * (1 - (v - lo) / height))
            }
            Canvas { ctx, _ in
                for j in 0...4 {
                    var rule = Path()
                    rule.move(to: CGPoint(x: 10, y: 10 + h * Double(j) / 4))
                    rule.addLine(to: CGPoint(x: w + 10, y: 10 + h * Double(j) / 4))
                    ctx.stroke(rule, with: .color(.secondary.opacity(0.3)))
                }
                var line = Path()
                line.move(to: pt(range.lowerBound, key.value(points, at: range.lowerBound, fallback: fallback)))
                for (i,p) in points.enumerated() where range.contains(p[0]) {
                    let pos = pt(p[0], p[1])
                    line.addLine(to: pos)
                    let dot = Path(ellipseIn: .init(x: pos.x-5, y: pos.y-5, width: 10, height: 10))
                    ctx.fill(dot, with: .color(focus == i ? .orange : .teal))
                }
                line.addLine(to: pt(range.upperBound, key.value(points, at: range.upperBound, fallback: fallback)))
                ctx.stroke(line, with: .color(.teal), lineWidth: 1.7)
                if let head {
                    var live = Path()
                    live.move(to: pt(head, lo))
                    live.addLine(to: pt(head, lo + height))
                    if let first = sample.first, let last = sample.last {
                        live.move(to: pt(first[0], first[1]))
                        for p in sample { live.addLine(to: pt(p[0], p[1])) }
                        live.addLine(to: pt(head, last[1]))
                    }
                    ctx.stroke(live, with: .color(.red), lineWidth: 2)
                }
            }.background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let t = range.lowerBound + min(1, max(0, (drag.location.x - 10) / w)) * span
                let value = lo + height * min(1, max(0, 1 - (drag.location.y - 10) / h))
                if !dragging {
                    dragging = true
                    focus = points.firstIndex { p in
                        let pos = pt(p[0], p[1])
                        return range.contains(p[0]) && (abs(p[0]-t) < 0.000001 ||
                            hypot(pos.x - drag.location.x, pos.y - drag.location.y) < 9)
                    }
                    if focus == nil {
                        let index = points.firstIndex { $0[0] > t } ?? points.count
                        points.insert([t, value], at: index)
                        focus = index
                    }
                    return
                }
                guard let i = focus, points.indices.contains(i) else { return }
                let a = i > 0 ? points[i-1][0] + 0.000001 : range.lowerBound
                let b = i+1 < points.count ? points[i+1][0] - 0.000001 : range.upperBound
                if b >= a { points[i] = [min(b, max(a, t)), value] }
            }.onEnded { _ in dragging = false })
        }
    }
}
