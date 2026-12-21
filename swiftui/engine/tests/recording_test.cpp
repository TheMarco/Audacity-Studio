#include "engine_internal.h"
#include "test_workspace.h"

#include <iostream>

#define CHECK(expr) do { \
    if (!(expr)) { \
        std::cerr << "[FAIL] " << __LINE__ << ": " #expr << " | " << au_engine_last_error() << std::endl; \
        return 1; \
    } \
} while (false)

static void capture(WaveTrack& track, size_t frames) {
    for (size_t ch = 0; ch < track.NChannels(); ++ch) {
        std::vector<float> audio(frames, ch == 0 ? 0.375f : -0.25f);
        track.Append(ch, reinterpret_cast<constSamplePtr>(audio.data()), floatSample, frames, 1, floatSample);
    }
}

int main(int argc, char** argv) {
    TestWorkspace workspace;
    CHECK(argc == 2 && au_engine_init(argv[1]));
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
    au_engine_shutdown();
    return 0;
}
