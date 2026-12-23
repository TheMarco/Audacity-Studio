#include "engine_internal.h"
#include "test_workspace.h"
#include "au3-audio-io/AudioIO.h"
#include "au3-project-file-io/ProjectFileIO.h"
#include "au3-project-file-io/DBConnection.h"
#include <sqlite3.h>

#include <cmath>
#include <iostream>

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
    CaptureProbe() {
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

    size_t feed(size_t frames) {
        std::vector<float> input(frames), scratch(frames);
        return DrainInputBuffers(reinterpret_cast<constSamplePtr>(input.data()),
                                 frames, 0, scratch.data());
    }
};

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
    return 0;
}

static void capture(WaveTrack& track, size_t frames) {
    for (size_t ch = 0; ch < track.NChannels(); ++ch) {
        std::vector<float> audio(frames, ch == 0 ? 0.375f : -0.25f);
        track.Append(ch, reinterpret_cast<constSamplePtr>(audio.data()), floatSample, frames, 1, floatSample);
    }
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
        CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1", nullptr, nullptr, nullptr) == SQLITE_OK);
        auto* result = au_nyquist_run_prompt("(mult *track* 0.8)", 0, 10, -1, -1);
        CHECK(result);
        rapidjson::Document doc;
        doc.Parse(result);
        au_engine_free_string(result);
        CHECK(sqlite3_exec(db, "PRAGMA max_page_count=1073741823", nullptr, nullptr, nullptr) == SQLITE_OK);
        CHECK(doc.IsObject() && !doc["ok"].GetBool() && doc["error"].GetStringLength() > 0);
        CHECK(intact());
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

int main(int argc, char** argv) {
    TestWorkspace workspace;
    CHECK(argc == 2 && au_engine_init(argv[1]));
    CHECK(checkDropouts() == 0);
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
    au_engine_shutdown();
    return 0;
}
