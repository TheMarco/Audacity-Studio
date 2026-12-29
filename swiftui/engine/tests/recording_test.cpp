#include "engine_internal.h"
#include "recording_writer.h"
#include "test_workspace.h"
#include "au3-audio-io/AudioIO.h"
#include "portaudio.h"
#include "au3-math/Resample.h"
#include "au3-realtime-effects/RealtimeEffectManager.h"
#include "au3-project-file-io/ProjectFileIO.h"
#include "au3-project-file-io/DBConnection.h"
#include <sqlite3.h>

#include <cmath>
#include <future>
#include <iostream>
#include <thread>

#define CHECK(expr) do { \
    if (!(expr)) { \
        std::cerr << "[FAIL] " << __LINE__ << ": " #expr << " | " << au_engine_last_error() << std::endl; \
        return 1; \
    } \
} while (false)

// Hold the playhead still while capture outruns the consumer. No audio device
// is involved, so the dropped intervals have known sample positions.
class CaptureProbe final : public AudioIoCallback {
public:
    explicit CaptureProbe(size_t pauseDelay = 0) {
        mCapturePauseDelay.assign(pauseDelay, 0);
        mStreamToken = 1;
        mRate = 48000;
        mNumCaptureChannels = 1;
        mNumPlaybackChannels = 0;
        mCaptureFormat = floatSample;
        mPlaybackSchedule.mT0 = 2;
        mPlaybackSchedule.mT1 = 5;
        mPlaybackSchedule.SetSequenceTime(2);
        mPlaybackSchedule.GetPolicy().Initialize(mPlaybackSchedule, mRate);
        mRecordingSchedule.mLatencyCompensation = -12 / mRate;
        mCaptureBuffers.push_back(std::make_unique<RingBuffer>(floatSample, 128));
    }
    void StopStream() override {}
    void StopMonitoring() override {}

    bool seekWhileStopping() {
        // StopStream holds the suspension lock until the device callback
        // returns. Reproduce that ordering without opening a real device.
        std::promise<void> stopping, returned;
        auto done = returned.get_future();
        bool timedOut = false;
        std::thread stop([&] {
            wxMutexLocker lock(mSuspendAudioThread);
            stopping.set_value();
            if (done.wait_for(std::chrono::seconds(2)) != std::future_status::ready) {
                // Let a regressed, blocking seek exit without doing a refill.
                timedOut = true;
                mStreamToken = 0;
            }
        });
        stopping.get_future().wait();
        const auto result = CallbackDoSeek(3.);
        returned.set_value();
        stop.join();
        // A non-continue result would ask Core Audio to stop a second time
        // from inside its own callback.
        return !timedOut && result == paContinue;
    }

    size_t feed(size_t frames) {
        std::vector<float> input(frames), scratch(frames);
        return DrainInputBuffers(reinterpret_cast<constSamplePtr>(input.data()),
                                 frames, 0, scratch.data());
    }
};

static int checkMonitorClick() {
    CHECK(!au_metronome_configure(true, false, 3, -18));
    CHECK(!au_metronome_configure(true, true, 1, NAN));
    CHECK(au_metronome_configure(true, true, 1, -18));
    CaptureProbe probe;
    probe.mNumPlaybackChannels = 2;
    probe.mPlaybackBuffers.push_back(std::make_unique<RingBuffer>(floatSample, 1024));
    auto& click = probe.deviceMonitor.click;
    click.Prepare(48000, .5, 4, .25f, 1, true, 2., 1.);
    constexpr size_t block = 127;
    std::vector<float> in(block, 0.f), out(2 * block, -1.f);
    CHECK(click.Count(out.data(), block, 2, true) == block && click.Remaining() == 96000);
    CHECK(std::all_of(out.begin(), out.end(), [](float value){ return value == 0; }));
    std::vector<float> heard;
    PaStreamCallbackTimeInfo time{};
    while (heard.size() < 96000) {
        CHECK(probe.AudioCallback(reinterpret_cast<constSamplePtr>(in.data()), out.data(),
                                  block, &time, 0, nullptr) == paContinue);
        for (size_t j = 0; j < block; ++j) {
            CHECK(out[j * 2] == out[j * 2 + 1]);
            heard.push_back(out[j * 2]);
        }
    }
    CHECK(!click.Remaining());
    CHECK(heard[8] > .24 && heard[24012] > .14 && heard[24012] < .16);
    CHECK(heard[48012] == heard[24012] && heard[72012] == heard[24012]);
    CHECK(heard[95999] == 0 && heard[96008] == heard[8]);
    auto& buffer = *probe.mCaptureBuffers.front();
    size_t kept = heard.size() - 96000;
    CHECK(kept > 8 && kept < block && buffer.AvailForGet() == kept);
    std::vector<float> saved(kept, -1.f);
    CHECK(buffer.Get(reinterpret_cast<samplePtr>(saved.data()), floatSample, kept) == kept);
    CHECK(std::all_of(saved.begin(), saved.end(), [](float value){ return value == 0; }));

    click.Prepare(44100, 30. / 137., 7, .2f, 2, false, .1, 1.);
    CHECK(click.Remaining() == static_cast<uint64_t>(std::llround(44100. * 30 * 14 / 137)));
    while (click.Remaining()) click.Count(out.data(), block, 2, false);
    std::fill(out.begin(), out.end(), 0.f);
    click.Render(out.data(), block, 2);
    CHECK(std::all_of(out.begin(), out.end(), [](float value){ return value == 0; }));
    // A 400 ms punch at 120 BPM does not end on a beat. Hear the same
    // accent at the same place on all three passes, then resume after it.
    click.Prepare(48000, .5, 4, .25f, 0, true, 0., 1., .25, .65, 3);
    std::vector<float> guide(93000);
    for (size_t i = 0; i < guide.size(); i += block)
        click.Render(guide.data()+i, std::min(block,guide.size()-i), 1);
    CHECK(guide[24012] > .14f);
    CHECK(guide[43212] == guide[24012] && guide[62412] == guide[24012]);
    CHECK(guide[48012] == 0.f && guide[81612] == 0.f && guide[86412] == guide[24012]);
    CHECK(au_metronome_configure(false, true, 0, -18));
    return 0;
}

// A virtual cable returns the backing track after 12 frames. The stopped
// portion of playback must never be substituted for the preceding audio,
// even when Pause and Resume straddle a device block or come in rapid pairs.
static int checkOverdubPause() {
    constexpr size_t latency = 12;
    CaptureProbe probe(latency);
    std::vector<float> wire(latency, 0.f);
    float next = 1.f;
    size_t pos = 0;
    for (const auto& [count, paused] : std::initializer_list<std::pair<size_t, bool>>{
             {21, false}, {28, true}, {8, false}, {5, true}, {4, false}, {3, true}, {22, false}, {12, true}}) {
        std::vector<float> scratch(count);
        for (size_t i = 0; i < count; ++i) wire.push_back(paused ? -1.f : next++);
        probe.CaptureInput(reinterpret_cast<constSamplePtr>(wire.data() + pos), count, 0, scratch.data(), paused);
        pos += count;
    }
    std::vector<float> result(latency + static_cast<size_t>(next - 1));
    auto& ring = *probe.mCaptureBuffers.front();
    CHECK(ring.AvailForGet() == result.size());
    CHECK(ring.Get(reinterpret_cast<samplePtr>(result.data()), floatSample, result.size()) == result.size());
    for (size_t i = 0; i < result.size(); ++i)
        CHECK(result[i] == (i < latency ? 0.f : static_cast<float>(i - latency + 1)));
    return 0;
}

static int checkDropouts() {
    CaptureProbe probe;
    auto& buffer = *probe.mCaptureBuffers.front();
    const auto capacity = buffer.AvailForPut();
    CHECK(probe.feed(capacity + 20) == capacity);
    CHECK(probe.feed(16) == 0);
    CHECK(buffer.Discard(32) == 32);
    CHECK(probe.feed(40) == 32);
    const auto& gaps = probe.LostCaptureIntervals();
    CHECK(gaps.size() == 2);
    const auto frame = [](double seconds) { return std::llround(seconds * 48000); };
    CHECK(frame(gaps[0].first - 2) == static_cast<long long>(capacity) - 12);
    CHECK(frame(gaps[0].second) == 36);
    CHECK(frame(gaps[1].first - 2) == static_cast<long long>(capacity) + 36 + 32 - 12);
    CHECK(frame(gaps[1].second) == 8);

    // A full input ring during latency compensation loses pre-roll,
    // not the start of the actual take. Only the last eight frames count.
    CaptureProbe early;
    std::vector<float> fill(early.mCaptureBuffers.front()->AvailForPut());
    CHECK(early.mCaptureBuffers.front()->Put(reinterpret_cast<constSamplePtr>(fill.data()),
                                             floatSample, fill.size()) == fill.size());
    CHECK(early.feed(4) == 0 && early.LostCaptureIntervals().empty());
    CHECK(early.feed(16) == 0 && early.LostCaptureIntervals().size() == 1);
    CHECK(early.LostCaptureIntervals()[0].first == 2);
    CHECK(frame(early.LostCaptureIntervals()[0].second) == 8);
    return 0;
}

// Stopping can coincide with an empty input ring. Both a partial last
// block and a purely draining exchange must retain the filter's tail.
static int checkRecordedTail() {
    std::vector<float> input(24128);
    for (size_t i = 0; i < input.size(); ++i)
        input[i] = static_cast<float>(0.3 * std::sin(0.032 * i));
    input.back() = -0.75f;
    for (double factor : {44100.0 / 48000, 48000.0 / 44100, 0.5, 2.0}) {
        Resample reference(true, factor, factor);
        std::vector<float> expected(static_cast<size_t>(std::ceil(input.size() * factor)) + 4);
        const auto full = reference.Process(factor, input.data(), input.size(), true,
                                            expected.data(), expected.size());
        CHECK(full.first == input.size() && full.second == static_cast<size_t>(std::lround(input.size() * factor)));
        for (size_t tail : {0u, 137u}) {
            Resample stream(true, factor, factor);
            size_t pos = 0, written = 0;
            for (size_t n : {input.size() - tail, tail}) {
                std::vector<float> output(stream.OutputCapacity(factor, n));
                const auto result = stream.Process(factor, n ? input.data() + pos : nullptr,
                                                   n, pos != 0, output.data(), output.size());
                CHECK(result.first == n && written + result.second <= full.second);
                for (size_t i = 0; i < result.second; ++i)
                    CHECK(std::abs(output[i] - expected[written + i]) < 1e-6f);
                written += result.second;
                pos += n;
            }
            CHECK(written == full.second);
        }
    }
    return 0;
}

// Check the same processing contract the playback mixer uses, without
// sending the transient to a physical output device.
static int checkLookaheadPlayback() {
    CHECK(au_project_new(48000));
    for (int slot = 0; slot < 2; ++slot) {
        CHECK(au_rtfx_add(-1, "builtin:Limiter") == slot);
        auto& project = au_studio::EngineState::get().project;
        constexpr size_t frames = 4096;
        RealtimeEffects::InitializationScope init(project, 48000, 2, frames);
        for (bool afterSeek : {false, true}) {
            RealtimeEffects::ProcessingScope scope(init, project, afterSeek);
            std::vector<float> left(frames), right(frames), tmpL(frames), tmpR(frames), dummy(frames);
            left[8] = right[19] = 0.125f;
            if (!afterSeek) left.back() = 0.25f; // Remains in the limiter when the user seeks.
            float* input[] = {left.data(), right.data()};
            float* scratch[] = {tmpL.data(), tmpR.data()};
            const auto skip = scope.Process(RealtimeEffectManager::MasterGroup, input, scratch,
                                            dummy.data(), 2, frames);
            CHECK(skip > 0 && skip + 19 < frames);
            CHECK(std::abs(left[skip + 8]) > 0.01f && std::abs(right[skip + 19]) > 0.01f);
            CHECK(std::abs(left[skip]) < 1e-7f);
        }
    }
    return 0;
}

static void capture(WaveTrack& track, size_t frames) {
    for (size_t ch = 0; ch < track.NChannels(); ++ch) {
        std::vector<float> audio(frames, ch == 0 ? 0.375f : -0.25f);
        track.Append(ch, reinterpret_cast<constSamplePtr>(audio.data()), floatSample, frames, 1, floatSample);
    }
}

static int checkPunchAndComp(const std::filesystem::path& dir) {
    using namespace au_studio;
    auto& st = EngineState::get();
    CHECK(au_project_new(48000) && st.prepareRecordingTake(0,true,2,-1));
    const auto id = int64_t(st.recordingTake->track->GetId());
    const int seconds = std::getenv("STUDIO_LONG_CAPTURE") ? 600 : 2;
    for (int i=0;i<seconds;++i) capture(*st.recordingTake->track,48000);
    CHECK(au_transport_stop());
    const auto cid = st.findWaveTrack(id)->GetClip(0)->GetId();
    const double first = seconds/2.-.5;
    const auto firstFrame = int64_t(first*48000);
    const AUPunchSpec spec{id,cid,first,first+.5,.2,.25,3,1,1};
    std::vector<size_t> inputs;
    const auto sample = [](const WaveClip& c, int64_t pos, size_t channel=0) {
        float value = -1;
        if (!c.GetSamples(channel,reinterpret_cast<samplePtr>(&value),floatSample,pos,1)) return -1.f;
        return value;
    };
    st.preparePunch(spec,inputs);
    CHECK(inputs == std::vector<size_t>{1});
    CHECK(st.recordingTake->track->GetMute());
    {
        auto guide = st.punchGuide(*st.findWaveTrack(id));
        CHECK(guide->NIntervals() == 2);
        const auto clone = std::static_pointer_cast<WaveTrack>(
            st.findWaveTrack(id)->Duplicate(Track::DuplicateOptions{}.Backup()));
        clone->SetDuck({{{first,.25}, {first+.375,.75}, {first+.5,.5}}, {}});
        auto band = st.punchGuide(*clone);
        std::vector<double> gains(72010);
        band->GetEnvelopeValues(gains.data(),gains.size(),first,false);
        for (auto i : {0,24000,48000}) {
            CHECK(std::abs(gains[i]-.25)<1e-7);
            CHECK(std::abs(gains[i+18000]-.75)<1e-7);
            CHECK(std::abs(band->guideClock.Position(first + double(i)/48000.)-first)<1e-8);
        }
        CHECK(std::abs(gains[72000]-.5)<1e-7);
        CHECK(std::abs(guide->GetClip(0)->GetPlayEndTime()-first) < 1e-8);
        CHECK(std::abs(guide->GetClip(1)->GetPlayStartTime()-first-1.5) < 1e-8);
        CHECK(std::abs(guide->GetEndTime()-first-1.75) < 1e-8);
    }
    st.finishRecordingTake(false);
    CHECK(TrackList::Get(*st.project).Size()==1 && st.findClip(st.findWaveTrack(id),cid)->StudioTakes().empty());
    inputs.clear();
    st.preparePunch(spec,inputs);
    capture(*st.recordingTake->track,14001);
    CHECK(au_transport_stop() && !st.punchComplete);
    CHECK(TrackList::Get(*st.project).Size()==2);
    CHECK(sample(*st.findClip(st.findWaveTrack(id),cid),firstFrame)==.375f);
    CHECK(au_history_undo() && TrackList::Get(*st.project).Size()==1);

    inputs.clear();
    st.preparePunch(spec,inputs);
    auto& raw = *st.recordingTake;
    const size_t frames = raw.punch->length();
    CHECK(frames==9600+72000+12000);
    raw.writer = std::make_shared<RecordingWriter>(raw.track,raw.clip,*AudioIO::Get(),frames);
    std::vector<float> wire(127);
    for (size_t i=0; i<frames+wire.size();i+=wire.size()) {
        for (size_t j=0;j<wire.size();++j)
            wire[j] = i+j < 9600 ? -.5f : i+j >= 81600 ? -.75f : float(1 + (i+j-9600)/24000)*.125f;
        raw.writer->Append(0,reinterpret_cast<constSamplePtr>(wire.data()),floatSample,wire.size(),1,floatSample);
    }
    st.activeStreamToken = 12345;
    AUTransportSnapshot state{};
    CHECK(au_transport_poll_fast(&state) && !state.recording && !state.recording_interrupted);
    CHECK(st.punchComplete && !st.recordingTake && TrackList::Get(*st.project).Size()==1);
    {
        auto clip = st.findClip(st.findWaveTrack(id),cid);
        CHECK(clip->StudioTakes().size()==1 && sample(*clip,firstFrame+16,1)==-.25f);
        CHECK(clip->StudioTakes()[0]->GetVisibleSampleCount().as_long_long()==int64_t(frames)+24000);
    }
    float peaks[250]{};
    CHECK(au_take_peaks(id,cid,0,2,peaks,250));
    CHECK(std::all_of(std::begin(peaks),std::end(peaks),[](float x){return x==.25f;}));
    CHECK(!au_take_comp(id,cid,0,"[[0,4]]",5,false));
    CHECK(!au_take_comp(id,cid,0,"[[0,1],[2400,1],[1200,2]]",5,false));
    CHECK(!au_take_comp(id,cid,0,"[[0,1],[24000,2]]",5,false));
    CHECK(au_take_comp(id,cid,0,"[[0,1],[12000,3]]",5,false));
    auto chosen = [&] { return st.findClip(st.findWaveTrack(id),cid); };
    CHECK(sample(*chosen(),firstFrame+250,1)==.125f);
    CHECK(sample(*chosen(),firstFrame+23000,1)==.375f);
    CHECK(sample(*chosen(),firstFrame+11999)>.24f && sample(*chosen(),firstFrame+12000)<.26f);
    CHECK(sample(*chosen(),firstFrame,1)==-.25f && sample(*chosen(),firstFrame+23999,1)==-.25f);
    CHECK(au_take_comp(id,cid,0,"[[0,2],[12000,3]]",5,false));
    CHECK(sample(*chosen(),firstFrame+250)==.25f);
    CHECK(au_history_undo() && sample(*chosen(),firstFrame+250)==.125f);
    const auto file = dir/"Loop takes.aup3";
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_project_new(48000));
    if (const char* destination = std::getenv("STUDIO_TAKE_FIXTURE"))
        CHECK(std::filesystem::copy_file(file, destination));
    CHECK(au_project_open(file.c_str()));
    CHECK(TrackList::Get(*st.project).Size()==1);
    auto* loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
    auto clip = loaded->GetClip(0);
    const auto tid = int64_t(loaded->GetId()), part = int64_t(clip->GetId());
    CHECK(clip->StudioTakes().size()==1 && clip->StudioTakes()[0]->NChannels()==2);
    CHECK(sample(*clip,firstFrame+250,1)==.125f && sample(*clip,firstFrame+23000,1)==.375f);
    std::unique_ptr<char,decltype(&au_engine_free_string)> json(au_take_folders_json(tid,part),au_engine_free_string);
    CHECK(json && std::string(json.get()).find("[[0,1],[12000,3]]") != std::string::npos);
    CHECK(au_take_extract(tid,part,0,1,true));
    WaveTrack* copy = nullptr;
    for (auto* t : TrackList::Get(*st.project).Any<WaveTrack>()) if (t!=loaded) copy=t;
    CHECK(copy && copy->GetMute() && copy->GetClip(0)->GetVisibleSampleCount()==sampleCount{33600});
    CHECK(sample(*copy->GetClip(0),0)==-.5f && sample(*copy->GetClip(0),9600)==.125f);
    CHECK(au_take_comp(tid,part,0,"[[0,0]]",0,false));
    CHECK(clip->GetVisibleSampleCount().as_long_long()==int64_t(48000)*seconds);
    wire.resize(48000);
    for (size_t ch=0;ch<2;++ch)
        for (int i=0;i<seconds;++i) {
            CHECK(clip->GetSamples(ch,reinterpret_cast<samplePtr>(wire.data()),floatSample,i*48000,48000));
            CHECK(std::all_of(wire.begin(),wire.end(),[ch](float x){return x==(ch ? -.25f : .375f);}));
        }

    // Splicing earlier material shifts the saved punch. Replacing a phrase
    // must never silently write over the audio following its new endpoint.
    CHECK(clip->StudioTakes()[0]->StudioAnchor().start==firstFrame);
    {
        // 6,000 stereo frames contain 12,000 samples. Take offsets use
        // frames, so a paste ahead of the punch must shift it only once.
        auto insert = loaded->CreateClip(0, clip->GetName());
        insert->InsertSilence(0, .125);
        CHECK(clip->Paste(first-.25, *insert));
        CHECK(clip->StudioTakes()[0]->StudioAnchor().start==firstFrame+6000);
        CHECK(au_take_comp(tid,part,0,"[[0,2]]",0,false));
        CHECK(sample(*clip,firstFrame+5999)==.375f && sample(*clip,firstFrame+6000)==.25f);
        CHECK(sample(*clip,firstFrame+29999,1)==.25f && sample(*clip,firstFrame+30000,1)==-.25f);
        clip->Clear(first-.25, first-.125);
        CHECK(clip->StudioTakes()[0]->StudioAnchor().start==firstFrame);
    }
    clip->Clear(first-.25, first-.125);
    CHECK(clip->StudioTakes()[0]->StudioAnchor().start==firstFrame-6000);
    CHECK(au_take_comp(tid,part,0,"[[0,2]]",0,false));
    CHECK(sample(*clip,firstFrame-6001)==.375f && sample(*clip,firstFrame-6000)==.25f);
    CHECK(sample(*clip,firstFrame+17999)==.25f && sample(*clip,firstFrame+18000)==.375f);
    clip->InsertSilence(first-.25,.125);
    CHECK(clip->StudioTakes()[0]->StudioAnchor().start==firstFrame);
    CHECK(au_take_comp(tid,part,0,"[[0,1]]",0,false));
    CHECK(sample(*clip,firstFrame-1)==.375f && sample(*clip,firstFrame)==.125f);
    CHECK(sample(*clip,firstFrame+23999)==.125f && sample(*clip,firstFrame+24000)==.375f);
    clip->Clear(first+.125,first+.25);
    CHECK(clip->StudioTakes()[0]->StudioAnchor().detached);
    st.pushUndo("Cut through punch","Cut");
    CHECK(!au_take_comp(tid,part,0,"[[0,2]]",0,false));
    CHECK(sample(*clip,firstFrame)==.125f);
    const auto cut = dir/"Detached takes.aup3";
    CHECK(au_project_save_as(cut.c_str()));
    clip.reset();
    CHECK(au_project_new(48000) && au_project_open(cut.c_str()));
    loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
    clip = loaded->GetClip(0);
    CHECK(clip->StudioTakes()[0]->StudioAnchor().detached);
    const auto reloadedId = loaded->GetId();
    CHECK(!au_take_comp(reloadedId,clip->GetId(),0,"[[0,3]]",5,false));
    CHECK(std::string(au_engine_last_error()).find("An edit changed") != std::string::npos);
    CHECK(au_take_extract(reloadedId,clip->GetId(),0,3,true));
    clip.reset();
    // Rejoining both halves of a punch should preserve comping. Joining a
    // trimmed half to a different recording must never overwrite that audio.
    for (const bool replaceTail : {false, true}) {
        CHECK(au_project_new(48000) && au_project_open(file.c_str()));
        loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
        const auto track = loaded->GetId();
        const auto seam = first + .25;
        if (replaceTail) {
            CHECK(au_clip_trim_right(track, loaded->GetClip(0)->GetId(), seam));
            auto tail = loaded->CreateClip(seam, loaded->GetClip(0)->GetName());
            tail->InsertSilence(seam, .5);
            loaded->InsertInterval(std::move(tail), true);
        } else {
            CHECK(au_clip_split_at(track, seam));
        }
        CHECK(au_clip_join(track, 0, loaded->GetEndTime()));
        const auto joined = loaded->GetClip(0);
        CHECK(loaded->GetNumClips() == 1 && joined->StudioTakes().size() == 1);
        if (replaceTail) {
            CHECK(!au_take_comp(track, joined->GetId(), 0, "[[0,2]]", 0, false));
            CHECK(sample(*joined, firstFrame + 12000) == 0.f);
        } else {
            CHECK(au_take_comp(track, joined->GetId(), 0, "[[0,2]]", 0, false));
            CHECK(sample(*joined, firstFrame + 12000) == .25f);
        }
        CHECK(au_take_extract(track, joined->GetId(), 0, 3, false));
    }
    // The split halves share the same detached archive. Different pitch
    // shifts force both through a render before Join discards the originals.
    // Also start from a still-attached punch and bake a speed change.
    for (int mode : {0,1,2,3}) {
        const bool speed = mode==2;
        CHECK(au_project_new(48000) && au_project_open((mode>=2 ? file : cut).c_str()));
        loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
        const auto track = loaded->GetId();
        if (speed) CHECK(au_clip_set_stretch_ratio(track,loaded->GetClip(0)->GetId(),.75));
        const auto nextStart = loaded->GetEndTime() + .1;
        auto second = loaded->CreateClip(nextStart,loaded->GetClip(0)->GetName());
        second->InsertSilence(nextStart,.2);
        loaded->InsertInterval(std::move(second),true);
        CHECK(loaded->GetNumClips()==2);
        if (!speed) CHECK(au_clip_split_at(track,first+.1));
        // A punch straddling a split must not become two folders, one
        // still allowed to overwrite the newly pitched material.
        if (mode==3) CHECK(au_clip_set_pitch_cents(track,loaded->GetIntervalAtTime(0)->GetId(),200));
        if (mode==1) {
            int shift=100;
            for (auto c : loaded->Intervals())
                if (!c->StudioTakes().empty()) CHECK(au_clip_set_pitch_cents(track,c->GetId(),shift++));
        }
        CHECK(au_clip_join(track,0,nextStart+.2));
        CHECK(loaded->GetNumClips()==1 && loaded->GetClip(0)->StudioTakes().size()==1);
        const auto joined=dir/("Joined takes "+std::to_string(mode)+".aup3");
        CHECK(au_project_save_as(joined.c_str()));
        CHECK(au_project_new(48000) && au_project_open(joined.c_str()));
        loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
        const auto joinedClip = loaded->GetClip(0);
        CHECK(loaded->GetNumClips()==1 && joinedClip->StudioTakes().size()==1);
        const auto anchor = joinedClip->StudioTakes()[0]->StudioAnchor();
        CHECK(anchor.detached && anchor.start==std::llround(firstFrame*(speed ? .75 : 1.)));
        CHECK(!au_take_comp(loaded->GetId(),joinedClip->GetId(),0,"[[0,1]]",0,false));
        CHECK(au_take_extract(loaded->GetId(),joinedClip->GetId(),0,3,false));
        WaveTrack* extracted = nullptr;
        for (auto* t : TrackList::Get(*st.project).Any<WaveTrack>()) if (t!=loaded) extracted=t;
        CHECK(extracted && extracted->GetMute());
        const auto audio=extracted->GetClip(0);
        CHECK(std::llround(audio->GetPlayStartTime()*48000)==anchor.start);
        CHECK(audio->GetVisibleSampleCount()==sampleCount{24000});
        CHECK(sample(*audio,0)==.375f && sample(*audio,23999)==.375f);
    }

    // Effects have no Join step to rescue a missing folder. The old
    // recording stays extractable at its new position, never resampled.
    for (const bool speed : {false,true}) {
        CHECK(au_project_new(48000) && au_project_open(file.c_str()));
        loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
        const auto track = loaded->GetId();
        const auto key = loaded->GetClip(0)->GetId();
        loaded->GetClip(0)->SetSourceName(wxT("Pickup.wav"));
        loaded->GetClip(0)->SetGroupId(42);
        CHECK(au_clip_trim_left(track,key,.25));
        CHECK(speed ? au_clip_set_stretch_ratio(track,key,1.25) : au_clip_set_pitch_cents(track,key,-200));
        CHECK(au_effect_apply_targeted("builtin:Normalize",track,.25,loaded->GetEndTime(),-1,-1,nullptr));
        const auto path=dir/(speed ? "Stretch effect.aup3" : "Pitch effect.aup3");
        CHECK(au_project_save_as(path.c_str()) && au_project_new(48000) && au_project_open(path.c_str()));
        loaded = *TrackList::Get(*st.project).Any<WaveTrack>().begin();
        const auto processed = loaded->GetClip(0);
        CHECK(processed->GetSourceName().ToStdWstring()==L"Pickup.wav" && processed->GetGroupId()==42);
        CHECK(!processed->HasPitchOrSpeed() && processed->StudioTakes().size()==1);
        CHECK(processed->StudioTakes()[0]->StudioAnchor().detached);
        CHECK(au_take_extract(loaded->GetId(),processed->GetId(),0,2,false));
        WaveTrack* extracted = nullptr;
        for (auto* t : TrackList::Get(*st.project).Any<WaveTrack>()) if (t!=loaded) extracted=t;
        CHECK(extracted && extracted->GetMute());
        const auto audio=extracted->GetClip(0);
        const double expected = .25+(first-.25)*(speed ? 1.25 : 1.);
        CHECK(std::abs(audio->GetPlayStartTime()-expected)<.5/48000);
        CHECK(audio->GetVisibleSampleCount()==sampleCount{24000});
        CHECK(sample(*audio,0)==.25f && sample(*audio,23999)==.25f);
    }
    return 0;
}


// Fail either the final archive block or the following history autosave.
// The two failures own different sets of tracks and must both be retryable.
static int checkPunchRecovery(bool autosave, bool discard) {
    using namespace au_studio;
    auto& st = EngineState::get();
    CHECK(au_project_new(48000));
    const auto id = au_track_add_wave("Pickup",2,44100);
    CHECK(id >= 0 && st.prepareRecordingTake(1,false,2,id));
    capture(*st.recordingTake->track,88200);
    CHECK(au_transport_stop());
    const auto clipId = st.findWaveTrack(id)->GetClip(0)->GetId();
    const auto clip = [&] { return st.findClip(st.findWaveTrack(id),clipId); };
    std::vector<size_t> sources;
    const AUPunchSpec spec{id,clipId,1.5,2.,.024,.015,2,0,2};
    st.preparePunch(spec,sources);
    CHECK(st.recordingTake->punch->rate == 44100);
    const size_t length = st.recordingTake->punch->length();
    capture(*st.recordingTake->track,length);
    st.recordingTake->clip->Flush();
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    const auto sql = [db](const char* statement){
        return sqlite3_exec(db,statement,nullptr,nullptr,nullptr)==SQLITE_OK;
    };
    CHECK(sql(autosave ?
        "CREATE TEMP TRIGGER fail_punch BEFORE INSERT ON autosave BEGIN SELECT RAISE(ABORT,'full'); END;" :
        "CREATE TEMP TRIGGER fail_punch BEFORE INSERT ON sampleblocks BEGIN SELECT RAISE(ABORT,'full'); END;"));
    for (int n=0;n<2;n++) {
        CHECK(!au_transport_stop() && st.hasPendingRecording());
        CHECK(st.recordingTake->punch->archived == autosave);
        AUTransportSnapshot state{};
        CHECK(au_transport_poll_fast(&state) && state.recording_pending && !state.recording);
        CHECK(clip()->StudioTakes().size()==(autosave?1:0));
        CHECK(clip()->GetVisibleSampleCount()==sampleCount{88200});
        CHECK(!au_history_undo());
    }
    if (discard) CHECK(au_transport_discard_pending_recording() && !st.recordingTake);
    CHECK(sql("DROP TRIGGER fail_punch"));
    if (!discard) CHECK(au_transport_stop() && st.punchComplete && !st.recordingTake);
    CHECK(TrackList::Get(*st.project).Size()==1);
    CHECK(clip()->StudioTakes().size()==(discard?0:1));
    if (!discard) {
        const auto& folder = *clip()->StudioTakes().front();
        CHECK(folder.GetVisibleSampleCount()==sampleCount{length+22050});
        CHECK(au_history_undo() && clip()->StudioTakes().empty());
        CHECK(au_history_redo() && clip()->StudioTakes().size()==1);
    }
    return 0;
}

static int checkLiveCommands(const std::filesystem::path& dir) {
    auto& st = au_studio::EngineState::get();
    const auto file = dir / "Active take.aup3";
    const auto other = dir / "Unwanted copy.aup3";
    CHECK(au_project_new(48000) && st.prepareRecordingTake(0, true, 2, -1));
    capture(*st.recordingTake->track, 48000);
    CHECK(au_transport_stop() && au_project_save_as(file.c_str()));
    CHECK(st.prepareRecordingTake(0.25, true, 2, -1));
    const auto id = static_cast<int64_t>(st.recordingTake->track->GetId());
    auto clip = st.recordingTake->clip;
    capture(*st.recordingTake->track, 24000);
    CHECK(!au_project_save() && !au_project_save_as(other.c_str()));
    CHECK(!std::filesystem::exists(other));
    CHECK(!au_history_undo() && !au_history_redo() && !au_history_jump_to(0));
    CHECK(!au_track_delete(id) && !au_project_new(48000));
    CHECK(!au_transport_play(0, 1, false) && st.recordingTake && st.recordingTake->clip == clip);
    CHECK(au_label_add(-1, .6, .6, "Keep recording") >= 0);
    CHECK(au_track_set_gain_db(id, -3.f));
    capture(*st.recordingTake->track, 12000);
    CHECK(au_transport_stop() && clip->GetVisibleSampleCount() == sampleCount{36000});
    CHECK(au_history_undo() && au_history_redo() && au_project_save());
    CHECK(au_project_new(48000) && au_project_open(file.c_str()));
    CHECK(TrackList::Get(*st.project).Size() == 3);
    return 0;
}

static int checkEditRecovery(const std::filesystem::path& file) {
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000));
    CHECK(st.prepareRecordingTake(0, true, 2, -1));
    const auto first = static_cast<int64_t>(st.recordingTake->track->GetId());
    capture(*st.recordingTake->track, 48000);
    CHECK(au_transport_stop());
    const auto second = au_track_duplicate(first);
    CHECK(second >= 0 && au_track_set_selected(first, true) && au_track_set_selected(second, true));
    CHECK(au_selection_set(0.25, 0.75, -1, -1));
    CHECK(au_project_save_as(file.c_str()));
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    const auto sql = [db](const char* statement) {
        return sqlite3_exec(db, statement, nullptr, nullptr, nullptr) == SQLITE_OK;
    };
    // Permit the first stereo track, then fail on the next audio block.
    const auto limitWrites = [&] {
        return sql("CREATE TEMP TABLE initial AS SELECT COUNT(*) AS n FROM sampleblocks;"
                   "CREATE TEMP TRIGGER full_disk BEFORE INSERT ON sampleblocks "
                   "WHEN (SELECT COUNT(*) FROM sampleblocks) >= (SELECT n+2 FROM initial) "
                   "BEGIN SELECT RAISE(ABORT,'no space'); END;");
    };
    CHECK(limitWrites());
    AUHistorySnapshot before{}, after{};
    CHECK(au_history_poll_fast(&before) && !before.dirty);
    CHECK(!au_edit_silence(0.25, 0.75));
    CHECK(au_history_poll_fast(&after) && !after.dirty && after.current == before.current);
    CHECK(st.selT0 == 0.25 && st.selT1 == 0.75);
    const auto intact = [&](int64_t id) {
        auto* track = st.findWaveTrack(id);
        if (!track || !track->GetSelected()) return false;
        float value{};
        return track->GetRightmostClip()->GetSamples(0, reinterpret_cast<samplePtr>(&value),
                                                     floatSample, 24000, 1) && value == 0.375f;
    };
    CHECK(intact(first) && intact(second));
    // When only the recovery write fails, preserve the completed edit, its
    // dirty flag and its undo step. The status must clear on a successful retry.
    CHECK(sql("DROP TRIGGER full_disk; DROP TABLE initial;"
              "CREATE TEMP TRIGGER no_recovery BEFORE INSERT ON autosave "
              "BEGIN SELECT RAISE(ABORT,'no space'); END;"));
    CHECK(au_edit_silence(0.25, 0.75));
    CHECK(!intact(first) && !intact(second));
    CHECK(au_history_poll_fast(&after) && after.dirty && after.current == before.current + 1);
    AUTransportSnapshot state{};
    CHECK(au_transport_poll_fast(&state) && state.recovery_failed && !state.recording_pending);
    CHECK(sql("DROP TRIGGER no_recovery"));
    st.resetRecoveryTimer(true);
    au_engine_pump_events();
    CHECK(au_transport_poll_fast(&state) && !state.recovery_failed);
    CHECK(au_history_undo() && intact(first) && intact(second));
    CHECK(au_history_poll_fast(&after) && !after.dirty && after.can_redo);

    CHECK(au_clip_split_at(first, 0.25) && au_clip_split_at(first, 0.75));
    CHECK(au_history_poll_fast(&before));
    CHECK(limitWrites());
    CHECK(!au_track_mix_to_mono(first));
    CHECK(!au_clip_join(first, 0, 1));
    CHECK(au_history_poll_fast(&after) && after.current == before.current);
    auto* track = st.findWaveTrack(first);
    CHECK(track && track->NChannels() == 2 && track->GetNumClips() == 3);
    for (const auto& clip : track->Intervals()) CHECK(clip->NChannels() == 2);
    CHECK(sql("DROP TRIGGER full_disk"));
    CHECK(au_clip_join(first, 0, 1) && au_track_mix_to_mono(first));
    CHECK(st.findWaveTrack(first)->NChannels() == 1 && st.findWaveTrack(first)->GetNumClips() == 1);
    return 0;
}

static int checkSaveFailure(const std::filesystem::path& dir) {
    auto& st = au_studio::EngineState::get();
    const auto original = dir / "First take.aup3";
    const auto retry = dir / "Another take.aup3";
    const auto record = [&](size_t frames) {
        if (!st.prepareRecordingTake(0, true, 2, -1)) return false;
        capture(*st.recordingTake->track, frames);
        return au_transport_stop();
    };
    const auto sql = [&](const char* statement) {
        auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
        return sqlite3_exec(db, statement, nullptr, nullptr, nullptr) == SQLITE_OK;
    };
    const auto duration = [&] { return TrackList::Get(*st.project).GetEndTime(); };
    CHECK(au_project_new(48000) && record(48000) && au_project_save_as(original.c_str()));

    // The first save of a new take can move the entire temporary database.
    // A persistent trigger follows the move and fails its final document write.
    CHECK(au_project_new(48000) && record(96000));
    const auto path = [&] {
        return std::string(sqlite3_db_filename(ProjectFileIO::Get(*st.project).GetConnection().DB(), "main"));
    };
    const auto temp = path();
    CHECK(sql("CREATE TRIGGER full_disk BEFORE INSERT ON project "
              "BEGIN SELECT RAISE(ABORT,'out of disk space'); END;"));
    CHECK(!au_project_save_as(original.c_str()));
    CHECK(path() == temp);
    CHECK(duration() == 2.0 && sql("DROP TRIGGER full_disk"));
    CHECK(au_project_save_as(retry.c_str()));
    CHECK(au_project_open(original.c_str()) && duration() == 1.0);
    CHECK(au_project_open(retry.c_str()) && duration() == 2.0);

    // A failure clearing recovery data must also roll back the saved document.
    CHECK(record(144000) && duration() == 3.0);
    CHECK(sql("CREATE TEMP TRIGGER cleanup_failure BEFORE DELETE ON autosave "
              "BEGIN SELECT RAISE(ABORT,'out of disk space'); END;"));
    CHECK(!au_project_save());
    CHECK(sql("DROP TRIGGER cleanup_failure") && duration() == 3.0);
    CHECK(au_project_new(48000) && au_project_open(retry.c_str()) && duration() == 2.0);

    // Saving a named project copies blocks to an attached database. Abort
    // exactly its final COMMIT after all of the individual writes succeeded.
    struct Fault { bool armed = false, fired = false; } fault;
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    sqlite3_update_hook(db, [](void* data, int, const char* schema, const char* table, sqlite3_int64) {
        if (std::string_view(schema) == "outbound" && std::string_view(table) == "project")
            static_cast<Fault*>(data)->armed = true;
    }, &fault);
    sqlite3_commit_hook(db, [](void* data) {
        auto& state = *static_cast<Fault*>(data);
        if (!state.armed || state.fired) return 0;
        state.fired = true;
        return 1;
    }, &fault);
    const bool saved = au_project_save_as(original.c_str());
    auto* active = ProjectFileIO::Get(*st.project).GetConnection().DB();
    sqlite3_commit_hook(active, nullptr, nullptr);
    sqlite3_update_hook(active, nullptr, nullptr);
    CHECK(fault.fired && !saved && db == active && duration() == 2.0);
    CHECK(au_project_open(original.c_str()) && duration() == 1.0);
    CHECK(au_project_open(retry.c_str()) && duration() == 2.0);
    CHECK(au_project_save_as(original.c_str()));
    CHECK(au_project_new(48000) && au_project_open(original.c_str()) && duration() == 2.0);
    return 0;
}

// Force a write failure partway through an exchange, after the device
// ring has already delivered both channels. Include a final callback and
// multiple unsuccessful retries before restoring space.
static int checkMidTakeFailure(int successfulBlocks) {
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000) && st.prepareRecordingTake(0, true, 2, -1));
    auto& take = *st.recordingTake;
    auto clip = take.clip;
    take.writer = std::make_shared<au_studio::RecordingWriter>(take.track, clip, *AudioIO::Get());
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    const auto sql = std::string("CREATE TEMP TRIGGER full_take BEFORE INSERT ON sampleblocks "
        "WHEN (SELECT COUNT(*) FROM sampleblocks) >= ") + std::to_string(successfulBlocks)
        + " BEGIN SELECT RAISE(ABORT,'no space'); END";
    CHECK(sqlite3_exec(db, sql.c_str(), nullptr, nullptr, nullptr) == SQLITE_OK);
    const auto block = clip->GetSequence(0)->GetIdealAppendLen();
    const auto frames = block + 127 + 512;
    std::vector<float> samples(frames * 2);
    for (size_t i = 0; i < samples.size(); ++i)
        samples[i] = static_cast<float>(i % 1021) / 1024.0f;
    size_t pos = 0;
    for (size_t count : {block - 300, size_t{427}, size_t{512}}) {
        for (size_t ch = 0; ch < 2; ++ch) {
            take.writer->Append(ch, reinterpret_cast<constSamplePtr>(&samples[2 * pos + ch]),
                                floatSample, count, 2, floatSample);
        }
        pos += count;
    }
    CHECK(take.writer->failed());
    take.writer->Flush();
    for (int i = 0; i < 3; ++i) {
        CHECK(!au_transport_stop() && st.hasPendingRecording());
    }
    CHECK(sqlite3_exec(db, "DROP TRIGGER full_take", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(au_transport_stop() && !st.recordingTake);
    CHECK(clip->GetVisibleSampleCount() == sampleCount{frames});
    AUTransportSnapshot retry{};
    CHECK(au_transport_poll_fast(&retry) && retry.playhead == clip->GetPlayEndTime());
    std::vector<float> actual(frames);
    for (size_t ch = 0; ch < 2; ++ch) {
        CHECK(clip->GetSamples(ch, reinterpret_cast<samplePtr>(actual.data()), floatSample, 0, frames));
        for (size_t i = 0; i < frames; ++i) CHECK(actual[i] == samples[2 * i + ch]);
    }
    return 0;
}

static int checkRecordingGaps() {
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000) && st.prepareRecordingTake(1.25, true, 2, -1));
    auto& take = *st.recordingTake;
    auto clip = take.clip;
    take.writer = std::make_shared<au_studio::RecordingWriter>(take.track, clip, *AudioIO::Get());
    std::vector<float> samples(960, 0.25f);
    for (size_t ch = 0; ch < 2; ++ch)
        take.writer->Append(ch, reinterpret_cast<constSamplePtr>(samples.data()),
                            floatSample, samples.size(), 1, floatSample);
    take.writer->Flush();
    take.writer->InsertSilence(1.25, 64.0 / 48000);
    take.writer->InsertSilence(1.25 + 1024.0 / 48000, 32.0 / 48000);
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    CHECK(sqlite3_exec(db, "CREATE TEMP TRIGGER gap_error BEFORE INSERT ON sampleblocks "
                      "BEGIN SELECT RAISE(ABORT,'no space'); END", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(!au_transport_stop() && st.hasPendingRecording() && au_transport_first_dropout() < 0);
    CHECK(sqlite3_exec(db, "DROP TRIGGER gap_error", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(au_transport_stop() && au_transport_first_dropout() == 1.25);
    CHECK(clip->GetPlayStartTime() == 1.25 && clip->GetVisibleSampleCount() == sampleCount{1056});
    std::vector<float> actual(1056);
    for (size_t ch = 0; ch < 2; ++ch) {
        CHECK(clip->GetSamples(ch, reinterpret_cast<samplePtr>(actual.data()), floatSample, 0, actual.size()));
        for (size_t i = 0; i < actual.size(); ++i)
            CHECK(actual[i] == (i < 64 || i >= 1024 ? 0.f : 0.25f));
    }
    CHECK(au_project_new(48000) && au_transport_first_dropout() < 0);
    return 0;
}

static int checkRetry(size_t frames, bool addMarker) {
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000));
    CHECK(st.prepareRecordingTake(0, true, 2, -1));
    const auto id = static_cast<int64_t>(st.recordingTake->track->GetId());
    capture(*st.recordingTake->track, frames / 2);
    if (addMarker) CHECK(au_label_add(-1, 8, 8, "Cue") >= 0);
    capture(*st.recordingTake->track, frames - frames / 2);
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    // SQLite clamps this to the current size. Only this test project runs out of space.
    CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1", nullptr, nullptr, nullptr) == SQLITE_OK);
    AUTransportSnapshot state{};
    if (addMarker) {
        // The stream ended without a user Stop. The first UI poll finalizes it.
        st.activeStreamToken = 12345;
        CHECK(au_transport_poll_fast(&state) && !state.recording && state.recording_pending);
    } else {
        CHECK(!au_transport_stop());
    }
    CHECK(st.recordingTake && au_engine_last_error()[0]);
    CHECK(au_transport_poll_fast(&state) && !state.recording && state.recording_pending);
    const auto stopped = state.generation;
    auto* json = au_transport_state_json();
    CHECK(json);
    rapidjson::Document transport;
    transport.Parse(json);
    au_engine_free_string(json);
    CHECK(transport.IsObject() && !transport["recording"].GetBool() && transport["recordingPending"].GetBool());
    CHECK(transport["recordingInterrupted"].GetBool() == addMarker);
    CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1073741823", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(au_transport_poll_fast(&state) && !state.recording && state.recording_pending);
    CHECK(state.generation == stopped);
    CHECK(au_transport_stop() && !st.recordingTake);
    CHECK(au_transport_poll_fast(&state) && !state.recording && !state.recording_pending);
    const auto intact = [&] {
        auto* track = st.findWaveTrack(id);
        if (!track || std::llround(track->GetEndTime() * 48000) != static_cast<long long>(frames)) return false;
        std::vector<float> samples(frames);
        for (size_t ch = 0; ch < 2; ++ch) {
            if (!track->GetRightmostClip()->GetSamples(ch, reinterpret_cast<samplePtr>(samples.data()),
                                                       floatSample, 0, frames)) return false;
            for (float value : samples) if (value != (ch ? -0.25f : 0.375f)) return false;
        }
        return true;
    };
    CHECK(intact());
    CHECK(au_history_undo() && !st.findWaveTrack(id));
    CHECK(au_history_redo() && intact());
    if (addMarker) {
        CHECK(au_track_set_selected(id, false));
        CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1", nullptr, nullptr, nullptr) == SQLITE_OK);
        auto* result = au_nyquist_run_prompt("(mult *track* 0.8)", 0, 10, -1, -1);
        CHECK(result);
        rapidjson::Document doc;
        doc.Parse(result);
        au_engine_free_string(result);
        CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1073741823", nullptr, nullptr, nullptr) == SQLITE_OK);
        CHECK(doc.IsObject() && !doc["ok"].GetBool() && doc["error"].GetStringLength() > 0);
        CHECK(intact());
        CHECK(!st.findWaveTrack(id)->GetSelected());
    }
    return 0;
}

static int checkDiscard(bool newTrack) {
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000));
    CHECK(st.prepareRecordingTake(0, true, 1, -1));
    const auto id = static_cast<int64_t>(st.recordingTake->track->GetId());
    capture(*st.recordingTake->track, 48000);
    CHECK(au_transport_stop());
    CHECK(st.prepareRecordingTake(1, newTrack, 1, id));
    CHECK(!au_transport_discard_pending_recording() && st.recordingTake);
    capture(*st.recordingTake->track, 144000);
    CHECK(au_label_add(-1, 0.5, 0.5, "Keep this marker") >= 0);
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(!au_transport_stop() && st.hasPendingRecording());
    CHECK(au_transport_discard_pending_recording() && !st.recordingTake);
    au_engine_pump_events();
    AUTransportSnapshot state{};
    CHECK(au_transport_poll_fast(&state) && !state.recording && !state.recording_pending);
    CHECK(TrackList::Get(*st.project).Size() == 2);
    CHECK(st.findWaveTrack(id)->NIntervals() == 1 && st.findWaveTrack(id)->GetEndTime() == 1.0);
    CHECK(!au_transport_discard_pending_recording());
    AUHistorySnapshot history{};
    CHECK(au_history_poll_fast(&history) && history.dirty);
    CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1073741823", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(au_history_undo() && TrackList::Get(*st.project).Size() == 1);
    CHECK(au_history_redo() && TrackList::Get(*st.project).Size() == 2);
    return 0;
}

static int checkMultipleInputs(bool failure) {
    using namespace au_studio;
    auto& st = EngineState::get();
    CHECK(au_project_new(48000));
    const auto first = au_track_add_wave("Kick",1,48000);
    const auto second = au_track_add_wave("Snare",1,48000);
    const AURecordingInput invalid[]{{first,2,1},{second,2,1}};
    const AURecordingInput duplicate[]{{first,2,1},{first,1,1}};
    const AURecordingInput group[]{{first,2,1},{second,0,1},{-1,3,1},{-1,1,1}};
    std::vector<size_t> map;
    CHECK(!st.prepareRecordingInputs(1.5,invalid,2,map) && !st.recordingTake);
    CHECK(!st.prepareRecordingInputs(1.5,duplicate,2,map) && !st.recordingTake);
    CHECK(st.prepareRecordingInputs(1.5,group,4,map));
    CHECK(TrackList::Get(*st.project).Size()==4);
    st.finishRecordingTake(false);
    CHECK(TrackList::Get(*st.project).Size()==2);
    CHECK(st.prepareRecordingInputs(1.5,group,4,map));
    auto& take = *st.recordingTake;
    std::vector<std::shared_ptr<WaveClip>> clips;
    std::vector<std::pair<int64_t,bool>> meters;
    CaptureProbe io;
    io.mNumCaptureChannels = 4;
    take.each([&](auto& lane) {
        clips.push_back(lane.clip);
        lane.writer = std::make_shared<RecordingWriter>(lane.track,lane.clip,*AudioIO::Get());
        meters.emplace_back(lane.track->GetId(),false);
        io.mCaptureChannelLayout.push_back({io.mCaptureSequences.size(),0});
        io.mCaptureSequences.push_back(lane.writer);
    });
    CHECK(io.AssignCaptureInputs(map,4));
    CHECK(!io.AssignCaptureInputs({3,4,0,1},4));
    st.captureMeter->prepareTracks(meters);
    std::vector<float> frame{.125f,.25f,.375f,.5f};
    io.PushInputMeterValues(st.captureMeter,frame.data(),1,{});
    AUMeterSnapshot output{};
    CHECK(au_meter_poll_fast(&output) && output.track_count >= 4);
    for (size_t i=0;i<4;++i) {
        CHECK(output.tracks[i].track_id == meters[i].first);
        CHECK(std::abs(output.tracks[i].meter.peak_l - 20*std::log10(frame[map[i]])) < .001);
    }
    const size_t block = clips.front()->GetSequence(0)->GetIdealAppendLen();
    auto* db = ProjectFileIO::Get(*st.project).GetConnection().DB();
    if (failure) {
        CHECK(sqlite3_exec(db,"CREATE TEMP TRIGGER input_disk BEFORE INSERT ON sampleblocks "
            "WHEN (SELECT COUNT(*) FROM sampleblocks) >= 2 BEGIN SELECT RAISE(ABORT,'no space'); END",
            nullptr,nullptr,nullptr)==SQLITE_OK);
    }
    const size_t frames = !failure && std::getenv("STUDIO_LONG_CAPTURE") ? 48000*1800 : block+1039;
    // Uneven exchange blocks, independent clicks and a last-frame sentinel.
    const auto signal = [frames](size_t pos, size_t ch) {
        return (pos == 0 || pos == frames-1 || pos%48000==ch*127+3) ? float(ch+1)/8 : 0.f;
    };
    constexpr size_t step = 8191;
    std::vector<float> wire(4*step);
    for (size_t pos=0;pos<frames;pos+=step) {
        const auto len = std::min(step,frames-pos);
        for (size_t i=0;i<len;++i)
            for (size_t c=0;c<4;++c) wire[4*i+c]=signal(pos+i,c);
        for (size_t i=0;i<4;++i) {
            auto input = io.mTrackChannelSourceMap[i][0];
            io.mCaptureSequences[i]->Append(0,reinterpret_cast<constSamplePtr>(wire.data()+input),
                                           floatSample,len,4,floatSample);
        }
    }
    if (failure) {
        CHECK(take.anyWriterFailed() && !take.writer->failed());
        for (int i=0;i<2;++i) CHECK(!au_transport_stop() && st.hasPendingRecording());
        CHECK(sqlite3_exec(db,"DROP TRIGGER input_disk",nullptr,nullptr,nullptr)==SQLITE_OK);
    }
    CHECK(au_transport_stop() && !st.recordingTake);
    for(size_t i=0;i<4;++i) {
        CHECK(clips[i]->GetPlayStartTime()==1.5);
        CHECK(clips[i]->GetVisibleSampleCount()==sampleCount{frames});
        for (size_t pos=0;pos<frames;pos+=step) {
            const auto n = std::min(step,frames-pos);
            CHECK(clips[i]->GetSamples(0,reinterpret_cast<samplePtr>(wire.data()),floatSample,pos,n));
            for (size_t j=0;j<n;++j) CHECK(wire[j]==signal(pos+j,map[i]));
        }
    }
    CHECK(au_history_undo() && TrackList::Get(*st.project).Size()==2);
    CHECK(au_history_redo() && TrackList::Get(*st.project).Size()==4);
    std::cout << "[TEST] 4 inputs x " << frames << " frames, retry=" << failure << std::endl;
    return 0;
}


int main(int argc, char** argv) {
    TestWorkspace workspace;
    CHECK(argc == 2 && au_engine_init(argv[1]));
    struct Shutdown {
        ~Shutdown() { au_engine_shutdown(); }
    } shutdown;
    CHECK(CaptureProbe{}.seekWhileStopping());
    CHECK(checkDropouts() == 0);
    CHECK(checkMonitorClick() == 0);
    CHECK(checkOverdubPause() == 0);
    CHECK(checkRecordedTail() == 0);
    CHECK(checkLookaheadPlayback() == 0);
    CHECK(checkMultipleInputs(true) == 0);
    CHECK(checkMultipleInputs(false) == 0);
    CHECK(checkMidTakeFailure(0) == 0);
    CHECK(checkMidTakeFailure(1) == 0);
    CHECK(checkRecordingGaps() == 0);
    CHECK(checkPunchAndComp(workspace.dir) == 0);
    {
        CHECK(au_project_new(48000));
        const auto id = au_track_add_wave("Frozen monitor",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",id,0,1,-1,-1,"{}"));
        CHECK(au_track_freeze(id,0));
        auto& st = au_studio::EngineState::get();
        const auto& playback = st.findWaveTrack(id)->ForStudioPlayback();
        CHECK(playback.GetId()==id);
        CHECK(st.prepareRecordingTake(0,true,1,-1));
        CHECK(au_track_set_mute(id,true) && playback.GetMute());
        CHECK(au_track_set_solo(id,true) && playback.GetSolo());
        CHECK(au_track_set_solos(nullptr,0) && !playback.GetSolo());
        CHECK(au_track_set_mute(id,false) && !playback.GetMute());
        CHECK(au_transport_stop());
    }
    for (bool autosave : {false,true}) for (bool discard : {false,true})
        CHECK(checkPunchRecovery(autosave,discard)==0);
    CHECK(checkLiveCommands(workspace.dir) == 0);
    {
        using namespace std::chrono_literals;
        au_studio::EngineState::RecordingTake take{};
        const auto start = take.lastInput;
        CHECK(!take.inputStalled(0, false, start + 9s));
        CHECK(take.inputStalled(0, false, start + 10s));
        CHECK(!take.inputStalled(1, false, start + 10s));
        CHECK(!take.inputStalled(1, true, start + 20s));
        CHECK(!take.inputStalled(1, false, start + 22s));
        CHECK(!take.inputStalled(256, false, start + 30s));
        CHECK(take.inputStalled(256, false, start + 33s));
    }
    auto& st = au_studio::EngineState::get();
    CHECK(au_project_new(48000));
    // A delayed UI poll can be lapped by the callback. Keep reporting the
    // available samples, but don't present the measurement as complete.
    st.playbackMeter->start(48000);
    std::vector<float> signal(au_studio::ScopeBuffer::capacity + 17);
    for (size_t i = 0; i < signal.size(); ++i)
        signal[i] = i % 48 < 24 ? 0.25f : -0.25f;
    st.playbackMeter->push(0, {signal.data(), signal.size(), 1, {}}, {});
    AULoudnessSnapshot live{};
    CHECK(au_loudness_poll_fast(&live) && live.has_signal && live.incomplete);
    CHECK(au_loudness_poll_fast(&live) && live.incomplete);
    au_loudness_reset();
    CHECK(au_loudness_poll_fast(&live) && !live.has_signal && !live.incomplete);
    st.playbackMeter->push(0, {signal.data(), 24000, 1, {}}, {});
    CHECK(au_loudness_poll_fast(&live) && live.has_signal && !live.incomplete);
    st.playbackMeter->stop();
    CHECK(au_project_new(48000));
    CHECK(au_loudness_poll_fast(&live) && !live.has_signal && !live.incomplete);
    CHECK(st.prepareRecordingTake(1, true, 2, -1));
    st.finishRecordingTake(true);
    CHECK(TrackList::Get(*st.project).empty());
    AUHistorySnapshot history{};
    CHECK(au_history_poll_fast(&history) && !history.dirty && !history.can_undo);

    const auto id = au_track_add_wave("Guitar", 2, 44100);
    CHECK(id >= 0);
    CHECK(!st.prepareRecordingTake(0, false, 2, id + 1000));
    CHECK(st.prepareRecordingTake(1, false, 1, id));
    CHECK(st.recordingTake->track->GetRate() == 44100);
    CHECK(st.recordingTake->track->NChannels() == 2);
    capture(*st.recordingTake->track, 4410);
    st.finishRecordingTake(true);
    auto* track = st.findWaveTrack(id);
    CHECK(track && track->NIntervals() == 1);
    CHECK(track->GetStartTime() == 1.0 && std::abs(track->GetEndTime() - 1.1) < 1e-8);

    // A failed device start must not modify the existing clip or history.
    CHECK(st.prepareRecordingTake(3, false, 2, id));
    st.finishRecordingTake(false);
    CHECK(track->NIntervals() == 1);
    CHECK(au_history_poll_fast(&history) && history.current == 2);

    CHECK(st.prepareRecordingTake(3, false, 2, id));
    capture(*st.recordingTake->track, 22050);
    st.finishRecordingTake(true);
    CHECK(track->NIntervals() == 2 && track->GetEndTime() == 3.5);
    AUTransportSnapshot stopped{};
    CHECK(au_transport_poll_fast(&stopped) && stopped.playhead == 3.5);
    CHECK(st.prepareRecordingTake(stopped.playhead, false, 2, id));
    CHECK(st.recordingTake->track.get() == track && !st.recordingTake->createdTrack);
    st.finishRecordingTake(false);
    float peak[3]{};
    CHECK(au_waveform_get_track_peaks(id, 0, 1.2, 2.9, 1, peak) && peak[1] == 0);
    CHECK(au_waveform_get_track_peaks(id, 1, 3.1, 3.4, 1, peak) && peak[0] == -0.25f);
    CHECK(au_history_undo() && st.findWaveTrack(id)->NIntervals() == 1);
    CHECK(au_history_redo() && st.findWaveTrack(id)->NIntervals() == 2);

    // Starting inside existing material records in parallel.
    CHECK(st.prepareRecordingTake(1.05, false, 2, id));
    CHECK(st.recordingTake->createdTrack);
    capture(*st.recordingTake->track, 4800);
    st.finishRecordingTake(true);
    CHECK(TrackList::Get(*st.project).Size() == 2);
    CHECK(st.findWaveTrack(id)->GetEndTime() == 3.5);
    CHECK(au_history_undo() && TrackList::Get(*st.project).Size() == 1);
    const auto file = workspace.dir / "Take.aup3";
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_project_new(48000) && au_project_open(file.c_str()));
    CHECK(TrackList::Get(*st.project).GetEndTime() == 3.5);
    CHECK(checkRetry(201600, false) == 0);
    CHECK(checkRetry(1440000, true) == 0);
    CHECK(checkDiscard(false) == 0);
    CHECK(checkDiscard(true) == 0);
    CHECK(checkEditRecovery(workspace.dir / "Stereo session.aup3") == 0);
    CHECK(checkSaveFailure(workspace.dir) == 0);
    return 0;
}
