#include "engine_internal.h"
#include "recording_writer.h"
#include "test_workspace.h"
#include "au3-audio-io/AudioIO.h"
#include "au3-math/Resample.h"
#include "au3-realtime-effects/RealtimeEffectManager.h"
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

    size_t feed(size_t frames) {
        std::vector<float> input(frames), scratch(frames);
        return DrainInputBuffers(reinterpret_cast<constSamplePtr>(input.data()),
                                 frames, 0, scratch.data());
    }
};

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

int main(int argc, char** argv) {
    TestWorkspace workspace;
    CHECK(argc == 2 && au_engine_init(argv[1]));
    struct Shutdown {
        ~Shutdown() { au_engine_shutdown(); }
    } shutdown;
    CHECK(checkDropouts() == 0);
    CHECK(checkOverdubPause() == 0);
    CHECK(checkRecordedTail() == 0);
    CHECK(checkLookaheadPlayback() == 0);
    CHECK(checkMidTakeFailure(0) == 0);
    CHECK(checkMidTakeFailure(1) == 0);
    CHECK(checkRecordingGaps() == 0);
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
