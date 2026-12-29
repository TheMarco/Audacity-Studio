import XCTest
import AppKit
import CAudacityEngine
import StemKit
@testable import AudacityStudio

final class EditorTests: XCTestCase {
    func testSoloOverridesStoredTrackMute() {
        var voice = TrackModel(id: 1, index: 0, name: "Voice", selected: true, colorIndex: 0, kind: "wave")
        XCTAssertTrue(voice.passesMuteAndSolo(anySolo: false))
        XCTAssertFalse(voice.passesMuteAndSolo(anySolo: true))
        voice.mute = true
        XCTAssertFalse(voice.passesMuteAndSolo(anySolo: false))
        voice.solo = true
        XCTAssertTrue(voice.passesMuteAndSolo(anySolo: true))
    }

    @MainActor
    func testLinkedHighlightMatchesEditedClipsAcrossGroups() {
        let store = StudioStore()
        func part(_ id: Int64, _ group: Int64) -> ClipModel {
            let start = Double(id)
            return ClipModel(id: id, name: "Pass", start: start, end: start + 1, duration: 1,
                             seqStart: start, seqEnd: start + 1, trimLeft: 0, trimRight: 0,
                             stretchRatio: 1, centShift: 0, colorIndex: 0,
                             groupId: group, version: 1, envelope: [])
        }
        let clips = [part(0, 1), part(1, 1), part(2, 2), part(3, 2), part(4, -1)]
        let track = TrackModel(id: 12, index: 0, name: "Dialogue", selected: true, colorIndex: 0,
                               kind: "wave", clips: clips)
        store.snapshot.tracks = [track]
        store.selectPart(track, clips[0])
        store.selectPart(track, clips[2], extending: true)
        func check(_ expected: [Int64]) {
            let selected = store.linkedClipIDs
            XCTAssertEqual(clips.filter { selected.contains(ClipAddress(track, $0)) }.map(\.id), expected)
            for clip in clips where expected.contains(clip.id) {
                XCTAssertEqual(store.selectedParts(track, clip).map { $0.clip.id }, expected)
            }
        }
        check([0, 1, 2, 3])
        store.suspendGroups = true
        check([0, 2])
        store.suspendGroups = false
        store.selectPart(track, clips[4])
        check([4])
        store.selectPart(track, clips[0], extending: true)
        check([0, 1, 4])
        store.selectOnlyWaveTrack(track.id)
        check([0, 1])
    }

    @MainActor
    func testShuttleSteps() {
        var speed = 0.0
        for (d,s) in [(1,1.0),(1,2.0),(1,3.0),(1,3.0),(-1,-1.0),(-1,-2.0),(0,0.0)] {
            speed = StudioStore.shuttleStep(d, current: speed)
            XCTAssertEqual(speed,s)
        }
    }

    func testTakePhrases() {
        let split = TakeFolder.choose(3,from:100,until:55,length:100,over:[[0,1]])
        XCTAssertEqual(split,[[0,1],[55,3]])
        let pick = TakeFolder.choose(2,from:15,until:80,length:100,over:split)
        XCTAssertEqual(pick,[[0,1],[15,2],[80,3]])
        XCTAssertEqual(TakeFolder.choose(1,from:15,until:80,length:100,over:pick),[[0,1],[80,3]])
        XCTAssertEqual(TakeFolder.choose(0,from:-30,until:112,length:100,over:pick),[[0,0]])
        XCTAssertEqual(TakeFolder.choose(0,from:90,until:90,length:100,over:pick),pick)
    }

    func testRipplePreviewKeepsPinsAndClipCuesSeparate() {
        let cues = [
            LabelModel(cueKind: 1, cueMode: 1, id: 1, t0: 60, t1: 60, title: "Chapter"),
            LabelModel(cueKind: 2, cueMode: 2, id: 2, t0: 1.6, t1: 1.65, title: "Clip note"),
            LabelModel(cueKind: 3, id: 3, t0: 1.2, t1: 1.5, title: "Caption"),
            LabelModel(cueKind: 3, id: 4, t0: 1.9, t1: 2.2, title: "Partial"),
            LabelModel(id: 5, t0: 1, t1: 1, title: "At join"),
            LabelModel(id: 6, t0: 4, t1: 4, title: "After")
        ]
        let preview = TimelineCueImpact(cues, start: 1, end: 2)
        XCTAssertEqual(preview.shifted, 2)
        XCTAssertEqual(preview.removed, 1)
        XCTAssertFalse(RippleAction.split.closesGaps)
        XCTAssertFalse(RippleAction.lift.closesGaps)
    }

    func testTemplateRoutingWithoutAutomation() throws {
        let source = #"{"output":2,"sends":[{"bus":1,"pre":true,"gain":-6}]}"#
        let decoder = JSONDecoder()
        let route = try decoder.decode(TrackRoute.self, from: Data(source.utf8))
        XCTAssertEqual(route.output, 2)
        XCTAssertEqual(route.sends, [TrackRoute.Send(bus: 1, pre: true, gain: -6)])
        XCTAssertTrue(route.pan.isEmpty && route.trim.isEmpty && route.space.isEmpty)
        XCTAssertEqual(try decoder.decode(TrackRoute.self, from: JSONEncoder().encode(route)), route)
    }

    func testMixAutomationPass() {
        let base = [[0.0, -1.0], [4.0, 1.0]]
        var pass = AutomationPass()
        for i in 0...200 {
            pass.push(time: 1 + Double(i) * 0.01, value: Double(i) / 100 - 1)
        }
        XCTAssertEqual(pass.samples.count, 2)
        let points = pass.commit(over: base, release: 3, parameter: .pan, fallback: 0)
        for (t, expected) in [(0.5,-0.75),(1.0,-1.0),(2.0,0.0),(3.0,1.0),(3.08,0.54),(3.8,0.9)] {
            XCTAssertEqual(MixerParameter.pan.value(points, at: t, fallback: 0), expected, accuracy: 0.0001)
        }
        let latch = pass.commit(over: base, release: 3.5, parameter: .pan, fallback: 0)
        XCTAssertEqual(MixerParameter.pan.value(latch, at: 3.4, fallback: 0), 1)
    }

    func testLongTranscriptPhraseSearch() {
        let sentence = ["and","I","will","see","what","happens","then","too"]
        var words = [TimelineCue]()
        for n in 0..<48_000 {
            let t = Double(n)/5
            words.append(TimelineCue(title:"[Host] " + sentence[n%8],start:t,end:t+0.16,kind:3))
        }
        let hits = SpeechTranscript.matches(words,query:"I will see what happens then")
        XCTAssertEqual(hits.count, 6000)
        XCTAssertEqual(hits.last?.start,words[47_993].start)
        XCTAssertEqual(hits.last?.end,words[47_998].end)
    }

    func testCancelledTranscriptLookupDiscardsOlderResult() async {
        let words = (0..<800).map { TimelineCue(title:"repeat",start:Double($0),end:Double($0+1),kind:3) }
        let stale = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return SpeechTranscript.matches(words,query:"repeat")
        }
        stale.cancel()
        let hits = await stale.value
        XCTAssertTrue(hits.isEmpty)
        XCTAssertEqual(SpeechTranscript.matches(words,query:"repeat").count,words.count)
    }

    func testLongTranscriptRendersOnlyVisibleCues() {
        var words = [LabelModel]()
        for n in 0..<48_000 {
            let t = Double(n)/5
            words.append(LabelModel(cueKind:3, id:Int64(n), t0:t, t1:t+0.16, title:"Word \(n)"))
        }
        let overview = VisibleCue.layout(words,viewport:0...960,scale:0.1)
        XCTAssertLessThanOrEqual(overview.count, 11)
        XCTAssertEqual(overview.reduce(0) { $0 + $1.count },48_000)
        let end = 9600.0*650
        let detail = VisibleCue.layout(words,viewport:(end-960)...end,scale:650)
        XCTAssertTrue(detail.allSatisfy { $0.count == 1 })
        XCTAssertEqual(detail.last?.title, "Word 47999")
        XCTAssertTrue(zip(detail, detail.dropFirst()).allSatisfy { $0.x+$0.width <= $1.x })
    }

    func testWaveformSyncChoosesSharedChannelAndFindsMixedRates() throws {
        let quiet = [Float](repeating:0,count:48_000)
        var left = quiet, right = quiet, mic = [Float](repeating:0,count:44_100)
        var seed: UInt32 = 777
        for i in left.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            left[i] = Float(seed)/Float(UInt32.max) - 0.5
        }
        right[12_000] = 0.08
        mic[11_025+1_323] = 0.1
        let match = try WaveMatch.matchChannels([left,right],48000,[mic],44100)
        XCTAssertEqual(match.offset,-0.03,accuracy:0.000001)
        XCTAssertEqual(match.anchor,0.25,accuracy:0.000001)
        XCTAssertGreaterThan(match.confidence,0.8)
        var alternate = quiet
        alternate[6_000] = 0.4
        XCTAssertThrowsError(try WaveMatch.matchChannels([right,alternate],48000,[right],48000))
        XCTAssertEqual(WaveMatch.windows(90).map { $0.0 }, [0,72,36])
    }

    func testDriftAndDuckRegeneration() {
        let first = WaveMatch(offset:0.327,confidence:0.95,inverted:false)
        let last = WaveMatch(offset:0.336,confidence:0.9,inverted:false)
        XCTAssertNil(WaveMatch.assess([first,last]).match)
        XCTAssertEqual(WaveMatch.assess([first,first]).match?.offset,0.327)
        var duck = DuckSettings()
        duck.voices = ["Mic"]
        XCTAssertTrue(duck.includes(key:nil,name:"Mic"))
        duck.voiceKeys = ["unique"]
        XCTAssertFalse(duck.includes(key:nil,name:"Mic"))
        XCTAssertTrue(duck.includes(key:"unique",name:"Guest"))
        XCTAssertFalse(duck.includes(key:"other",name:"Mic"))
        duck.detect(SpeechReading(level:[Float](repeating:0,count:100)+[Float](repeating:0.1,count:50)))
        XCTAssertEqual(duck.points[1].time,1.0)
        duck.detect(SpeechReading(level:[Float](repeating:0,count:200)+[Float](repeating:0.1,count:50)))
        XCTAssertTrue(duck.points.allSatisfy { $0.time > 1.7 })
        duck.dips[0].enabled=false
        XCTAssertTrue(duck.points.isEmpty)
    }

    func testSpeechReviewKeepsQuietRepliesAndFindsSecondPhrase() throws {
        var scan = SpeechReading(level: Array(repeating: 0, count: 500))
        let phrase = [Float](repeating: 0.22, count: 48000)
        scan.add(phrase, start: 0, rate: 48000)
        scan.add(phrase, start: 4, rate: 48000)
        scan.add(Array(repeating: 0.009, count: 4410), start: 2.5, rate: 44100)
        let cuts = scan.pauses(threshold: -44, minimum: 0.6, retain: 0.2)
        XCTAssertEqual(cuts.count, 2)
        XCTAssertEqual(cuts[0].end, 2.4, accuracy: 0.0001)
        XCTAssertEqual(cuts[1].start, 2.7, accuracy: 0.0001)
        let raw = #"{"words":[{"word":"take","speaker":"Guest","start":0,"end":0.3},{"word":"two","speaker":"Guest","start":0.3,"end":0.7},{"word":"take","start":2.5,"end":2.8},{"word":"two","start":2.8,"end":3}]}"#
        let hits = SpeechTranscript.matches(try SpeechTranscript.parse(Data(raw.utf8)), query: "Take TWO")
        XCTAssertEqual(hits.map(\.start), [0,2.5])
        XCTAssertTrue(hits[0].title.hasPrefix("[Guest]"))
        XCTAssertThrowsError(try SpeechTranscript.parse(Data("Untimed text".utf8)))
        let captions = try SpeechTranscript.parse(Data("WEBVTT\r\n\r\n00:01.200 --> 00:02.500\r\n<v Alex>Hello\r\nthere\r\n".utf8))
        XCTAssertEqual(captions.first?.title,"[Alex] Hello there")
        XCTAssertEqual(captions.first?.start,1.2)
        let mixed = #"[{"speaker":0,"text":"Once","start":0,"end":0.1},{"speaker_id":0,"text":"more","start":0.1,"end":0.4},{"text":"now","start":0.4,"end":0.6}]"#
        let speech = try SpeechTranscript.parse(Data(mixed.utf8))
        XCTAssertEqual(SpeechTranscript.matches(speech,query:"once   MORE").first?.title,"[0] Once more")
        XCTAssertTrue(SpeechTranscript.matches(speech,query:"more now").isEmpty)
    }

    @MainActor
    func testCommandSearchConflictAndReset() throws {
        let name = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let board = CommandBoard(defaults: prefs)
        let row = StudioCommand(id: "split-cut", group: "Edit", title: "Split Cut Selection",
                                key: StudioBinding("x", [.command,.option]), run: {})
        board.rows = [row, StudioCommand(id: "other", group: "Edit", title: "Split", key: StudioBinding("s"), run: {})]
        XCTAssertTrue(row.contains("cut without closing the gap"))
        XCTAssertNotNil(board.update(row, to: StudioBinding("s")))
        XCTAssertNil(board.update(row, to: StudioBinding("q")))
        XCTAssertEqual(CommandBoard(defaults: prefs).shortcut(row)?.value, "Q")
        board.reset()
        XCTAssertEqual(CommandBoard(defaults: prefs).shortcut(row), row.key)
        let jump = StudioCommand(id: "start", group: "Transport", title: "Jump to Start",
                                 key: StudioBinding("j"), run: {})
        let reverse = StudioCommand(id: "backward", group: "Transport", title: "Shuttle Backward",
                                    key: StudioBinding("j"), run: {})
        board.rows = [jump]
        XCTAssertNil(board.update(jump, to: StudioBinding("q")))
        XCTAssertTrue(board.replacesCurrentDefault(StudioBinding("j")))
        board.rows = [reverse]
        XCTAssertFalse(board.replacesCurrentDefault(StudioBinding("j")))
        XCTAssertNil(board.update(reverse, to: StudioBinding("d")))
        XCTAssertTrue(board.replacesCurrentDefault(StudioBinding("j")))
        XCTAssertNil(board.update(jump, to: nil))
        board.rows = [jump]
        XCTAssertFalse(board.replacesCurrentDefault(StudioBinding("j")))
    }

    func testUnreadableChainsCannotReplaceOrDeleteSavedEffects() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Effect Chains.json")
        let rack = SavedRack(active: true, slots: [.init(pluginId: "eq", name: "EQ", active: false, settings: "{}")])
        var library = EffectChainLibrary(file: file)
        try library.store("Voice", rack: rack)
        let saved = try Data(contentsOf: file)
        let bad = Data("{unfinished".utf8)
        try bad.write(to: file)
        var broken = EffectChainLibrary(file: file)
        XCTAssertNotNil(broken.problem)
        XCTAssertThrowsError(try broken.store("Replacement", rack: rack))
        XCTAssertThrowsError(try library.store("Voice", rack: nil))
        XCTAssertEqual(try Data(contentsOf: file), bad)
        try saved.write(to: file)
        broken.reload()
        XCTAssertNil(broken.problem)
        try broken.store("Bed", rack: rack)
        XCTAssertEqual(EffectChainLibrary(file: file).entries, ["Voice": rack, "Bed": rack])
    }

    func testDeliveryResolvesFilenameAndCodec() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let value = DeliveryPreset(rate: 44100, channels: 1, scope: 1, pattern: "{track} {scope} {rate}")
        let name = value.filename(project: "Song", track: "a/b", label: "Edit", ext: "WAV")
        XCTAssertEqual(name, "a-b Edit 44100.wav")
        try Data().write(to: dir.appendingPathComponent(name))
        XCTAssertEqual(DeliveryPreset.unique(name, in: dir).lastPathComponent, "a-b Edit 44100 2.wav")
        XCTAssertEqual(value.filename(project: "Song", track: "Part {rate}", label: "{track}", ext: "WAV"),
                       "Part {rate} {track} 44100.wav")
        XCTAssertNotNil(value.problem(formats: [], projectRate: 48000))
        let wave = ExportFormatModel(formatId: "WAV", description: "WAV", maxChannels: 2, extensions: ["wav"])
        XCTAssertNil(value.problem(formats: [wave], projectRate: 48000))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        defer { defaults.removeObject(forKey: DeliveryPreset.savedKey) }
        _ = try DeliveryPreset.updateNamed("Narration", value: value, in: defaults)
        XCTAssertEqual(DeliveryPreset.read(DeliveryPreset.savedKey, from: defaults)["Narration"], value)
    }

    func testDeliveryPreservesUnreadableAndUnrelatedPresets() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = DeliveryPreset.savedKey
        let preset = DeliveryPreset(rate: 44100)
        let partial = Data(#"{"Voice":"#.utf8)
        defaults.set(partial, forKey: key)
        XCTAssertThrowsError(try DeliveryPreset.updateNamed("New", value: preset, in: defaults))
        preset.rememberLast(in: defaults)
        XCTAssertEqual(DeliveryPreset.read(DeliveryPreset.lastKey, from: defaults)["last"], preset)
        XCTAssertEqual(defaults.data(forKey: key), partial)
        defaults.set("unknown", forKey: key)
        XCTAssertThrowsError(try DeliveryPreset.updateNamed("Voice", value: nil, in: defaults))
        XCTAssertEqual(defaults.string(forKey: key), "unknown")

        let voice = DeliveryPreset(channels: 1)
        defaults.set(try JSONEncoder().encode(["Voice": voice]), forKey: key)
        XCTAssertEqual(try DeliveryPreset.updateNamed("New", value: preset, in: defaults), ["New": preset, "Voice": voice])
        _ = try DeliveryPreset.updateNamed("New", value: nil, in: defaults)
        XCTAssertEqual(DeliveryPreset.read(key, from: defaults), ["Voice": voice])
    }

    func testQueueReservesGeneratedAndExplicitNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("Take 4.wav"))
        let sources = ["Take", "take 2", "TAKE", "Take", "Take 3"].enumerated().map {
            DeliverySource(id: String($0.offset), label: $0.element, start: 0, end: 1)
        }
        let plan = DeliveryItem.plan(sources: sources, presets: [DeliveryPreset(pattern: "{track}")],
                                     project: "Interview", folder: dir, formats: [])
        XCTAssertEqual(plan.map(\.url.lastPathComponent),
                       ["Take.wav", "take 2.wav", "TAKE 3.wav", "Take 5.wav", "Take 3 2.wav"])
    }

    @MainActor
    func testRecentMediaPreservesPinsWhenRelocated() throws {
        let suite = "RecentMedia-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = RecentLibrary(defaults)
        library.remember(URL(fileURLWithPath: "/one/Episode.aup3"), project: true)
        library.remember(URL(fileURLWithPath: "/two/Episode.aup3"), project: true)
        let item = try XCTUnwrap(library.matches("one", projects: true).first)
        library.pin(item)
        let reopened = RecentLibrary(defaults)
        let first = try XCTUnwrap(reopened.matches("", projects: true).first)
        XCTAssertEqual(first.id, item.id)
        XCTAssertFalse(reopened.relocate(first, to: URL(fileURLWithPath: "/three/Episode.wav")))
        XCTAssertEqual(reopened.matches("", projects: true).first, first)
        XCTAssertTrue(reopened.relocate(first, to: URL(fileURLWithPath: "/three/Episode.aup3")))
        reopened.remember(URL(fileURLWithPath: "/one/Room.wav"), project: false)
        XCTAssertEqual(reopened.matches("", projects: false).count, 1)
        reopened.clear()
        XCTAssertEqual(reopened.items.count, 1)
        XCTAssertEqual(reopened.items.first?.folder, "/three")
        XCTAssertEqual(reopened.items.first?.pinned, true)
    }

    @MainActor
    func testRecordingLocksAudioHistoryButLeavesTextUndoAvailable() throws {
        _ = NSApplication.shared
        let store = StudioStore()
        store.snapshot.canUndo = true
        store.snapshot.canRedo = true
        let rect = NSRect(x: 0, y: 0, width: 240, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: rect)
        editor.allowsUndo = true
        window.contentView = editor
        XCTAssertTrue(window.makeFirstResponder(editor))
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.canUndoAudio || store.canRedoAudio)
        XCTAssertFalse(store.saveProject(saveAs: true))
        XCTAssertTrue(isEditingText(in: window))
        editor.insertText("Cue", replacementRange: NSRange(location: 0, length: 0))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(editor.string, "")
        undo.redo()
        XCTAssertEqual(editor.string, "Cue")
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.canUndoAudio || store.canRedoAudio)
        state.recording_pending = false
        store.updateRecordingState(state) { -1 }
        XCTAssertTrue(store.canUndoAudio && store.canRedoAudio)
    }

    @MainActor
    func testDropoutWarningIsShownOnceAfterRecoveringAudio() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state) { XCTFail("The take is still pending"); return 0 }
        XCTAssertNil(store.errorMessage)
        state.recording_pending = false
        store.updateRecordingState(state) { 4.25 }
        XCTAssertTrue(store.errorMessage?.contains(store.formatTime(4.25)) == true)
        store.errorMessage = nil
        store.updateRecordingState(state) { 4.25 }
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testUnexpectedEndOfInputWarnsOnceAndPrioritizesUnsavedAudio() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_interrupted = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        XCTAssertEqual(store.statusMessage, "Recording interrupted")
        XCTAssertTrue(store.errorMessage?.contains("input") == true)
        store.errorMessage = nil
        store.updateRecordingState(state)
        XCTAssertNil(store.errorMessage)

        state.recording_interrupted = false
        state.recording = true
        store.updateRecordingState(state)
        state.recording = false
        state.recording_interrupted = true
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recordingPending)
        XCTAssertTrue(store.statusMessage.contains("not saved"))
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testRecordingIndicatorAfterWriteFailure() {
        let store = StudioStore()
        var state = AUTransportSnapshot()
        state.recording = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recording)
        state.recording = false
        state.recording_pending = true
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.recording)
        XCTAssertTrue(store.telemetry.recordingPending)
        XCTAssertTrue(store.statusMessage.contains("stopped"))
        state.recording_pending = false
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        XCTAssertFalse(store.statusMessage.contains("not saved"))
        state.recovery_failed = true
        store.updateRecordingState(state)
        XCTAssertTrue(store.telemetry.recoveryFailed)
        XCTAssertFalse(store.telemetry.hasRecordingTake)
        state.recovery_failed = false
        store.updateRecordingState(state)
        XCTAssertFalse(store.telemetry.recoveryFailed)
    }

    func testLinkedBassTreble() {
        var values = ["Bass": 12.0, "Treble": -8, "Gain": 2]
        LinkedBassTreble.adjust(&values, changed: "Link Sliders")
        XCTAssertEqual(values["Gain"], -4)
        values["Treble"] = 8
        LinkedBassTreble.adjust(&values, changed: "Treble")
        XCTAssertEqual(values["Gain"], -10)
        values["Gain"] = -29
        LinkedBassTreble.adjust(&values, changed: "Gain")
        XCTAssertEqual(values["Bass"], 30)
        XCTAssertEqual(values["Treble"], 28)
        values["Gain"] = 22
        LinkedBassTreble.adjust(&values, changed: "Gain")
        XCTAssertEqual(values, ["Gain": 15, "Bass": -30, "Treble": -30])
    }

    @MainActor
    func testWorkspaceRoundTripAndFocus() throws {
        let suite = "StudioWorkspaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.applyWorkspace(.mastering)
        XCTAssertTrue(store.rackTargetMaster)
        store.selectedRackSlotIndex = 3
        store.applyWorkspace(.multitrack)
        XCTAssertFalse(store.rackTargetMaster)
        XCTAssertNil(store.selectedRackSlotIndex)
        store.selectedRackSlotIndex = 2
        store.selectedTrackId = 42
        XCTAssertNil(store.selectedRackSlotIndex)
        store.revealSidebar(.properties)
        store.sidebarWidth = 342
        store.trackHeight = 128
        store.preferredDockHeight = 313
        store.toggleDock()
        store.toggleEditorFocus()
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertFalse(store.dockVisible)
        store.toggleEditorFocus()
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertFalse(store.dockVisible)
        store.saveWorkspace()
        store.applyWorkspace(.mastering)
        XCTAssertEqual(store.activeBottomTab, .analysis)
        XCTAssertTrue(store.dockVisible)
        store.applyWorkspace(.podcast)
        XCTAssertFalse(store.rackTargetMaster)
        XCTAssertEqual(store.activeSidebarTab, .markers)
        let reopened = StudioStore(workspaceDefaults: defaults)
        reopened.restoreWorkspacePreferences()
        XCTAssertEqual(reopened.activeSidebarTab, .properties)
        XCTAssertEqual(reopened.sidebarWidth, 342)
        XCTAssertEqual(reopened.trackHeight, 128)
        XCTAssertEqual(reopened.preferredDockHeight, 313)
        XCTAssertFalse(reopened.dockVisible)
        reopened.switchEditorMode(.waveform)
        reopened.switchEditorMode(.multitrack)
        XCTAssertFalse(reopened.dockVisible)
        reopened.toggleEditorFocus()
        reopened.revealSidebar(.effects)
        XCTAssertFalse(reopened.isEditorFocused)
        XCTAssertTrue(reopened.sidebarVisible)
        reopened.resetWorkspace()
        XCTAssertTrue(reopened.dockVisible)
        XCTAssertNil(reopened.preferredDockHeight)
        XCTAssertEqual(reopened.sidebarWidth, 290)
        let fresh = StudioStore(workspaceDefaults: defaults)
        fresh.restoreWorkspacePreferences()
        XCTAssertTrue(fresh.savedWorkspaces.isEmpty)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 740, preferred: nil), 210)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 900, preferred: nil), 264)
        XCTAssertEqual(WorkspaceLayout.dockHeight(for: 740, preferred: 330), 330)
    }

    @MainActor
    func testNamedWorkspaceAndInspector() throws {
        let suite = "StudioNamedWorkspaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.revealSidebar(.markers)
        store.openInspector()
        store.inspectorWidth = 318
        store.soloInspector = true
        store.snapDivision = .quarter
        store.timeFormat = .samples
        store.followMode = .smooth
        store.spectrogramFftSize = 4096
        store.createWorkspace("  Dialogue  ")
        XCTAssertEqual(store.customWorkspaces, ["Dialogue"])
        XCTAssertNil(store.validWorkspaceName("dialogue"))
        XCTAssertNil(store.validWorkspaceName("multitrack"))
        XCTAssertNil(store.validWorkspaceName("  "))
        store.saveWorkspace()
        store.toggleEditorFocus()
        XCTAssertTrue(store.panelsHidden)
        store.toggleEditorFocus()
        XCTAssertTrue(store.inspectorVisible)
        store.applyWorkspace(.mastering)
        XCTAssertFalse(store.inspectorVisible)
        store.createWorkspace("Mix")
        store.applyCustomWorkspace("Dialogue")
        store.renameWorkspace("Dialogue edit")
        let newSession = StudioStore(workspaceDefaults: defaults)
        newSession.restoreWorkspacePreferences()
        XCTAssertEqual(newSession.workspaceName, "Dialogue edit")
        XCTAssertEqual(newSession.activeSidebarTab, .markers)
        XCTAssertTrue(newSession.inspectorVisible)
        XCTAssertTrue(newSession.sidebarVisible)
        XCTAssertTrue(newSession.soloInspector)
        XCTAssertEqual(newSession.inspectorWidth, 318)
        XCTAssertEqual(newSession.snapDivision, .quarter)
        XCTAssertEqual(newSession.timeFormat, .samples)
        XCTAssertEqual(newSession.followMode, .smooth)
        XCTAssertEqual(newSession.spectrogramFftSize, 4096)
        newSession.resetWorkspace()
        XCTAssertEqual(newSession.customWorkspaces, ["Mix"])
        let reopened = StudioStore(workspaceDefaults: defaults)
        reopened.restoreWorkspacePreferences()
        XCTAssertNil(reopened.customWorkspace)
        XCTAssertFalse(reopened.inspectorVisible)
        reopened.applyCustomWorkspace("Mix")
        XCTAssertTrue(reopened.rackTargetMaster)

        let legacy = #"{"editor":"Multitrack","sidebar":"Inspector","dock":"Mixer","sidebarVisible":true,"dockVisible":false,"spectral":false,"master":false,"sidebarWidth":280,"trackHeight":112,"spectralSplit":0.5}"#
        let old = try JSONDecoder().decode(WorkspaceLayout.self, from: Data(legacy.utf8))
        XCTAssertNil(old.inspectorVisible)
        XCTAssertEqual(old.sidebar, .properties)
    }

    @MainActor
    func testQuietWaveformsFollowZoomWithoutChangingSamples() throws {
        let suite = "WaveformZoomTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioStore(workspaceDefaults: defaults)
        store.snapshot.duration = 10
        store.fitSessionToViewport()
        let samples: [Float] = [-1, 1, 0.8, -0.02, 0.04, 0.015, -0.01, 0.02, 0.01]
        let left = WaveformSliceResult(peaks: samples, revision: 1)
        let right = WaveformSliceResult(peaks: [0,0,0, -0.1,0.01,0.02, 0,0,0], revision: 2)
        let visible = 0.34..<1.0
        func scale() -> Float {
            store.waveformMagnification.scale(zoom: store.timelineMagnification,
                                              left: left, right: right, visible: visible)
        }
        XCTAssertEqual(store.waveformMagnification, .automatic)
        XCTAssertEqual(scale(), 1)
        store.zoom(by: 2)
        XCTAssertEqual(scale(), 3)
        store.zoom(by: 12)
        XCTAssertEqual(scale(), 9, accuracy: 0.001)
        XCTAssertEqual(WaveformMagnification.automatic.scale(zoom: 20, left: left, right: right), 1)
        store.waveformMagnification = .original
        XCTAssertEqual(scale(), 1)
        XCTAssertEqual(StudioStore(workspaceDefaults: defaults).waveformMagnification, .original)
        store.waveformMagnification = .fit
        store.fitSessionToViewport()
        XCTAssertEqual(scale(), 9, accuracy: 0.001)
        XCTAssertEqual(WaveformMagnification.fit.scale(zoom: 1, left: left, right: nil, visible: visible), 22.5, accuracy: 0.001)
        for (peak, expected) in [(Float.zero, Float(1)), (0.0001, 64), (0.97, 1)] {
            let mono = WaveformSliceResult(peaks: [-peak,peak,0], revision: 3)
            XCTAssertEqual(WaveformMagnification.fit.scale(zoom: 1, left: mono, right: nil), expected)
        }
        XCTAssertEqual(WaveformMagnification.decibelLabel(1, scale: 10), "-20")
        XCTAssertEqual(WaveformMagnification.decibelLabel(-0.5, scale: 10), "-26")
        XCTAssertEqual(WaveformMagnification.decibelLabel(0, scale: 10), "−∞")
        XCTAssertEqual(left.peaks, samples)
    }

    @MainActor
    func testWaveformSliderAnchorsAtPlayheadIndependentlyOfSpeed() {
        let store = StudioStore()
        store.snapshot.duration = 10
        store.switchEditorMode(.waveform)
        store.telemetry.speed = 1.44
        store.telemetry.playhead = 6
        let initialTimelineScale = store.pixelsPerSecond
        for zoom in [2.0, 15.5, 2000, 8, 1] {
            store.setWaveformZoom(span: 1 / zoom)
            XCTAssertEqual(store.waveformTimeZoom, zoom, accuracy: 1e-8)
            XCTAssertEqual(store.waveformViewStartFrac + 0.6 / zoom, 0.6, accuracy: 1e-8)
            XCTAssertEqual(store.pixelsPerSecond, initialTimelineScale)
            XCTAssertEqual(store.telemetry.speed, 1.44)
        }
        XCTAssertEqual(store.waveformViewStartFrac, 0, accuracy: 1e-8)
        XCTAssertEqual(store.waveformViewEndFrac, 1, accuracy: 1e-8)
        store.snapshot.duration = 3600
        store.snapshot.sampleRate = 48000
        store.setWaveformZoom(span: 0)
        XCTAssertEqual(3600 * 48000 / store.waveformTimeZoom, 256, accuracy: 1e-4)
    }

    @MainActor
    func testEditorGridAndTimeDisplay() {
        let store = StudioStore()
        store.snapshot.tempo = 120
        store.timeFormat = .bars
        XCTAssertEqual(store.formatTime(0), "001:1:000")
        XCTAssertEqual(store.formatTime(0, duration: true), "000:0:000")
        XCTAssertEqual(store.formatTime(2, duration: true), "001:0:000")
        store.snapshot.timeSigUpper = 6
        store.snapshot.timeSigLower = 8
        XCTAssertEqual(store.formatTime(1.5, duration: true), "001:0:000")
        XCTAssertEqual(store.snappedTime(0.39), 0.5)
        store.snapDivision = .sixteenth
        XCTAssertEqual(store.snappedTime(0.39), 0.375)
        XCTAssertEqual(store.snappedTime(0.39, bypass: true), 0.39)
        XCTAssertTrue(store.snapEnabled)
        store.snapEnabled = false
        XCTAssertEqual(store.snappedTime(0.39), 0.39)
        XCTAssertEqual(store.snappedTime(-2), 0)
        store.snapshot.duration = 10
        store.fitSessionToViewport()
        store.updateTimelineWidth(648)
        XCTAssertEqual(store.pixelsPerSecond, 60)
        store.pixelsPerSecond = 120
        store.updateTimelineWidth(850)
        XCTAssertEqual(store.pixelsPerSecond, 120)
        store.updateTimelineWidth(214)
        store.snapshot.selection = SelectionModel(t0: 2, t1: 6)
        store.zoomToSelection()
        XCTAssertLessThan(store.pixelsPerSecond * 4, store.lastViewportWidth)
        store.switchEditorMode(.waveform)
        store.snapshot.selection = SelectionModel(t0: 9.9999, t1: 10)
        store.zoomToSelection()
        XCTAssertEqual(store.waveformViewEndFrac, 1)
        XCTAssertEqual(store.waveformViewStartFrac, 0.9995, accuracy: 1e-8)
        store.switchEditorMode(.waveform)
        XCTAssertEqual(store.waveformViewStartFrac, 0.9995, accuracy: 1e-8)
    }

    func testSpectralMarqueeBounds() {
        XCTAssertEqual(SelectionModel.spectralBounds(0.8, 0.3, height: 200), 0.3...0.8)
        for y in [-1.0, 0, 0.4, 1, 2] {
            let bounds = SelectionModel.spectralBounds(y, y, height: 200)
            XCTAssertGreaterThanOrEqual(bounds.lowerBound, 0)
            XCTAssertLessThanOrEqual(bounds.upperBound, 1)
            XCTAssertEqual(bounds.upperBound - bounds.lowerBound, 0.01, accuracy: 1e-9)
        }
    }

    @MainActor
    func testEditorCommands() async throws {
        // The engine is process-wide. Run the command sequence in a single
        // isolated session, without starting the application or audio devices.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldHome = ProcessInfo.processInfo.environment
        for key in ["HOME", "CFFIXED_USER_HOME"] { setenv(key, dir.path, 1) }
        defer {
            for key in ["HOME", "CFFIXED_USER_HOME"] {
                if let value = oldHome[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("share/nyquist-runtime").path))
        XCTAssertTrue(au_engine_init(root.appendingPathComponent("share").path))
        defer { au_engine_shutdown() }
        let store = StudioStore()
        do {
            let name = UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { preferences.removePersistentDomain(forName: name) }
            let first = StudioStore(workspaceDefaults: preferences)
            let chosen = MetronomeSettings(enabled: false, recordingOnly: true, bars: 1, level: -16)
            first.applyMetronome(chosen)
            let restored = StudioStore(workspaceDefaults: preferences)
            restored.loadMetronome()
            XCTAssertEqual(restored.metronome, chosen)
            XCTAssertEqual(chosen.countDuration(tempo: 120, beats: 4, unit: 4), 2)
            XCTAssertEqual(chosen.countDuration(tempo: 120, beats: 6, unit: 8), 1.5)
            var transport = AUTransportSnapshot()
            transport.count_in_seconds = 1.2
            transport.recording = true
            restored.updateRecordingState(transport)
            XCTAssertEqual(restored.telemetry.countInSeconds, 2)
            transport.recording = false
            restored.updateRecordingState(transport)
            XCTAssertEqual(restored.telemetry.countInSeconds, 0)
            restored.applyMetronome(.init())
        }
        // An idle server must not attempt to open a Keychain on first launch.
        XCTAssertTrue(store.localMCPServer.authToken.isEmpty)
        store.reloadCatalogs()
        XCTAssertEqual(store.effects.first { $0.id == "builtin:Tone" }?.effectType, 1)
        XCTAssertEqual(store.effects.first { $0.id == "builtin:Amplify" }?.effectType, 2)
        XCTAssertEqual(store.effects.first { $0.id == "nyquist:rms" }?.effectType, 3)
        do {
            XCTAssertTrue(au_project_new(48000))
            _ = au_track_add_wave("First", 1, 48000)
            _ = au_track_add_wave("Pair", 2, 48000)
            _ = au_track_add_wave("Last", 1, 48000)
            store.refreshSnapshot()
            let lanes = store.snapshot.tracks
            for lane in lanes { store.toggleArm(lane) }
            let patch = store.armedInputs
            XCTAssertEqual(patch.map(\.first), [0,1,3])
            XCTAssertTrue(InputAssignment.ready(patch, inputs: 4, tracks: lanes))
            XCTAssertFalse(InputAssignment.ready(patch, inputs: 3, tracks: lanes))
            store.setRecordInputs(patch)
            store.toggleArm(lanes[1])
            XCTAssertEqual(store.armedInputs.map(\.first), [0,3])
            store.toggleArm(lanes[1])
            XCTAssertEqual(store.armedInputs.map(\.first), [0,3,1])
            store.setRecordInputs([])
            XCTAssertTrue(au_project_new(48000))
            _ = au_track_add_wave("Dialogue", 1, 48000)
            store.refreshSnapshot()
            let before = store.snapshot.historyIndex
            var plan = MixPlan(store.snapshot)
            plan.addBus(room: false)
            plan.addBus(room: true)
            plan.tracks[0].route.output = 1
            plan.tracks[0].route.sends = [.init(bus: 2)]
            plan.tracks[0].route.pan = [[0,-1],[2,1]]
            plan.tracks[0].route.space = [[0,0],[1,0.25]]
            XCTAssertTrue(au_mix_configure(try XCTUnwrap(plan.json), false, 0, 0))
            store.refreshSnapshot()
            XCTAssertEqual(store.snapshot.historyIndex, before + 1)
            XCTAssertEqual(MixPlan(store.snapshot), plan)
            plan.buses[0].output = 2
            XCTAssertTrue(plan.leadsTo(1, 2))
            plan.buses[1].output = 1
            XCTAssertFalse(plan.valid)
            plan.removeBus(1)
            XCTAssertTrue(plan.valid)
            XCTAssertEqual(plan.tracks[0].route.output, 0)
            XCTAssertTrue(au_history_undo())
            store.refreshSnapshot()
            XCTAssertTrue(MixPlan(store.snapshot).buses.isEmpty)
            XCTAssertEqual(MixPlan(store.snapshot).tracks[0].route, TrackRoute())
            XCTAssertTrue(au_project_new(48000))
            let tid = au_track_add_wave("Review", 1, 48000)
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone",tid,0,2,-1,-1,#"{"Amplitude":0.01}"#))
            store.refreshSnapshot()
            let t = try XCTUnwrap(store.snapshot.tracks.first)
            let c = try XCTUnwrap(t.clips?.first)
            let r = try XCTUnwrap(AudioRegion(track:t,clip:c,projectRate:48000,from:0,to:2))
            var fixture = [Float](repeating:0,count:96000)
            fixture[12000] = 0.8
            fixture[34000] = -0.8
            for i in 65000..<65012 { fixture[i] = 1 }
            try ClipPatch.apply([ClipPatch(r,first:0,samples:fixture)],title:"Review fixture")
            store.refreshSnapshot()
            let track = try XCTUnwrap(store.snapshot.tracks.first)
            let (list,_) = try await RepairReview.scan(track,rate:48000,selection:nil,sensitivity:0.5) { _ in }
            let chosen = list.filter { $0.event.first != 34000 && ($0.event.kind == .click || $0.event.kind == .clip) }
            XCTAssertEqual(chosen.map(\.event.first),[12000,65000])
            XCTAssertTrue(chosen.allSatisfy { $0.cue.kind == 4 })
            let guarded = try await RepairReview.render(chosen,strength:1,ignoring:[chosen[0]])
            XCTAssertEqual(guarded.count,1)
            XCTAssertLessThanOrEqual(guarded[0].first,65000)
            XCTAssertGreaterThan(guarded[0].first,12000)
            let patches = try await RepairReview.render(chosen,strength:1)
            XCTAssertEqual(patches.count,2)
            try ClipPatch.apply(patches,title:"Repair two defects")
            let edited = try r.read(0,frames:r.frames).0
            XCTAssertEqual(edited[12000],0)
            XCTAssertEqual(edited[34000],fixture[34000])
            XCTAssertNotEqual(edited[65005],fixture[65005])
            XCTAssertTrue(au_history_undo())
            store.refreshSnapshot()
            let restored = try XCTUnwrap(store.snapshot.tracks.first)
            let original = try XCTUnwrap(AudioRegion(track:restored,clip:try XCTUnwrap(restored.clips?.first),projectRate:48000,from:0,to:2))
            XCTAssertEqual(try original.read(0,frames:r.frames).0,fixture)
        }
        if ProcessInfo.processInfo.environment["STUDIO_TEST_NATIVE_AU"] == "1" {
            _ = NSApplication.shared
            let unit = try XCTUnwrap(store.effects.first {
                $0.family == "AudioUnit" && $0.name.contains("AUDelay") && $0.realtime
            })
            XCTAssertTrue(au_project_new(48000))
            XCTAssertEqual(au_rtfx_add(-1, unit.id), 0)
            XCTAssertGreaterThanOrEqual(au_track_add_wave("Redo", 1, 48000), 0)
            XCTAssertTrue(au_history_undo())
            var w: Int32 = 0, h: Int32 = 0
            let view = try XCTUnwrap(au_plugin_ui_create_realtime_view(-1, 0, &w, &h))
            XCTAssertTrue(au_plugin_ui_commit_realtime_view(view, -1, 0))
            au_plugin_ui_destroy_view(view)
            XCTAssertTrue(au_history_redo())
            XCTAssertTrue(au_project_new(48000))
        }
        do {
            XCTAssertTrue(au_project_new(48000))
            store.resetWorkspaceUIState()
            store.rackTargetMaster = false
            let first = au_document_current()
            let recent = dir.appendingPathComponent("Recent.aup3")
            XCTAssertGreaterThanOrEqual(au_track_add_wave("Recent voice",1,48000),0)
            XCTAssertTrue(au_project_save_as(recent.path))
            XCTAssertTrue(au_project_new(48000))
            let source = au_track_add_wave("Reading", 1, 48000)
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", source, 0, 2, -1, -1, "{}"))
            XCTAssertTrue(au_track_set_selected(source, true))
            XCTAssertTrue(au_selection_set(0.25, 0.75, -1, -1))
            XCTAssertTrue(au_edit_copy(0.25, 0.75))
            XCTAssertTrue(store.refreshSnapshot())
            store.switchEditorMode(.waveform)
            store.waveformViewStartFrac = 0.125
            store.waveformViewEndFrac = 0.5
            store.mediaPool = [MediaPoolItem(url: dir.appendingPathComponent("Reading.wav"))]
            XCTAssertTrue(store.openInTab(recent))
            XCTAssertTrue(store.mediaPool.isEmpty)
            XCTAssertEqual(store.snapshot.tracks.first?.name, "Recent voice")
            XCTAssertTrue(store.activateDocument(first, discard: true))
            XCTAssertEqual(store.mediaPool.first?.url.lastPathComponent, "Reading.wav")
            XCTAssertEqual(store.selectedTrackId, source)
            XCTAssertEqual(store.snapshot.selection.t0, 0.25)
            XCTAssertTrue(store.snapshot.dirty)
            store.pasteToNew()
            let second = store.currentDocument
            XCTAssertNotEqual(second, first)
            XCTAssertEqual(store.snapshot.duration, 0.5, accuracy: 0.00005)
            XCTAssertEqual(store.waveformTimeZoom, 1)
            store.waveformViewEndFrac = 0.25
            XCTAssertTrue(store.activateDocument(first))
            XCTAssertEqual(store.waveformViewStartFrac, 0.125)
            XCTAssertEqual(store.snapshot.selection.t0, 0.25)
            // A gap, or an explicit deselection, must survive switching away.
            // Re-selecting the first clip here would target a different edit.
            store.selectedClipId = nil
            store.suspendGroups = true
            store.rackTargetMaster = true
            store.selectionAnchor = 0.75
            XCTAssertTrue(store.activateDocument(second))
            XCTAssertFalse(store.suspendGroups)
            XCTAssertFalse(store.rackTargetMaster)
            XCTAssertTrue(store.activateDocument(first))
            XCTAssertEqual(store.selectedTrackId, source)
            XCTAssertNil(store.selectedClipId)
            XCTAssertTrue(store.suspendGroups)
            XCTAssertTrue(store.rackTargetMaster)
            XCTAssertEqual(store.selectionAnchor, 0.75)
            XCTAssertTrue(store.setTrackSelected(source, selected: false))
            XCTAssertTrue(store.activateDocument(second))
            XCTAssertTrue(store.activateDocument(first))
            XCTAssertNil(store.selectedTrackId)
            XCTAssertFalse(store.snapshot.tracks.contains(where: { $0.selected }))
            store.selectOnlyWaveTrack(source)
            store.documentShelf.folder = dir.appendingPathComponent("versions")
            try store.documentShelf.save(store, name: "Natural", template: false, intro: nil)
            let entry = try XCTUnwrap(store.documentShelf.entries().first)
            XCTAssertEqual(entry.name, "Natural")
            let clipEnd = MatchedPlayer.end(start:0.25,selectionEnd:0.75,current:store.snapshot.duration,
                                            saved:entry.duration)
            XCTAssertEqual(clipEnd,0.75)
            let original = try MatchedPlayer(start:0.25,end:clipEnd,mono:false)
            let folded = try MatchedPlayer(start:0.25,end:clipEnd,mono:true)
            XCTAssertEqual(original.player.duration,0.5,accuracy:1.0/48000)
            XCTAssertEqual(folded.player.duration,original.player.duration,accuracy:1.0/48000)
            XCTAssertEqual(folded.rms,original.rms,accuracy:0.000001)
            let dimmed = MatchedPlayer.levels(original.rms,original.rms*2,dim:true)
            XCTAssertEqual(dimmed.0,0.1)
            XCTAssertEqual(dimmed.1,0.05)
            try store.documentShelf.remove(entry)
            XCTAssertTrue(try store.documentShelf.entries().isEmpty)
            XCTAssertTrue(store.activateDocument(second, discard: true))
            XCTAssertEqual(store.waveformTimeZoom, 4)
            XCTAssertTrue(au_history_undo())
            XCTAssertTrue(store.refreshSnapshot())
            XCTAssertTrue(store.snapshot.tracks.isEmpty)
            XCTAssertTrue(au_project_new(48000))
            store.resetWorkspaceUIState()
            store.switchEditorMode(.multitrack)
        }
        let lowPass = store.getEffectParams(pluginId: "nyquist:lowpass")
        XCTAssertEqual(lowPass.params?.first?.numericText, true)
        XCTAssertEqual(lowPass.params?.last?.options?.count, 5)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.realtimeRackTargetId)
        store.rackTargetMaster = true
        XCTAssertEqual(store.realtimeRackTargetId, -1)
        store.rackTargetMaster = false
        store.seek(to: 1.125)
        XCTAssertTrue(store.applyEffect(pluginId: "builtin:Tone", paramsJson: #"{"__duration":0.25}"#))
        let generated = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(generated.start, 1.125, accuracy: 1e-6)
        XCTAssertEqual(generated.duration, 0.25, accuracy: 1e-6)
        let audio = try XCTUnwrap(store.snapshot.tracks.first?.id)
        let local = store.localMCPServer
        local.autoStartOnLaunch = false
        local.attach(store: store)
        let invalid = local.executeTool(name: "audacity_analyze_spectrum", args: ["fftSize": Int64.max])
        XCTAssertFalse(invalid.0)
        XCTAssertTrue(invalid.1.contains("fftSize"))
        let mix = dir.appendingPathComponent("Mix.wav")
        let export: [String: Any] = ["mode": "full_mix", "path": mix.path, "channels": NSNull()]
        let rendered = local.executeTool(name: "audacity_export_audio", args: export)
        XCTAssertTrue(rendered.0, rendered.1)
        let original = try Data(contentsOf: mix)
        XCTAssertFalse(local.executeTool(name: "audacity_export_audio", args: export).0)
        XCTAssertFalse(local.executeTool(name: "audacity_export_audio", args: ["mode": "selection", "path": mix.path]).0)
        XCTAssertEqual(try Data(contentsOf: mix), original)
        XCTAssertTrue(local.executeTool(name: "audacity_edit_track",
                                        args: ["operation": "select", "trackId": NSNull(), "value": true]).0)
        let shelves = try XCTUnwrap(store.getEffectParams(pluginId: "builtin:Bass and Treble").params)
        XCTAssertTrue(shelves.contains(where: { $0.key == "Link Sliders" && $0.type == "bool" }))
        for (t, gain) in [(1.125, 1.0), (1.25, 0.25), (1.375, 1.0)] {
            store.setEnvelopePoint(trackId: audio, clipId: generated.id, time: t, gain: gain)
        }
        let automated = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        let drag = automated.envelopeDragTime(automated.envelope[1], to: 1.375, rate: 48000)
        store.moveEnvelopePoint(trackId: audio, clipId: generated.id, index: 1, time: 1.375, gain: 3.98)
        let moved = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(moved.envelope[1].val, 3.98, accuracy: 0.001)
        XCTAssertEqual(moved.envelope.count, 3)
        XCTAssertEqual(moved.envelope[1].t, drag, accuracy: 1e-9)
        XCTAssertEqual(moved.envelope.last?.val, 1)
        store.undo()
        XCTAssertTrue(au_clip_trim_left(audio, generated.id, 1.1875))
        XCTAssertTrue(au_clip_trim_right(audio, generated.id, 1.3125))
        XCTAssertTrue(store.refreshSnapshot())
        let trimmed = try XCTUnwrap(store.snapshot.tracks.first?.clips?.first)
        XCTAssertEqual(trimmed.visibleEnvelope.map(\.index), [1])
        XCTAssertEqual(try XCTUnwrap(trimmed.envelopeStartGain), 0.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(trimmed.envelopeEndGain), 0.5, accuracy: 1e-6)
        for _ in 0..<5 { store.undo() }
        store.undo()
        XCTAssertTrue(store.snapshot.tracks.isEmpty)
        let formats = try XCTUnwrap(au_export_formats_json())
        let options = try JSONDecoder().decode([ExportFormatModel].self, from: Data(String(cString: formats).utf8))
        au_engine_free_string(formats)
        let opus = try XCTUnwrap(options.first { $0.formatId == "Opus" })
        XCTAssertEqual(opus.availableRates(projectRate: 44100), [8000, 12000, 16000, 24000, 48000])
        XCTAssertTrue(options.allSatisfy { $0.extensions.first?.isEmpty == false })
        XCTAssertEqual(Set(options.map(\.formatId)).count, options.count)
        XCTAssertTrue(au_project_new(48000))
        for i in 0..<6 {
            let id = au_track_add_wave("Stem \(i+1)", 1, 48000)
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, i == 0 ? 1 : 0.5, -1, -1, "{\"Amplitude\":0.08}"))
        }
        let notes = au_track_add_label("Chapters")
        XCTAssertGreaterThanOrEqual(au_label_add(notes, 0, 0, "One"), 0)
        XCTAssertGreaterThanOrEqual(au_label_add(notes, 0.5, 0.5, "Two"), 0)
        XCTAssertTrue(store.refreshSnapshot())
        var annotated = store.snapshot
        let labels = try XCTUnwrap(annotated.tracks.last?.labels)
        var chapters = labels.map { m in var cue = m; cue.cueKind = 1; return cue }
        for kind in [0, 2, 3, 4] {
            var aside = labels[0]
            aside.t0 = 0.25
            aside.t1 = kind == 0 ? 0.25 : 0.4
            aside.cueKind = kind
            chapters.append(aside)
        }
        annotated.tracks[6].labels = chapters
        let sources = DeliverySource.sources(in: annotated).filter { $0.id != "selection" }
        XCTAssertEqual(sources.suffix(2).map(\.end), [0.5, 1])
        annotated.tracks[0].clips?[0].muted = true
        XCTAssertEqual(DeliverySource.sources(in: annotated).first?.end, 0.5)
        var queue = DeliveryItem.plan(sources: sources, presets: [DeliveryPreset()], project: "Print",
                                     folder: dir, formats: options)
        XCTAssertEqual(queue.count, 9)
        XCTAssertEqual(Set(queue.map(\.url)).count, 9)
        let blocked = queue[3].url
        let sentinel = Data("existing".utf8)
        try sentinel.write(to: blocked)
        for i in queue.indices { queue[i].render() }
        XCTAssertEqual(queue.filter(\.complete).count, 8)
        XCTAssertEqual(try Data(contentsOf: blocked), sentinel)
        let initialCopies = try queue.map { try Data(contentsOf: $0.url) }
        queue[3].url = DeliveryPreset.unique(blocked.lastPathComponent, in: dir)
        for i in queue.indices { queue[i].render() }
        XCTAssertTrue(queue.allSatisfy(\.complete))
        for i in queue.indices where i != 3 {
            XCTAssertEqual(try Data(contentsOf: queue[i].url), initialCopies[i])
        }
        let sizes = try queue.filter { $0.source.track != nil }.map { try Data(contentsOf: $0.url).count }
        XCTAssertEqual(Set(sizes).count, 1)
        XCTAssertTrue(au_project_new(48000))
        let first = au_track_add_wave("First", 1, 48000)
        let second = au_track_add_wave("Second", 1, 48000)
        for id in [first, second] {
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 1, -1, -1, "{}"))
        }
        XCTAssertTrue(store.refreshSnapshot())
        let firstLane = try XCTUnwrap(store.snapshot.tracks.first { $0.id == first })
        let part = try XCTUnwrap(firstLane.clips?.first)
        store.renameClip(firstLane, part, to: "Vocal pickup")
        store.setClipColor(firstLane, part, to: 2)
        store.setTrackColor(first, colorIndex: 6)
        XCTAssertEqual(store.snapshot.tracks.first?.clips?.first?.colorIndex, 2)
        store.setClipColor(firstLane, part, to: -1)
        XCTAssertEqual(store.snapshot.tracks.first?.clips?.first?.colorIndex, 6)
        store.selectOnlyWaveTrack(first)
        store.reorderTrack(first, to: 1)
        XCTAssertEqual(store.snapshot.tracks.last?.id, first)
        XCTAssertEqual(store.selectedTrackId, first)
        store.reorderTrack(first, to: 0)
        store.nudgeUnit = .ten
        store.nudge(firstLane, part, by: 1)
        XCTAssertEqual(store.selectedClip?.start ?? -1, 0.01, accuracy: 1e-9)
        store.placeClip(firstLane, try XCTUnwrap(store.selectedClip), at: 0)
        store.setSoloTracks([first, second])
        XCTAssertEqual(Set(store.soloedTracks), [first, second])
        store.setSoloTracks([])
        XCTAssertTrue(store.soloedTracks.isEmpty)
        XCTAssertTrue(au_track_set_selected(first, false))
        XCTAssertTrue(au_track_set_selected(second, true))
        let file = dir.appendingPathComponent("Session.aup3").path
        XCTAssertTrue(au_project_save_as(file))
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_project_open(file))
        XCTAssertTrue(store.refreshSnapshot())
        let target = try XCTUnwrap(store.snapshot.tracks.last)
        XCTAssertEqual(store.snapshot.tracks.first?.clips?.first?.name, "Vocal pickup")
        XCTAssertEqual(store.snapshot.tracks.first?.clips?.first?.inheritsTrackColor, true)
        XCTAssertTrue(target.selected)
        XCTAssertEqual(store.selectedTrackId, target.id)
        XCTAssertEqual(store.selectedClipId, target.clips?.first?.id)
        XCTAssertEqual(store.realtimeRackTargetId, target.id)
        XCTAssertTrue(store.setTrackSelected(target.id, selected: false))
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.selectedTrack)
        XCTAssertNil(store.realtimeRackTargetId)
        XCTAssertFalse(store.snapshot.tracks.contains(where: \.selected))
        store.selectOnlyWaveTrack(target.id)
        XCTAssertFalse(store.snapshot.canUndo)
        let metadata = ["Artist": "Ana", "Custom tag": "🎵"]
        XCTAssertTrue(store.saveMetadata(metadata))
        XCTAssertTrue(store.snapshot.dirty)
        XCTAssertEqual(store.metadataTags(), metadata)
        XCTAssertFalse(store.saveMetadata(["Artist": "Ana", "ARTIST": "Bob"]))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.metadataTags(), metadata)
        store.undo()
        XCTAssertFalse(store.snapshot.dirty)
        XCTAssertEqual(store.metadataTags(), [:])
        store.setTrackPan(target.id, pan: 0)
        XCTAssertFalse(store.snapshot.dirty)
        XCTAssertFalse(store.snapshot.canUndo)
        store.setTrackPan(target.id, pan: 0.5)
        XCTAssertTrue(store.snapshot.canUndo)
        XCTAssertTrue(store.snapshot.dirty)
        store.undo()
        XCTAssertTrue(store.snapshot.canRedo)
        store.toggleMute(target.id)
        XCTAssertFalse(store.snapshot.canRedo)
        XCTAssertEqual(store.snapshot.history.last?.label, "Mute")
        store.selectOnlyWaveTrack(target.id)
        store.setSelection(t0: 0.5, t1: 0.5 + 1.0 / 48000)
        XCTAssertTrue(store.snapshot.selection.hasTimeRange)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.snapshot.tracks[0].clips?.first?.duration, 1)
        XCTAssertEqual(try XCTUnwrap(store.snapshot.tracks[1].clips?.last?.end) * 48000, 47999, accuracy: 0.01)

        // Half the first display column covers a constant signal. The other
        // half falls on the next (silent) source column in the tile cache.
        let raw = dir.appendingPathComponent("Pulse.f32")
        try [Float](repeating: 0.5, count: 32).withUnsafeBytes { try Data($0).write(to: raw) }
        XCTAssertTrue(au_project_new(8192))
        XCTAssertTrue(au_import_raw(raw.path, 1, 8192, 32, true, false, 0))
        XCTAssertTrue(store.refreshSnapshot(invalidateWaveforms: true))
        let track = try XCTUnwrap(store.selectedTrack)
        // A view may request its last snapshot during a track change. A
        // successful retry must replace the failed read's blank Metal buffer.
        let pulse = try XCTUnwrap(track.clips?.first)
        XCTAssertTrue(au_track_delete(track.id))
        let unavailable = store.fetchWaveformSlice(trackId: track.id, clip: pulse, channel: 0, columns: 16)
        let missingTrack = store.fetchTrackWaveformSlice(track: track, channel: 0, t0: 0, t1: pulse.end, columns: 16)
        let missingSpectrum = store.fetchSpectrogramSlice(trackId: track.id, clip: pulse,
            t0: 0, t1: pulse.end, width: 16, height: 32)
        XCTAssertTrue(au_history_undo())
        let restored = store.fetchWaveformSlice(trackId: track.id, clip: pulse, channel: 0, columns: 16)
        let restoredTrack = store.fetchTrackWaveformSlice(track: track, channel: 0, t0: 0, t1: pulse.end, columns: 16)
        let restoredSpectrum = store.fetchSpectrogramSlice(trackId: track.id, clip: pulse,
            t0: 0, t1: pulse.end, width: 16, height: 32)
        XCTAssertEqual(missingSpectrum.revision, 0)
        XCTAssertNotEqual(restoredSpectrum.revision, 0)
        XCTAssertNotEqual(unavailable.peaks, restored.peaks)
        XCTAssertNotEqual(unavailable.revision, restored.revision)
        XCTAssertNotEqual(missingTrack.peaks, restoredTrack.peaks)
        XCTAssertNotEqual(missingTrack.revision, restoredTrack.revision)
        let slice = store.tileCache.trackWaveformSlice(track: track, channel: 0, t0: 1.0 / 512,
            t1: 33.0 / 512, targetColumns: 16, generation: 1)
        XCTAssertEqual(slice.peaks.count, 48)
        XCTAssertEqual(try XCTUnwrap(slice.peaks.dropFirst(2).first), 0.5 / sqrt(2), accuracy: 1e-6)

        let input = dir.appendingPathComponent("Voice 🎵.wav")
        XCTAssertTrue(au_export_audio(input.path, "WAV", 8192, 1, false, 0, 0, nil))
        let batch = #"[{"command":"builtin:Invert"},{"command":"ExportWAV"}]"#
        // Undo advances the clip version. Capture the current state for the batch test.
        XCTAssertTrue(store.refreshSnapshot())
        let tracksBeforeBatch = store.snapshot.tracks
        let before = store.snapshot.historyIndex
        XCTAssertTrue(store.runMacroSteps(batch, batchFile: "").first?.hasPrefix("FAILED") == true)
        let messages = store.runMacroSteps(batch, batchFile: input.path)
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.allSatisfy { $0.hasPrefix("OK") })
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.snapshot.historyIndex, before)
        XCTAssertEqual(store.snapshot.tracks, tracksBeforeBatch)
        XCTAssertTrue(au_project_new(48000))
        XCTAssertTrue(au_import_file(dir.appendingPathComponent("Voice 🎵_processed.wav").path, -1, 0))
        XCTAssertTrue(store.refreshSnapshot())
        let processed = try XCTUnwrap(store.selectedTrack)
        XCTAssertEqual(processed.sampleRate, 8192)
        XCTAssertEqual(processed.channels, 1)
        var peaks = [Float](repeating: 0, count: 3)
        XCTAssertTrue(au_waveform_get_track_peaks(processed.id, 0, 0, 32.0 / 8192, 1, &peaks))
        XCTAssertEqual(peaks[0], -0.5, accuracy: 0.001)
        store.mixAndRender(replaceOriginals: false)
        XCTAssertEqual(store.snapshot.tracks.count, 2)
        XCTAssertEqual(store.selectedTrackId, store.snapshot.tracks.last?.id)
        XCTAssertFalse(store.snapshot.tracks[0].selected)
        store.undo()
        XCTAssertEqual(store.selectedTrackId, processed.id)

        // The normal Delete command on a frequency box must preserve timing,
        // unaffected frequencies, other tracks and the ability to undo.
        XCTAssertTrue(au_project_new(48000))
        let whistle = au_track_add_wave("Whistle", 1, 48000)
        let backing = au_track_add_wave("Backing", 1, 48000)
        for id in [whistle, backing] {
            XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 3, -1, -1,
                                                   #"{"Frequency":2290,"Amplitude":0.4}"#))
        }
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(whistle)
        func rms(_ track: Int64, _ start: Double) -> Float {
            var values = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(track, 0, start, start + 0.5, 1, &values))
            return values[2]
        }
        let originalRMS = rms(whistle, 1.25)
        XCTAssertEqual(originalRMS, 0.4 / sqrt(2), accuracy: 0.001)
        store.setSelection(t0: 2, t1: 1, f0: 2090, f1: 2500)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.selectedTrack?.clips?.first?.duration ?? 0, 3, accuracy: 0.0001)
        XCTAssertLessThan(rms(whistle, 1.25), 0.02)
        XCTAssertEqual(rms(whistle, 0.25), originalRMS, accuracy: 0.001)
        XCTAssertEqual(rms(backing, 1.25), originalRMS, accuracy: 0.001)
        store.undo()
        XCTAssertEqual(rms(whistle, 1.25), originalRMS, accuracy: 0.001)
        store.redo()
        XCTAssertLessThan(rms(whistle, 1.25), 0.02)
        store.undo()
        store.setSelection(t0: 1, t1: 2, f0: 5000, f1: 6000)
        store.deleteSelectionOrSelectedClip(ripple: false)
        XCTAssertEqual(rms(whistle, 1.25), originalRMS, accuracy: 0.002)
        store.undo()
        XCTAssertTrue(au_track_set_selected(backing, true))
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.selectedTrackId, whistle)
        store.setSelection(t0: 1, t1: 2, f0: 2090, f1: 2500)
        XCTAssertTrue(store.editSpectralBand(gainDB: -12), store.errorMessage ?? "")
        XCTAssertLessThan(rms(whistle, 1.25), originalRMS * 0.5)
        XCTAssertGreaterThan(rms(whistle, 1.25), originalRMS * 0.1)
        store.setSelection(t0: 0, t1: 1, f0: 2090, f1: 2500)
        store.repeatLastEffect()
        XCTAssertLessThan(rms(whistle, 0.25), originalRMS * 0.5)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        let bandHistory = store.snapshot.historyIndex
        store.selectOnlyWaveTrack(backing)
        store.repeatLastEffect()
        XCTAssertEqual(store.snapshot.historyIndex, bandHistory)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        store.selectOnlyWaveTrack(whistle)
        XCTAssertTrue(au_track_set_selected(backing, true))
        store.undo()
        store.undo()
        XCTAssertTrue(au_track_set_selected(backing, true))
        XCTAssertTrue(store.refreshSnapshot())
        store.setSelection(t0: 1, t1: 2, f0: 2090, f1: 2500)
        XCTAssertTrue(store.editSpectralBand())
        store.setSelection(t0: 0, t1: 1, f0: 2090, f1: 2500)
        store.repeatLastEffect()
        XCTAssertLessThan(rms(whistle, 0.25), 0.02)
        XCTAssertEqual(rms(backing, 0.25), originalRMS, accuracy: 0.001)
        store.undo()
        store.undo()
        store.selectOnlyWaveTrack(whistle)
        store.setSelection(t0: 1, t1: 2)
        store.deleteSelectionOrSelectedClip(ripple: true)
        XCTAssertEqual(store.trackEndTime(try XCTUnwrap(store.selectedTrack)), 2, accuracy: 0.0001)

        // Click in the second clip, then apply gain without a time selection.
        // The first clip and the unselected parts of a range must survive.
        XCTAssertTrue(au_project_new(48000))
        let takes = au_track_add_wave("Gain targets", 1, 48000)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", takes, 0, 1, -1, -1,
                                               #"{"Frequency":440,"Amplitude":0.5}"#))
        XCTAssertTrue(au_clip_split_at(takes, 0.5))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(takes)
        func peakAt(_ t: Double) -> Float {
            var samples = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(takes, 0, t, t + 0.05, 1, &samples))
            return samples[1]
        }
        store.focusWaveform(at: 0.5)
        XCTAssertEqual(store.waveformGainRange, 0.5..<1)
        XCTAssertTrue(store.applyWaveformGain(-6.0206))
        XCTAssertEqual(peakAt(0.2), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.25, accuracy: 0.001)
        store.repeatLastEffect()
        XCTAssertEqual(peakAt(0.2), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.125, accuracy: 0.001)
        store.undo()
        store.undo()
        store.setSelection(t0: 0.2, t1: 0.3)
        XCTAssertTrue(store.applyWaveformGain(-6.0206))
        XCTAssertEqual(peakAt(0.2), 0.25, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.4), 0.5, accuracy: 0.001)
        XCTAssertEqual(peakAt(0.7), 0.5, accuracy: 0.001)
        store.focusWaveform(at: 1.1)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertNil(store.selectedClip)
        XCTAssertNil(store.waveformGainRange)
        XCTAssertFalse(store.applyWaveformGain(-6))

        // Moving one of two clips must not redirect Delete to its neighbor.
        XCTAssertTrue(au_project_new(48000))
        let source = au_track_add_wave("Takes", 1, 48000)
        let destination = au_track_add_wave("Comp", 1, 44100)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", source, 0, 1, -1, -1, "{}"))
        XCTAssertTrue(au_clip_split_at(source, 0.5))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(source)
        let lane = try XCTUnwrap(store.selectedTrack)
        let right = try XCTUnwrap(lane.clips?.last)
        let moving = right.id
        let left = try XCTUnwrap(lane.clips?.first)
        XCTAssertEqual(lane.previewStart(for: right, requested: 0.15, sameTrack: true), 0.5)
        XCTAssertEqual(lane.previewStart(for: right, requested: 1.25, sameTrack: true), 1.25)
        XCTAssertEqual(lane.trimBounds(for: left).upperBound, 0.5)
        XCTAssertEqual(lane.trimBounds(for: right).lowerBound, 0.5)
        XCTAssertEqual(lane.stretchEnd(for: left, delta: 0.25), 0.5)
        var short = left
        short.end = 0.01
        short.duration = 0.01
        XCTAssertEqual(lane.stretchEnd(for: short, delta: 0.001), 0.011, accuracy: 1e-8)
        store.selectedClipId = left.id
        store.navigateClip(by: 1)
        XCTAssertEqual(store.selectedClipId, moving)
        XCTAssertEqual(store.telemetry.playhead, 0.5)
        store.setSelection(t0: 0.5, t1: 0.9)
        store.navigateTrack(by: 1)
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertNil(store.selectedClip)
        store.navigateTrack(by: -1)
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClipId, moving)
        XCTAssertEqual(store.snapshot.selection.t1, 0.9)
        store.deselectAll()
        let spectrumBefore = store.fetchSpectrogramSlice(trackId: source, clip: nil,
            t0: 0.5, t1: 1, width: 128, height: 64)
        store.moveClip(trackId: source, clipId: moving, newStart: 1, destTrackId: destination)
        let spectrumAfter = store.fetchSpectrogramSlice(trackId: source, clip: nil,
            t0: 0.5, t1: 1, width: 128, height: 64)
        XCTAssertNotEqual(spectrumAfter.revision, spectrumBefore.revision)
        XCTAssertNotEqual(spectrumAfter.pixels, spectrumBefore.pixels)
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertEqual(store.selectedClipId, moving)
        store.undo()
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClipId, moving)
        store.redo()
        XCTAssertEqual(store.selectedTrackId, destination)
        XCTAssertEqual(store.selectedClipId, moving)
        store.deleteSelectionOrSelectedClip(ripple: false)
        XCTAssertEqual(store.snapshot.tracks[0].clips?.count, 1)
        XCTAssertEqual(store.snapshot.tracks[1].clips?.count, 0)
        let remaining = try XCTUnwrap(store.snapshot.tracks[0].clips?.first)
        store.duplicateClip(trackId: source, clipId: remaining.id)
        XCTAssertEqual(store.selectedTrackId, source)
        XCTAssertEqual(store.selectedClip?.start, 0.5)
        XCTAssertNotEqual(store.selectedClipId, remaining.id)
        store.setSelection(t0: 0.1, t1: 0.2)
        store.joinClips(trackId: source)
        XCTAssertEqual(store.selectedTrack?.clips?.count, 2)
        store.joinClips(trackId: source, entireTrack: true)
        XCTAssertEqual(store.selectedTrack?.clips?.count, 1)
        XCTAssertEqual(store.selectedClip?.end, 1)

        try await checkRepairAndStems(store)
        #if arch(arm64)
        if ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] != nil {
            try await checkSixStems(store, root: root, directory: dir)
        }
        #endif
        try checkRestoration(store, in: dir)
        try await checkLocalTools(store, directory: dir)

        // Finder opens use this same process-wide engine. Projects replace the
        // session, then a media open should add one track without changing it.
        XCTAssertTrue(au_project_new(48000))
        store.isEngineReady = true
        store.openFromFinder(URL(fileURLWithPath: file))
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(URL(fileURLWithPath: store.snapshot.path).lastPathComponent, "Session.aup3")
        XCTAssertEqual(store.snapshot.tracks.count, 2)
        let path = store.snapshot.path
        XCTAssertFalse(path.isEmpty)
        store.openFromFinder(input)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.snapshot.path, path)
        XCTAssertEqual(store.snapshot.tracks.count, 3)
    }

    @MainActor
    private func checkSixStems(_ store: StudioStore, root: URL, directory: URL) async throws {
        XCTAssertTrue(au_project_new(44100))
        let file = root.appendingPathComponent("au3/tests/samples/FifeAndDrumsStereo.wav")
        XCTAssertTrue(au_import_file(file.path, -1, 0))
        XCTAssertTrue(store.refreshSnapshot())
        let id = try XCTUnwrap(store.snapshot.tracks.first?.id)
        XCTAssertTrue(au_clip_split_at(id, 13))
        XCTAssertTrue(au_clip_split_at(id, 21.25)) // overlapping inference and a padded tail
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        let clip = try XCTUnwrap(track.clips?.first { $0.start == 13 })
        let source = StemSource(track: track, clip: clip, projectRate: 44100)
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
        func render(_ engine: StemEngine, expected: String) async throws -> StemJob {
            let dir = directory.appendingPathComponent(engine.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let request = try await store.stageStemAudio(source, mode: .six, engine: engine, in: dir)
            try await StemProcess.run(helper, arguments: [dir.path], job: request) { _ in }
            let log = try String(contentsOf: dir.appendingPathComponent("separator.log"), encoding: .utf8)
            XCTAssertTrue(log.contains(expected), "Unexpected six-stem backend")
            return request
        }
        let fast = try await render(.automatic, expected: "MPSGraph")
        let reference = try await render(.original, expected: "original")
        for i in 0..<6 {
            for ch in 0..<2 {
                let a = try fast.mapped(ch, part: i)
                let b = try reference.mapped(ch, part: i)
                var power = 0.0, error = 0.0
                a.withUnsafeBytes { x in
                    b.withUnsafeBytes { y in
                        for (value, target) in zip(x.bindMemory(to: Float.self), y.bindMemory(to: Float.self)) {
                            power += Double(target) * Double(target)
                            error += Double(value - target) * Double(value - target)
                        }
                    }
                }
                XCTAssertGreaterThan(power, 0)
                XCTAssertLessThan(error / power, 0.0001, "Mismatch in part \(i), channel \(ch)")
            }
        }
        let before = store.snapshot.historyIndex
        try store.addSeparatedParts(fast, to: source, muteSource: false)
        XCTAssertEqual(store.snapshot.tracks.dropFirst().map(\.name), ["Vocals", "Drums", "Bass", "Guitar", "Piano", "Other"])
        for added in store.snapshot.tracks.dropFirst() {
            XCTAssertEqual(added.clips?.first?.start, 13)
            XCTAssertEqual(added.clips?.first?.duration, 8.25)
            XCTAssertEqual(added.sampleRate, 44100)
        }
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.historyIndex, before)
    }

    @MainActor
    private func checkRestoration(_ store: StudioStore, in dir: URL) throws {
        XCTAssertTrue(au_project_new(48000))
        var samples = [Float](repeating: 0, count: 48000)
        for i in samples.indices {
            let level = (12000..<24000).contains(i) ? 1.18 : 0.02
            samples[i] = Float(max(-1, min(1, level * sin(2 * .pi * Double(i) * 440 / 48000))))
        }
        samples[36000] = 0.94
        let file = dir.appendingPathComponent("Restoration.raw")
        try samples.withUnsafeBytes { try Data($0).write(to: file) }
        XCTAssertTrue(au_import_raw(file.path, 1, 48000, 32, true, false, 0))
        let other = au_track_add_wave("Other", 1, 44100)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", other, 0, 1, -1, -1, "{}"))
        XCTAssertTrue(store.refreshSnapshot())
        let track = try XCTUnwrap(store.snapshot.tracks.first)
        store.openRestoration(track: track, clip: try XCTUnwrap(track.clips?.first))
        XCTAssertEqual(store.activeSidebarTab, .restore)
        XCTAssertEqual(store.selectedTrackId, track.id)
        XCTAssertTrue(au_track_set_selected(other, true))
        XCTAssertTrue(store.refreshSnapshot())
        let history = store.snapshot.historyIndex
        let report = try XCTUnwrap(store.scanRestorationRange())
        XCTAssertGreaterThan(report.count, 100)
        XCTAssertEqual(store.snapshot.historyIndex, history)
        let first = try XCTUnwrap(report.regions.first)
        let selection = store.snapshot.selection
        store.inspectClipping(first)
        XCTAssertEqual(store.editorMode, .waveform)
        XCTAssertEqual(store.snapshot.selection, selection)
        XCTAssertEqual(store.telemetry.playhead, (first.t0 + first.t1) / 2, accuracy: 1e-6)

        func peak(_ id: Int64, _ start: Double, _ end: Double) -> Float {
            var values = [Float](repeating: 0, count: 3)
            XCTAssertTrue(au_waveform_get_track_peaks(id, 0, start, end, 1, &values))
            return values[1]
        }
        let otherPeak = peak(other, 0.2, 0.55)
        let fix = RestorationEdit.clipFix(threshold: 95, headroom: 9)
        store.setSelection(t0: 2, t1: 3)
        XCTAssertFalse(store.restoreAudio(fix))
        store.setSelection(t0: 0.2, t1: 0.55, f0: 400, f1: 500)
        XCTAssertFalse(store.restoreAudio(fix))
        store.setSelection(t0: 0.2, t1: 0.55)
        XCTAssertTrue(store.restoreAudio(fix), store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        // A rebuilt peak rises above a plain -9 dB attenuation of the flat top.
        XCTAssertGreaterThan(peak(track.id, 0.26, 0.49), 0.37)
        XCTAssertLessThan(peak(track.id, 0.26, 0.49), 1)
        XCTAssertEqual(peak(other, 0.2, 0.55), otherPeak, accuracy: 1e-6)
        XCTAssertEqual(peak(track.id, 0.7, 0.8), 0.94, accuracy: 1e-5)
        XCTAssertEqual(store.scanRestorationRange()?.count, 0)
        store.setSelection(t0: 0.6, t1: 0.95)
        let reference = peak(other, 0.6, 0.95)
        store.repeatLastEffect()
        XCTAssertEqual(store.snapshot.historyIndex, history + 2)
        XCTAssertEqual(peak(other, 0.6, 0.95), reference, accuracy: 1e-6)
        store.undo()
        store.undo()
        XCTAssertEqual(peak(track.id, 0.26, 0.49), 1, accuracy: 1e-6)

        store.setSelection(t0: 0.6, t1: 0.95)
        XCTAssertTrue(store.restoreAudio(.clickRemoval(threshold: 200, width: 20)), store.errorMessage ?? "")
        XCTAssertLessThan(peak(track.id, 0.7, 0.8), 0.1)
        store.undo()
        store.setSelection(t0: 0.75, t1: 0.75 + 1 / 48000)
        XCTAssertFalse(store.restoreAudio(.clickRemoval(threshold: 200, width: 20)))
        XCTAssertTrue(store.restoreAudio(.repair), store.errorMessage ?? "")
        XCTAssertLessThan(peak(track.id, 0.7, 0.8), 0.1)
        store.undo()

        // The other selected track has an incompatible rate. Only the named track
        // should contribute to the noise print or be processed with it.
        store.setSelection(t0: 0, t1: 0.2)
        store.captureNoisePrint(trackID: track.id)
        XCTAssertTrue(store.snapshot.hasNoiseProfile, store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history)
        store.setSelection(t0: 0.55, t1: 1)
        XCTAssertTrue(store.restoreAudio(.noiseReduction(amount: 6, sensitivity: 6, smoothing: 6)),
                      store.errorMessage ?? "")
        XCTAssertEqual(store.snapshot.historyIndex, history + 1)
        store.undo()
    }

    @MainActor
    private func checkRepairAndStems(_ store: StudioStore) async throws {
        XCTAssertTrue(au_project_new(48000))
        let id = au_track_add_wave("Takes", 1, 48000)
        XCTAssertTrue(au_effect_apply_targeted("builtin:Tone", id, 0, 3, -1, -1, "{}"))
        XCTAssertTrue(au_clip_split_at(id, 1))
        XCTAssertTrue(store.refreshSnapshot())
        store.selectOnlyWaveTrack(id)
        for count in [0, 1, 128, 129] {
            store.setSelection(t0: 1.25, t1: 1.25 + Double(count) / 48000)
            let range = RepairRange(store.snapshot)
            XCTAssertEqual(range.samples, Double(count))
            XCTAssertEqual(range.canRepair, (1...128).contains(count))
        }
        store.setSelection(t0: 4, t1: 4.001)
        XCTAssertFalse(RepairRange(store.snapshot).canRepair)
        let track = try XCTUnwrap(store.selectedTrack)
        let second = try XCTUnwrap(track.clips?.last)
        store.selectedClipId = track.clips?.first?.id
        store.openStemSplit(track: track, clip: second)
        guard case .splitStems(let source) = store.activeSheet else { return XCTFail("Missing split sheet") }
        store.activeSheet = nil
        XCTAssertFalse(source.muteByDefault)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let job = try await store.stageStemAudio(source, mode: .vocals, in: dir)
        let left = try job.mapped(0)
        XCTAssertEqual(job.frames, 96000)
        XCTAssertEqual(left, try job.mapped(1))
        XCTAssertGreaterThan(left.withUnsafeBytes { $0.bindMemory(to: Float.self).max() ?? 0 }, 0.2)
        var slice = [Float](repeating: 0, count: 4096)
        var other = slice
        XCTAssertEqual(au_clip_stem_range(id, source.clip.id, 8192, &slice, &other, 4096), 4096)
        XCTAssertEqual(slice.withUnsafeBytes { Data($0) }, left.subdata(in: 32768..<49152))
        XCTAssertEqual(au_clip_stem_range(id, source.clip.id, 95000, &slice, &other, 4096), 0)
        let initialIndex = store.snapshot.historyIndex
        for part in 0...1 {
            for channel in 0...1 { try left.write(to: job.plane(channel, part: part)) }
        }
        let last = job.plane(1, part: 1)
        try Data().write(to: last)
        XCTAssertThrowsError(try store.addSeparatedParts(job, to: source, muteSource: true))
        var invalid = left
        invalid.withUnsafeMutableBytes { $0.storeBytes(of: Float.nan, as: Float.self) }
        try invalid.write(to: last)
        XCTAssertThrowsError(try store.addSeparatedParts(job, to: source, muteSource: true))
        try left.write(to: last)
        XCTAssertTrue(store.refreshSnapshot())
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.historyIndex, initialIndex)
        XCTAssertTrue(source.matches(store.snapshot))

        // Opt in to real inference using previously downloaded test models.
        // Normal CI never downloads weights or requires a Metal device.
        if ProcessInfo.processInfo.environment["STUDIO_TEST_STEM_MODELS"] != nil {
            let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioStemWorker")
            try await StemProcess.run(helper, arguments: [job.directory.path], job: job) { _ in }
            let vocal = try job.mapped(0, part: 0)
            let rest = try job.mapped(0, part: 1)
            left.withUnsafeBytes { a in
                vocal.withUnsafeBytes { b in
                    rest.withUnsafeBytes { c in
                        let input = a.bindMemory(to: Float.self)
                        let first = b.bindMemory(to: Float.self)
                        let second = c.bindMemory(to: Float.self)
                        XCTAssertTrue(input.indices.allSatisfy { abs(first[$0] + second[$0] - input[$0]) < 1e-6 })
                    }
                }
            }
        }
        for muteSource in [false, true] {
            // Undo recreates the clip. Reopen the sheet on the restored instance.
            let current = try XCTUnwrap(store.snapshot.tracks.first)
            let target = StemSource(track: current, clip: try XCTUnwrap(current.clips?.last), projectRate: 48000)
            try store.addSeparatedParts(job, to: target, muteSource: muteSource)
            XCTAssertEqual(store.editorMode, .multitrack)
            XCTAssertEqual(store.snapshot.historyIndex, initialIndex + 1)
            XCTAssertEqual(store.snapshot.tracks.map(\.name), ["Takes", "Vocals", "Instrumental"])
            XCTAssertEqual(store.snapshot.tracks.first?.mute, muteSource)
            for added in store.snapshot.tracks.dropFirst() {
                XCTAssertEqual(added.mute, !muteSource)
                XCTAssertEqual(added.clips?.first?.start, 1)
                XCTAssertEqual(added.clips?.first?.duration, 2)
                XCTAssertEqual(added.sampleRate, 48000)
            }
            store.undo()
            XCTAssertEqual(store.snapshot.tracks.count, 1)
            XCTAssertEqual(store.snapshot.tracks.first?.mute, false)
            XCTAssertEqual(store.snapshot.historyIndex, initialIndex)
        }

        // Fail on clip 2, then resume. The successful first clip must not
        // appear twice, and both clips must remain audible under Solo.
        store.toggleSolo(try XCTUnwrap(store.snapshot.tracks.first?.id))
        let current = try XCTUnwrap(store.snapshot.tracks.first)
        XCTAssertEqual(current.solo, true)
        let soloIndex = store.snapshot.historyIndex
        let queue = try XCTUnwrap(current.clips).map { StemSource(track: current, clip: $0, projectRate: 48000) }
        XCTAssertEqual(queue.count, 2)
        store.activeSheet = .splitStems(queue[0])
        defer { store.activeSheet = nil }
        let runner = dir.appendingPathComponent("audio-separator")
        let script = """
        #!/bin/sh
        set -e
        if [ -e "$0.first" ] && [ ! -e "$0.retry" ]; then touch "$0.retry"; exit 1; fi
        touch "$0.first"
        cp "$1" split-0.wav
        """
        try script.write(to: runner, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        let batch = StemBatch()
        do {
            try await batch.run(queue, store: store, sheetID: queue[0].id, mode: .roformer, mute: true, separator: runner)
            XCTFail("Second job should have failed")
        } catch is StemFailure {}
        XCTAssertEqual(batch.completed, 1)
        XCTAssertEqual(batch.fraction, 0.5)
        XCTAssertEqual(store.snapshot.tracks.count, 3)
        XCTAssertEqual(store.snapshot.tracks.first?.solo, false)
        try await batch.run(queue, store: store, sheetID: queue[0].id, mode: .roformer, mute: true, separator: runner)
        XCTAssertEqual(batch.completed, 2)
        XCTAssertEqual(batch.fraction, 1)
        XCTAssertEqual(store.snapshot.tracks.count, 5)
        XCTAssertEqual(store.snapshot.tracks.last?.clips?.first?.start, queue[1].clip.start)
        XCTAssertTrue(store.snapshot.tracks.dropFirst().allSatisfy { $0.solo == true && $0.mute == false })
        XCTAssertEqual(store.snapshot.historyIndex, soloIndex + 2)
        store.activeSheet = nil
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 3)
        XCTAssertTrue(store.snapshot.tracks.dropFirst().allSatisfy { $0.solo == true && $0.mute == false })
        store.undo()
        XCTAssertEqual(store.snapshot.tracks.count, 1)
        XCTAssertEqual(store.snapshot.tracks.first?.solo, true)
        XCTAssertEqual(store.snapshot.tracks.first?.mute, false)
    }
}
