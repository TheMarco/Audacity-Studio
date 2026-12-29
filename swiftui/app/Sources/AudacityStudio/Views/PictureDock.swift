import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import StemKit

private struct MovieLayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.wantsLayer = true
        view.layer = layer
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player { layer.player = player }
    }
}

@MainActor
final class GuidePlayer {
    let player = AVPlayer()
    private var pending = false
    private var next: CMTime?
    private var previous: CMTime?
    private var length = 0.0
    private var generation = UUID()
    init() {
        player.isMuted = true
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
    }
    func clear() {
        generation = UUID()
        player.pause()
        player.replaceCurrentItem(with:nil)
        pending = false
        length = 0
        next = nil
        previous = nil
    }
    static func movie(_ url: URL) async throws -> (AVMutableComposition, Float) {
        let asset = AVURLAsset(url:url)
        guard let video = try await asset.loadTracks(withMediaType:.video).first else {
            throw StemFailure("Choose a movie with a readable video track.")
        }
        let (span, transform, fps) = try await video.load(.timeRange,.preferredTransform,.nominalFrameRate)
        let film = AVMutableComposition()
        guard let track = film.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid),
              span.duration.isNumeric, span.duration.seconds > 0 else {
            throw StemFailure("Couldn’t read the video duration.")
        }
        // Copy only the video track. Neither monitoring nor any audio render
        // can contain the movie's soundtrack.
        try track.insertTimeRange(span,of:video,at:span.start)
        track.preferredTransform = transform
        return (film,fps)
    }
    func load(_ film: AVMutableComposition) {
        clear()
        length = film.duration.seconds
        player.replaceCurrentItem(with:AVPlayerItem(asset:film))
        player.isMuted = true
    }
    private func request(_ target: CMTime) {
        if pending { next = target; return }
        pending = true
        let id = generation
        player.seek(to:target,toleranceBefore:.zero,toleranceAfter:.zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.pending = false
                if let goal = self.next { self.next = nil; self.request(goal) }
            }
        }
    }
    func sync(_ guide: PictureGuide, _ state: PlaybackTelemetryStore) {
        guard length > 0 else { return }
        let at = state.playhead - guide.rate.seconds(guide.movieAt)
        let rate = state.shuttle == 0 ? state.speed : state.shuttle
        let running = (state.playing || state.recording) && !state.paused && rate > 0 && rate <= 2
        let current = max(0, min(at, max(0,length-0.5/guide.rate.fps)))
        if at >= 0 && at < length && running {
            let delta = abs(player.currentTime().seconds-current)
            if !pending && (previous != nil || delta > 1.5/guide.rate.fps) {
                request(CMTime(seconds:current,preferredTimescale:60000))
            }
            previous = nil
            if player.rate != Float(rate) { player.playImmediately(atRate:Float(rate)) }
        } else {
            player.pause()
            let last = max(0, Int(ceil(length*guide.rate.fps))-1)
            let target = guide.rate.time(min(last,guide.rate.frame(current)))
            if target != previous { previous = target; request(target) }
        }
    }
}

struct PictureDock: View {
    let store: StudioStore
    @State private var monitor = GuidePlayer()
    @State private var attachedID: UUID?
    @State private var notice = ""
    @State private var rate: PictureRate = .fps24
    @State private var offset = "00:00:00:00"
    @State private var movieAt = "0"
    @State private var address = ""
    @State private var choosing = false

    private func apply(_ value: PictureGuide?) {
        do {
            try store.savePicture(value)
            notice = ""
        } catch { notice = error.localizedDescription }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie,.video]
        panel.allowsMultipleSelection = false
        panel.prompt = "Link Movie"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let prior = store.picture, doc = store.currentDocument
        choosing = true
        Task {
            defer { choosing = false }
            do {
                let (_,fps) = try await GuidePlayer.movie(url)
                guard store.currentDocument == doc, store.picture == prior else { return }
                var info = prior ?? PictureGuide(id: UUID(),name:url.lastPathComponent,rate:.nearest(Double(fps)))
                info.id = UUID()
                info.name = url.lastPathComponent
                try info.link(to:url)
                apply(info)
            } catch { notice = error.localizedDescription }
        }
    }
    private func reconnect(_ guide: PictureGuide?) async {
        notice = ""
        if attachedID != guide?.id {
            store.monitoredPicture = nil
            attachedID = nil
            monitor.clear()
        }
        guard let guide else { return }
        rate = guide.rate
        offset = rate.timecode(guide.offset)
        movieAt = String(guide.movieAt)
        if attachedID != guide.id {
            guard let url = guide.resolve() else {
                notice = "Locate the movie on this computer to restore the picture."
                return
            }
            do {
                let (composition, _) = try await GuidePlayer.movie(url)
                guard !Task.isCancelled, store.picture == guide else { return }
                monitor.load(composition)
                store.monitoredPicture = (guide.id, composition.duration.seconds)
                attachedID = guide.id
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
        }
        monitor.sync(guide,store.telemetry)
    }
    @ViewBuilder private func controls(_ guide: PictureGuide) -> some View {
        let n = guide.rate.frame(store.telemetry.playhead)
        HStack {
            Button { store.stepPicture(-1) } label: { Image(systemName:"backward.frame.fill") }.help("Previous frame")
            Text(guide.rate.timecode(n+guide.offset)).font(.system(size:16,weight:.medium,design:.monospaced)).textSelection(.enabled)
            Button { store.stepPicture(1) } label: { Image(systemName:"forward.frame.fill") }.help("Next frame")
            TextField("Go to TC",text:$address).frame(width:116)
                .onSubmit {
                    guard let value = guide.rate.parse(address), value >= guide.offset else {
                        notice = "Enter a valid timecode at or after timeline zero."
                        return
                    }
                    if store.telemetry.playing { store.stopTransport() }
                    store.seek(to:guide.rate.seconds(value-guide.offset))
                    address = ""
                    notice = ""
                }
        }
        HStack {
            Picker("FPS",selection:$rate) {
                ForEach(PictureRate.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.frame(width:140)
            Toggle("Snap to frames",isOn:Binding(get:{ guide.snap },set:{ value in
                var copy = guide; copy.snap = value; apply(copy)
            })).help("Replaces grid snap. Hold Option to bypass.")
        }
        HStack {
            Text("Timecode at zero")
            TextField("HH:MM:SS:FF",text:$offset).frame(width:112)
            Text("Movie starts at frame")
            TextField("0",text:$movieAt).frame(width:72)
            Button("Set") {
                guard let start = rate.parse(offset), let frame = Int(movieAt) else {
                    notice = "Use HH:MM:SS:FF and a whole start frame. Drop-frame codes skip specific frame numbers."
                    return
                }
                var copy = guide
                copy.offset = start
                copy.rate = rate
                copy.movieAt = frame
                apply(copy)
            }
        }
    }
    var body: some View {
        GeometryReader { size in
            HStack(spacing:16) {
                MovieLayer(player:monitor.player)
                    .frame(width: max(120,min(size.size.height*16/9,size.size.width-480)))
                    .background(.black)
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Label(store.picture?.name ?? "Reference picture", systemImage:"speaker.slash.fill").font(.headline).lineLimit(1)
                        Spacer()
                        Button(store.picture == nil ? "Link Movie…" : "Relink…") { choose() }
                        if store.picture != nil { Button("Remove") { apply(nil) } }
                    }
                    if let guide = store.picture {
                        controls(guide)
                    }
                    Text(notice.isEmpty ? "Picture only · The movie’s audio stays out of playback and exports." : notice)
                        .foregroundStyle(notice.isEmpty ? Color.secondary : .orange).fixedSize(horizontal:false,vertical:true)
                }
                .controlSize(.small)
                .disabled(store.telemetry.hasRecordingTake || choosing)
                .frame(maxWidth:570,alignment:.leading)
                Spacer(minLength:0)
            }.padding(.horizontal,14)
        }
        .task(id:store.picture) { await reconnect(store.picture) }
        .onChange(of:store.telemetry.playhead) { _,_ in sync() }
        .onChange(of:store.telemetry.playing) { _,_ in sync() }
        .onChange(of:store.telemetry.recording) { _,_ in sync() }
        .onChange(of:store.telemetry.paused) { _,_ in sync() }
        .onDisappear { monitor.clear(); attachedID = nil; store.monitoredPicture = nil }
    }
    private func sync() {
        if let guide = store.picture { monitor.sync(guide,store.telemetry) }
    }
}
