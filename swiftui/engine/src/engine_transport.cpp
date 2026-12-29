#include "engine_internal.h"
#include <stdexcept>
#include "au3-project-history/UndoManager.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-audio-io/PlaybackSchedule.h"
#include "au3-audio-io/ProjectAudioIO.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-import-export/ExportPluginHelpers.h"
#include "au3-import-export/ExportUtils.h"
#include "au3-mixer/Mix.h"
#include "au3-mixer/AudioIOSequences.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-stretching-sequence/StretchingSequence.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-utility/MemoryX.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"
#include "recording_writer.h"

#include "defaultplaybackpolicy.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <limits>
#include <vector>

namespace au_studio {

// ============================================================================
// Lock-Free EngineMeterSender (ZERO mutexes & ZERO allocations on audio thread)
// ============================================================================

void EngineMeterSender::prepareTracks(const std::vector<std::pair<int64_t, bool>>& trackStereoList) {
    // Called on main thread before AudioIO::StartStream
    int count = static_cast<int>(std::min(trackStereoList.size(), kMaxTrackSlots));
    m_trackSlotCount.store(0, std::memory_order_release);
    for (int i = 0; i < count; ++i) {
        auto& slot = m_trackSlots[i];
        slot.trackId.store(trackStereoList[i].first, std::memory_order_relaxed);
        slot.peakL.store(-120.0f, std::memory_order_relaxed);
        slot.peakR.store(-120.0f, std::memory_order_relaxed);
        slot.rmsL.store(-120.0f, std::memory_order_relaxed);
        slot.rmsR.store(-120.0f, std::memory_order_relaxed);
        slot.flags.store(trackStereoList[i].second ? 2u : 0u, std::memory_order_relaxed);
    }
    for (size_t i = static_cast<size_t>(count); i < kMaxTrackSlots; ++i) {
        m_trackSlots[i].trackId.store(-1, std::memory_order_relaxed);
    }
    m_trackSlotCount.store(count, std::memory_order_release);
}

void EngineMeterSender::push(uint8_t channel, const InterleavedSampleData& data, const std::optional<TrackId>& trackId) {
    if (!data.buffer || data.frames == 0 || data.nChannels == 0) return;

    const size_t stride = data.nChannels;
    const size_t frames = data.frames;

    float peak = 0.0f;
    double sumSq = 0.0;
    for (size_t i = 0; i < frames; ++i) {
        const float s = data.buffer[i * stride];
        const float a = std::abs(s);
        if (a > peak) peak = a;
        sumSq += double(s) * double(s);
    }

    const float rms = static_cast<float>(std::sqrt(sumSq / static_cast<double>(frames)));
    const float peakDb = linearToDb(peak);
    const float rmsDb = linearToDb(rms);
    const bool clip = (peak >= 0.999f);

    if (!trackId.has_value()) {
        // Master / Input bus metering
        if (channel == 0) {
            AtomicMeterSlot::atomicMax(m_master.peakL, peakDb);
            AtomicMeterSlot::atomicMax(m_master.rmsL, rmsDb);
            m_scope.push(data.buffer, frames, stride);
            if (stride == 1) {
                AtomicMeterSlot::atomicMax(m_master.peakR, peakDb);
                AtomicMeterSlot::atomicMax(m_master.rmsR, rmsDb);
            } else {
                m_master.flags.fetch_or(2u, std::memory_order_relaxed);
            }
        } else if (channel == 1) {
            m_master.flags.fetch_or(2u, std::memory_order_relaxed);
            AtomicMeterSlot::atomicMax(m_master.peakR, peakDb);
            AtomicMeterSlot::atomicMax(m_master.rmsR, rmsDb);
        }
        if (clip) {
            m_master.flags.fetch_or(1u, std::memory_order_relaxed);
        }
    } else {
        // Per-track lock-free lookup in pre-registered fixed array (zero heap alloc, zero mutex!)
        const int64_t tid = trackId->value;
        const int count = m_trackSlotCount.load(std::memory_order_acquire);
        for (int i = 0; i < count; ++i) {
            if (m_trackSlots[i].trackId.load(std::memory_order_relaxed) == tid) {
                auto& slot = m_trackSlots[i];
                if (channel == 0) {
                    AtomicMeterSlot::atomicMax(slot.peakL, peakDb);
                    AtomicMeterSlot::atomicMax(slot.rmsL, rmsDb);
                    if (stride == 1 && ((slot.flags.load(std::memory_order_relaxed) & 2u) == 0)) {
                        AtomicMeterSlot::atomicMax(slot.peakR, peakDb);
                        AtomicMeterSlot::atomicMax(slot.rmsR, rmsDb);
                    }
                } else if (channel == 1) {
                    slot.flags.fetch_or(2u, std::memory_order_relaxed);
                    AtomicMeterSlot::atomicMax(slot.peakR, peakDb);
                    AtomicMeterSlot::atomicMax(slot.rmsR, rmsDb);
                }
                if (clip) {
                    slot.flags.fetch_or(1u, std::memory_order_relaxed);
                }
                break;
            }
        }
    }
}

void EngineMeterSender::start(double sampleRate) {
    m_sampleRate.store(sampleRate, std::memory_order_relaxed);
    m_master.resetValues();
    m_master.flags.store(0u, std::memory_order_relaxed);
    const int count = m_trackSlotCount.load(std::memory_order_acquire);
    for (int i = 0; i < count; ++i) {
        m_trackSlots[i].resetValues();
    }
    m_scope.reset();
}

void EngineMeterSender::stop() {
    m_master.resetValues();
    const int count = m_trackSlotCount.load(std::memory_order_acquire);
    for (int i = 0; i < count; ++i) {
        m_trackSlots[i].resetValues();
    }
}

ChannelMeterValues EngineMeterSender::pollMaster() {
    return m_master.consume();
}

std::map<int64_t, ChannelMeterValues> EngineMeterSender::pollTracks() {
    std::map<int64_t, ChannelMeterValues> out;
    const int count = m_trackSlotCount.load(std::memory_order_acquire);
    for (int i = 0; i < count; ++i) {
        int64_t tid = m_trackSlots[i].trackId.load(std::memory_order_relaxed);
        if (tid >= 0) {
            out[tid] = m_trackSlots[i].consume();
        }
    }
    return out;
}

int EngineMeterSender::pollTracksFast(AUTrackMeterData* outTracks, int maxTracks) {
    if (!outTracks || maxTracks <= 0) return 0;
    const int count = std::min(m_trackSlotCount.load(std::memory_order_acquire), maxTracks);
    int written = 0;
    for (int i = 0; i < count; ++i) {
        int64_t tid = m_trackSlots[i].trackId.load(std::memory_order_relaxed);
        if (tid < 0) continue;
        ChannelMeterValues v = m_trackSlots[i].consume();
        outTracks[written].track_id = tid;
        outTracks[written].meter.peak_l = v.peakL;
        outTracks[written].meter.peak_r = v.peakR;
        outTracks[written].meter.rms_l = v.rmsL;
        outTracks[written].meter.rms_r = v.rmsR;
        outTracks[written].meter.clipped = v.clipped;
        ++written;
    }
    return written;
}

int EngineMeterSender::readScopeSamples(float* outL, float* outR, int maxFrames) {
    if (!outL || !outR || maxFrames <= 0) return 0;
    return static_cast<int>(m_scope.latest(outL, outR, static_cast<size_t>(maxFrames)));
}

size_t EngineMeterSender::drainNewScopeSamples(uint64_t& cursor,
                                               std::vector<float>& outL,
                                               std::vector<float>& outR,
                                               double& outSampleRate) {
    outSampleRate = m_sampleRate.load(std::memory_order_relaxed);
    return m_scope.drain(cursor, outL, outR);
}

// ============================================================================
// Centralized Safe Stream Teardown (Fixes Pause->Stop->Play & Dangling Track Refs)
// ============================================================================

static EngineState::RecordingTarget makeDestination(const std::shared_ptr<AudacityProject>& project, double start,
                                                      int channels, WaveTrack* target, const std::string& nameHint) {
    auto& tracks = TrackList::Get(*project);
    auto track = target ? target->SharedPointer<WaveTrack>()
                        : WaveTrackFactory::Get(*project).Create(channels, floatSample, ProjectRate::Get(*project).GetRate());
    if (!target) {
        track->SetName(utf8ToWx(nameHint.empty() ? "Recording " + std::to_string(tracks.Size() + 1) : nameHint));
        setTrackColor(*track, 0);
    }
    // Always start a distinct clip. Otherwise recording in a gap appends to
    // the previous take and inherits its trim, stretch and envelope.
    wxString name;
    int number = 1;
    do {
        name = track->GetName() + wxString::Format(wxT(" #%d"), number++);
    } while (track->HasClipNamed(name));
    auto clip = track->CreateClip(track->SnapToSample(start), name);
    track->InsertInterval(clip, true, true);
    if (!target) tracks.Add(track);
    return {std::move(track), std::move(clip), !target};
}

bool EngineState::prepareRecordingTake(double start, bool newTrack, int channels, int64_t targetId) {
    if (!project || recordingTake || !std::isfinite(start) || start < 0 || (channels != 1 && channels != 2)) {
        setError("Invalid recording position or channel count");
        return false;
    }
    auto& tracks = TrackList::Get(*project);
    WaveTrack* target = nullptr;
    if (!newTrack && targetId >= 0) {
        target = findWaveTrack(targetId);
        if (!target) {
            setError("The armed recording track no longer exists");
            return false;
        }
    } else if (!newTrack) {
        for (auto* selected : tracks.Selected<WaveTrack>()) {
            target = selected;
            break;
        }
    }
    if (target) {
        channels = static_cast<int>(target->NChannels());
        // Append always writes to the rightmost clip. Preserve existing
        // material in front of the cursor by recording on a separate track.
        if (target->SnapToSample(start) < target->GetEndTime()) target = nullptr;
    }

    recordingTake = RecordingTake{makeDestination(project, start, channels, target, {})};
    return true;
}

bool EngineState::RecordingTake::anyWriterFailed() const {
    return (writer && writer->failed()) || std::any_of(others.begin(), others.end(),
        [](const auto& dest) { return dest.writer && dest.writer->failed(); });
}

bool EngineState::prepareRecordingInputs(double start, const AURecordingInput* inputs, int count,
                                         std::vector<size_t>& sources) {
    if (!project || recordingTake || !inputs || count < 1 || count > 32 ||
        !std::isfinite(start) || start < 0 || start >= 86400) {
        setError("Choose a recording position and one or more inputs.");
        return false;
    }
    const auto rate = ProjectRate::Get(*project).GetRate();
    std::vector<WaveTrack*> targets;
    std::vector<std::string> names;
    std::vector<size_t> map;
    for (int i = 0; i < count; ++i) {
        const auto [id, channel, width] = inputs[i];
        if (channel < 0 || channel > 31 || width < 1 || width > 2 || channel + width > 32) {
            setError("Choose a mono input or an adjacent stereo pair within inputs 1 to 32.");
            return false;
        }
        for (int j = 0; j < width; ++j) {
            if (std::find(map.begin(), map.end(), channel+j) != map.end()) {
                setError("Choose each hardware input only once.");
                return false;
            }
            map.push_back(channel+j);
        }
        WaveTrack* target = id < 0 ? nullptr : findWaveTrack(id);
        if (id < -1 || (id >= 0 && (!target || target->NChannels() != width ||
            std::any_of(inputs, inputs+i, [id](auto& prev) { return prev.track_id == id; })))) {
            setError("Arm different tracks with channel counts matching each input.");
            return false;
        }
        std::string name = "Input " + std::to_string(channel + 1);
        if (width == 2) name += " + " + std::to_string(channel + 2);
        if (target && (target->GetRate() != rate || target->SnapToSample(start) < target->GetEndTime())) {
            name = wxToUtf8(target->GetName()) + " · " + name;
            target = nullptr;
        }
        targets.push_back(target);
        names.push_back(std::move(name));
    }
    // Validate everything before touching the project. A failed device start
    // removes every destination without disturbing clips already on the lane.
    bool ready = false;
    auto rollback = finally([&] { if (!ready) finishRecordingTake(false); });
    recordingTake = RecordingTake{makeDestination(project,start,inputs[0].channels,targets.front(),names.front())};
    recordingTake->others.reserve(count-1);
    for (int i = 1; i < count; ++i) {
        recordingTake->others.push_back(makeDestination(project,start,inputs[i].channels,targets[i],names[i]));
    }
    sources = std::move(map);
    ready = true;
    return true;
}

void EngineState::finishRecordingTake(bool commit) {
    if (!recordingTake) return;
    auto& take = *recordingTake;
    punchComplete = false;
    if (commit) {
        take.each([](auto& item) {
            if (item.writer) item.writer->finish();
            else item.clip->Flush();
        });
    }
    if (commit && take.clip->GetVisibleSampleCount() > 0) {
        // Publish history only after the last block is safe. Keep the take
        // alive if the autosave in PushState fails so Stop can retry it.
        if (take.punch) archivePunch();
        take.each([](auto& item) { item.track->CheckStudioRender(); });
        ProjectHistory::Get(*project).PushState(
            TranslatableString::untranslatable(take.punch ? "Recorded Takes" : take.others.empty() ? "Recorded Audio" : "Recorded Multiple Inputs"),
            TranslatableString::untranslatable("Record"));
        // The last UI poll predates the final buffer exchange. Use the
        // committed boundary so another take can append to the armed track.
        punchComplete = take.punch && take.punch->archived;
        playheadFallback = punchComplete ? take.punch->spec.until : take.clip->GetPlayEndTime();
        firstRecordingDropout = -1;
        take.each([&](auto& item) {
            if (item.writer && item.writer->firstDropout() >= 0)
                firstRecordingDropout = firstRecordingDropout < 0 ? item.writer->firstDropout()
                    : std::min(firstRecordingDropout, item.writer->firstDropout());
        });
        recordingTake.reset();
        resetRecoveryTimer();
        return;
    }
    const bool edited = take.pendingEdits;
    take.each([&](auto& item) {
        if (take.punch && take.punch->archived) {
            const auto& spec = take.punch->spec;
            if (auto owner = findClip(findWaveTrack(spec.track_id),spec.clip_id); owner && !owner->StudioTakes().empty())
                owner->StudioTakes().pop_back();
        } else if (item.createdTrack) TrackList::Get(*project).Remove(*item.track);
        else item.track->RemoveInterval(item.clip);
    });
    recordingTake.reset();
    if (edited) {
        // Discarding a take must work even while the project disk is full.
        // Preserve markers and mixer edits without another database write.
        ProjectHistory::Get(*project).PushState(
            TranslatableString::untranslatable("Edits During Recording"),
            TranslatableString::untranslatable("Edit"), UndoPush::NOAUTOSAVE);
        resetRecoveryTimer(true);
    }
}

void requireStoppedRecording(const EngineState& st) {
    if (st.recordingTake) {
        throw std::runtime_error(st.hasPendingRecording()
            ? "Retry saving or discard the pending take before continuing."
            : "Recording is still running. Press Stop before continuing.");
    }
}

// Editing commands may stop playback. They must never finalize a take as
// a side effect (Undo would then immediately remove the new recording).
void stopStreamAndReset(EngineState& st) {
    requireStoppedRecording(st);
    finishRecordingAndStop(st);
}

void finishRecordingAndStop(EngineState& st) {
    auto* aio = AudioIO::Get();
    if (aio) {
        // CRITICAL (P0.2): Unpause BEFORE StopStream so RealtimeEffectManager::SetSuspended(false) runs
        // while mOwningProject is still locked, AND clear mPaused unconditionally!
        aio->SetPaused(false);
        if (aio->IsBusy() || aio->IsStreamActive() || aio->IsMonitoring()) {
            double pos = aio->GetStreamTime();
            if (pos >= 0.0 && std::isfinite(pos)) {
                st.playheadFallback = pos;
            }
            if (aio->IsMonitoring()) {
                aio->StopMonitoring();
            }
            if (aio->IsBusy() || aio->IsStreamActive()) {
                aio->StopStream();
                aio->WaitWhileBusy();
            }
        }
        aio->SetPaused(false);
        // Drain any stale PortAudio DAC callback timestamps left over from the stopped stream
        AudioIoCallback::AudioCallbackInfo stale{};
        while (aio->GetAudioCallbackInfoQueue().Get(stale)) {}
    }

    if (st.captureMeter) st.captureMeter->prepareTracks({});
    st.shuttle = 0.;
    st.monitoredPictureEnd = 0.;
    if (st.previewReturnTime) {
        st.playheadFallback = *st.previewReturnTime;
        st.previewReturnTime.reset();
    }
    // A failed flush is retried explicitly by Stop or Save, never on every UI poll.
    st.activeStreamToken = -1;
    st.recordingInterrupted = false;
    st.firstRecordingDropout = -1;
    if (st.project) {
        ProjectAudioIO::Get(*st.project).SetAudioIOToken(0);
    }
    st.retainedPlaybackTracks.clear();
    st.playbackClockTarget.reset();
    st.consumedSamplesSoFar = 0;
    ++st.transportGeneration;

    try {
        st.finishRecordingTake(true);
    } catch (...) {
        if (st.recordingTake) st.recordingTake->writeFailed = true;
        throw;
    }
}

static bool tryStopStream(EngineState& st) {
    try {
        finishRecordingAndStop(st);
        return true;
    } AU_CATCH_ALL_RET(false)
}

// Helper: advance AU3 playback clock from PortAudio DAC timestamps & populate snapshot
static bool pollTransportSnapshotLocked(EngineState& st, AUTransportSnapshot& out) {
    auto* aio = AudioIO::Get();
    bool playing = false, paused = false, recording = false, monitoring = false;
    double playhead = st.playheadFallback;
    double sr = st.project ? ProjectRate::Get(*st.project).GetRate() : 48000.0;

    if (aio) {
        using namespace std::chrono;

        const double playbackSr = std::max(8000.0, aio->GetPlaybackSampleRate());
        if (aio->IsStreamActive()) {
            sr = playbackSr;
        }

        AudioIoCallback::AudioCallbackInfo cbInfo{};
        while (aio->GetAudioCallbackInfoQueue().Get(cbInfo)) {
            const unsigned long long targetConsumed =
                static_cast<unsigned long long>(std::max(0, cbInfo.numSamples))
                + (st.playbackClockTarget ? st.playbackClockTarget->consumedSamples : 0ULL);
            const nanoseconds payloadDur{ static_cast<long long>(cbInfo.numSamples * 1e9 / playbackSr + 0.5) };
            auto dacTime = cbInfo.dacTime;
            if (st.playbackClockTarget && st.playbackClockTarget->time > dacTime) {
                dacTime = st.playbackClockTarget->time;
            }
            st.playbackClockTarget = EngineState::PlaybackClockTarget{ dacTime + payloadDur, targetConsumed };
        }

        const bool streamActive = (st.activeStreamToken > 0)
            ? aio->IsStreamActive(st.activeStreamToken)
            : aio->IsStreamActive();

        const bool inputStalled = streamActive && st.activeStreamToken > 0 && st.recordingTake
            && (st.recordingTake->anyWriterFailed()
                || st.recordingTake->inputStalled(aio->CaptureBlockCount(), aio->IsPaused(), steady_clock::now()));
        // A device can remain "active" after it stops delivering input. Use
        // the normal stop path so all buffered audio and failed writes survive.
        if ((!streamActive || inputStalled) && st.activeStreamToken > 0 && !aio->IsMonitoring()) {
            const bool interrupted = st.recordingTake.has_value();
            double finalPos = aio->GetStreamTime();
            if (finalPos >= 0.0 && std::isfinite(finalPos)) {
                st.playheadFallback = finalPos;
            }
            // A final write error is a valid stopped state. Publish it on
            // this very poll, before the UI can display another capture frame.
            if (!tryStopStream(st) && !st.hasPendingRecording()) return false;
            st.recordingInterrupted = interrupted && !st.punchComplete;
            playhead = st.playheadFallback;
        } else if (streamActive && st.playbackClockTarget.has_value() && !aio->IsPaused()) {
            const double timeDiff =
                duration_cast<microseconds>(steady_clock::now() - st.playbackClockTarget->time).count() / 1e6;
            const long long extrapolation =
                static_cast<long long>(st.playbackClockTarget->consumedSamples) + static_cast<long long>(timeDiff * playbackSr);
            const long long expectedNow =
                std::min<long long>(static_cast<long long>(st.playbackClockTarget->consumedSamples), extrapolation);
            if (expectedNow > static_cast<long long>(st.consumedSamplesSoFar)) {
                const unsigned long delta = static_cast<unsigned long>(expectedNow - static_cast<long long>(st.consumedSamplesSoFar));
                aio->UpdateTimePosition(delta);
                st.consumedSamplesSoFar = static_cast<unsigned long long>(expectedNow);
            }
        }

        const bool activeNow = (st.activeStreamToken > 0) && aio->IsStreamActive(st.activeStreamToken);
        playing = activeNow && !aio->IsCapturing() && !aio->IsMonitoring();
        recording = activeNow && aio->IsCapturing();
        monitoring = aio->IsMonitoring();
        paused = activeNow && aio->IsPaused();

        if (activeNow) {
            double t = aio->GetStreamTime();
            if (t >= 0.0 && std::isfinite(t)) {
                playhead = t;
                st.playheadFallback = t;
            }
        }
    }

    out.count_in_seconds = recording && sr > 0 ? aio->deviceMonitor.click.Remaining() / sr : 0.;
    out.generation = st.transportGeneration;
    out.punch_passes = out.punch_pass = 0;
    if (recording && st.recordingTake && st.recordingTake->punch) {
        const auto& take = *st.recordingTake->punch;
        out.punch_passes = take.spec.passes;
        const auto frame = std::llround((playhead-take.spec.from)*take.rate);
        if (frame >= 0) {
            const auto repeats = std::min<int64_t>(frame/take.frames, take.spec.passes);
            out.punch_pass = int(repeats)+1;
            playhead -= double(std::min<int64_t>(repeats, take.spec.passes-1)*take.frames)/take.rate;
        }
    }
    out.playhead = playhead;
    out.sample_rate = sr;
    out.loop_start = st.loopStart;
    out.loop_end = st.loopEnd;
    out.speed = st.playbackSpeed;
    out.shuttle = playing ? st.shuttle : 0.;
    out.playing = playing;
    out.paused = paused;
    out.recording = recording;
    out.recording_pending = st.hasPendingRecording();
    out.recording_interrupted = st.recordingInterrupted;
    out.recovery_failed = st.recoveryWriteFailed();
    out.monitoring = monitoring;
    out.loop_enabled = st.loopEnabled;
    return true;
}

} // namespace au_studio

using namespace au_studio;

// Public definitions inherit C linkage from audacity_engine.h.
// Keep file-local helpers with C++ return types outside that linkage.
// ============================================================================
// Transport, Playback, Recording & Live Metering
// ============================================================================

void au_monitor_output(bool mono, bool dim, int64_t isolated_track_id) {
    if (auto* aio = AudioIO::Get()) {
        aio->deviceMonitor.switches.store((mono ? 1u : 0u) | (dim ? 2u : 0u));
        aio->deviceMonitor.isolatedTrack.store(isolated_track_id);
    }
}

bool au_metronome_configure(bool enabled, bool recordOnly, int bars, double levelDb) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!std::isfinite(levelDb) || levelDb < -48 || levelDb > -6 || bars < 0 || bars > 2) {
            st.setError("Choose 0 to 2 bars and a click level between −48 and −6 dB.");
            return false;
        }
        st.clickEnabled = enabled;
        st.clickRecordOnly = recordOnly;
        st.countInBars = static_cast<unsigned>(bars);
        st.clickLevelDb = levelDb;
        return true;
    } AU_CATCH_ALL_RET(false)
}

static void prepareClick(EngineState& st, AudioIOStartStreamOptions& options, bool capture) {
    const auto& signature = ProjectTimeSignature::Get(*st.project);
    const auto tempo = signature.GetTempo();
    const auto beats = signature.GetUpperTimeSignature();
    const auto unit = signature.GetLowerTimeSignature();
    if (!std::isfinite(tempo) || tempo < 1 || tempo > 2000 || beats < 1 || beats > 128 || unit < 1 || unit > 128) return;
    options.click.secondsPerBeat = 240. / tempo / unit;
    options.click.beats = static_cast<unsigned>(beats);
    options.click.gain = static_cast<float>(std::pow(10., st.clickLevelDb / 20.));
    options.click.speed = capture ? 1. : st.playbackSpeed;
    options.click.bars = capture ? st.countInBars : 0;
    options.click.continuous = st.clickEnabled && (capture || !st.clickRecordOnly);
}

static bool startPlayback(double start_time, double end_time, bool loop, double cutStart, double cutEnd,
                          int64_t previewTrack = -1, const AUTimeRange* ranges = nullptr, int rangeCount = 0,
                          const int64_t* lanes = nullptr, int laneCount = 0,
                          const std::function<void(int64_t, WaveTrack&)>* modify = nullptr,
                          double shuttle = 0., double pictureEnd = 0.) {
    const bool preview = cutStart >= 0;
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        auto* aio = AudioIO::Get();
        if (!aio) return false;

        auto& tracks = TrackList::Get(*st.project);
        if (preview && (st.recordingTake || (!modify && !ranges && tracks.Selected<WaveTrack>().empty()))) {
            st.setError("Select the audio tracks to preview.");
            return false;
        }
        stopStreamAndReset(st);
        const auto returnTime = st.playheadFallback;
        double trackEnd = std::max(studioEndTime(tracks), pictureEnd);
        if (trackEnd <= 0.0) {
            st.setError("No audio on timeline to play");
            return false;
        }

        double t0 = std::max(0.0, start_time);
        double t1 = (end_time > t0) ? end_time : trackEnd;
        if (!loop && t0 >= t1) t0 = 0.0;
        if (shuttle != 0.) {
            // Reverse the AU3 schedule itself. This preserves clip boundaries,
            // gain automation and the device clock used to park the playhead.
            t0 = std::clamp(st.playheadFallback, 0., trackEnd);
            if (shuttle < 0 && t0 <= 0.) t0 = trackEnd;
            if (shuttle > 0 && t0 >= trackEnd) t0 = 0.;
            t1 = shuttle < 0 ? 0. : trackEnd;
        }

        // Preserve existing loop bounds when loop == false!
        double loopStart = st.loopStart;
        double loopEnd = st.loopEnd;
        if (loop) {
            if (end_time > start_time + 0.01) {
                loopStart = std::max(0.0, start_time);
                loopEnd = end_time;
            } else if (st.loopEnd > st.loopStart + 0.01) {
                loopStart = st.loopStart;
                loopEnd = st.loopEnd;
            } else {
                loopStart = 0.0;
                loopEnd = trackEnd;
            }
            // Clamp starting playhead into the active loop region so playback never immediately ends!
            if (t0 < loopStart || t0 >= loopEnd - 0.005) {
                t0 = loopStart;
            }
        }

        TransportSequences seqs;
        std::vector<std::pair<int64_t, bool>> meterTracks;
        st.retainedPlaybackTracks.clear();
        for (const WaveTrack* wt : tracks.Any<const WaveTrack>()) {
            auto sharedWt = wt->SharedPointer<const WaveTrack>();
            if (modify) {
                auto copy = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
                (*modify)(static_cast<int64_t>(wt->GetId()), *copy);
                sharedWt = std::move(copy);
            } else if (lanes) {
                if (std::find(lanes, lanes+laneCount, static_cast<int64_t>(wt->GetId())) != lanes+laneCount) {
                    auto copy = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
                    for (int i=rangeCount; i-- > 0;) copy->Clear(ranges[i].start,ranges[i].end,true);
                    sharedWt = std::move(copy);
                }
            } else if (ranges) {
                if (static_cast<int64_t>(wt->GetId()) != previewTrack) continue;
                auto copy = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
                for (int i=rangeCount-1;i>0;--i) copy->Clear(ranges[i-1].end,ranges[i].start,true);
                copy->SetMute(false);
                sharedWt = std::move(copy);
            } else if (preview && wt->GetSelected()) {
                // Backups share unchanged sample blocks. Clear uses exactly
                // the join and envelope policy of au_edit_delete(..., true).
                auto copy = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
                copy->Clear(cutStart, cutEnd, true);
                sharedWt = std::move(copy);
            }
            if (sharedWt.get()==wt) sharedWt=wt->ForStudioPlayback().SharedPointer<const WaveTrack>();
            st.retainedPlaybackTracks.push_back(sharedWt);
            seqs.playbackSequences.push_back(
                StretchingSequence::Create(*sharedWt, sharedWt->GetClipInterfaces()));
            meterTracks.emplace_back(static_cast<int64_t>(wt->GetId()), wt->NChannels() >= 2);
        }
        if (seqs.playbackSequences.empty() && pictureEnd > 0.) {
            // Let the audio device clock a guide before the first cue is added.
            // No track or sample blocks are written to the project.
            auto clock = WaveTrackFactory::Get(*st.project).Create(
                1, floatSample, ProjectRate::Get(*st.project).GetRate());
            st.retainedPlaybackTracks.push_back(clock);
            seqs.playbackSequences.push_back(StretchingSequence::Create(*clock, clock->GetClipInterfaces()));
        }
        if (seqs.playbackSequences.empty()) {
            st.retainedPlaybackTracks.clear();
            return false;
        }

        // Pre-register per-track meter slots BEFORE audio thread starts (100% lock-free!)
        if (st.playbackMeter) {
            st.playbackMeter->prepareTracks(meterTracks);
        }

        auto& vi = ViewInfo::Get(*st.project);
        if (!preview && !shuttle) {
            vi.playRegion.SetTimes(loop ? loopStart : t0, loop ? loopEnd : t1);
            vi.playRegion.SetActive(loop);
        }

        auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
        options.rate = ProjectRate::Get(*st.project).GetRate();
        options.loopEnabled = loop;
        if (!shuttle && !preview) prepareClick(st, options, false);
        options.variableSpeed = true; // Always allow live speed adjustment via DefaultPlaybackPolicy!
        options.pStartTime = t0;
        options.playbackMeter = st.playbackMeter;

        // P0.1 FIX: Install AU4's DefaultPlaybackPolicy so looping, live variable speed,
        // and unrestricted backward seeking all work natively!
        AudacityProject* projPtr = st.project.get();
        double policyTrackEnd = trackEnd;
        double policyLoopEnd = loop ? loopEnd : t1;
        options.policyFactory = [projPtr, policyTrackEnd, policyLoopEnd, t0, loop](const AudioIOStartStreamOptions&) {
            return std::make_unique<au::au3audio::DefaultPlaybackPolicy>(
                *projPtr, policyTrackEnd, policyLoopEnd, t0, loop, true);
        };

        ProjectAudioIO::Get(*st.project).SetPlaySpeed(shuttle ? std::abs(shuttle) : st.playbackSpeed);
        aio->SetPaused(false);

        // For non-looped playback with unrestricted backward seek, start schedule at 0.0 with pStartTime = t0
        double schedT0 = loop ? loopStart : 0.0;
        double schedT1 = loop ? loopEnd : t1;
        if (shuttle < 0) schedT0 = t0;
        else if (!loop && t0 > schedT1) schedT1 = trackEnd;

        st.playbackClockTarget.reset();
        st.consumedSamplesSoFar = 0;
        int token = aio->StartStream(seqs, schedT0, schedT1, trackEnd, options);
        if (token <= 0) {
            st.retainedPlaybackTracks.clear();
            st.setError("Failed to start audio playback: " + wxToUtf8(aio->LastPaErrorString()));
            return false;
        }

        ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
        st.activeStreamToken = token;
        st.shuttle = shuttle;
        st.monitoredPictureEnd = pictureEnd;
        if (preview) st.previewReturnTime = returnTime;
        else if (!shuttle) st.loopEnabled = loop;
        if (loop) {
            st.loopStart = loopStart;
            st.loopEnd = loopEnd;
        }
        st.playheadFallback = t0;
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_studio::previewTrackChanges(double from, double until, const std::function<void(int64_t, WaveTrack&)>& edit) {
    return startPlayback(from,until,false,0,0,-1,nullptr,0,nullptr,0,&edit);
}

bool au_transport_play(double start_time, double end_time, bool loop) {
    return startPlayback(start_time, end_time, loop, -1, -1);
}

bool au_transport_monitor_picture(double start, double end, bool loop, double pictureEnd, double speed) {
    if (!std::isfinite(pictureEnd) || pictureEnd <= 0 || pictureEnd > 86400 ||
        !std::isfinite(start) || !std::isfinite(end) || !std::isfinite(speed) ||
        (speed && (loop || std::abs(speed) < .25 || std::abs(speed) > 3.))) return false;
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake) return false;
        return startPlayback(start,end,loop,-1,-1,-1,nullptr,0,nullptr,0,nullptr,speed,pictureEnd);
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_preview_ranges(int64_t id, const AUTimeRange* ranges, int count) {
    if (!ranges || count <= 0 || count > 10000 || id < 0) return false;
    double end = ranges[0].start, previous = 0;
    for (int i=0;i<count;++i) {
        const auto r = ranges[i];
        if (!std::isfinite(r.start) || !std::isfinite(r.end) || r.start < previous ||
            r.end <= r.start || r.end > 604800) return false;
        previous = r.end;
        end += r.end-r.start;
    }
    return startPlayback(ranges[0].start,end,false,0,0,id,ranges,count);
}

bool au_preview_edit(const int64_t* lanes, int count, const AUTimeRange* cuts, int cutCount, double from, double until) {
    if (!lanes || count < 1 || !cuts || cutCount < 1 || !std::isfinite(from) || !std::isfinite(until)
        || from < 0 || until <= from) return false;
    for (int i = 0; i < cutCount; ++i)
        if (!std::isfinite(cuts[i].start) || !std::isfinite(cuts[i].end) || cuts[i].start < 0 ||
            cuts[i].end <= cuts[i].start || (i && cuts[i].start < cuts[i-1].end)) return false;
    return startPlayback(from,until,false,0,0,-1,cuts,cutCount,lanes,count);
}

bool au_transport_preview_cut(double t0, double t1, double handle) {
    if (!std::isfinite(t0) || !std::isfinite(t1) || !std::isfinite(handle)
        || t0 < 0 || t1 <= t0 || handle < 0.01 || handle > 30) return false;
    return startPlayback(std::max(0., t0 - handle), t0 + handle, false, t0, t1);
}

bool au_transport_shuttle(double speed) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !std::isfinite(speed) || std::abs(speed) > 3.) return false;
        if (speed == 0.) return tryStopStream(st);
        if (std::abs(speed) < .25) return false;
        return startPlayback(0,0,false,-1,-1,-1,nullptr,0,nullptr,0,nullptr,speed);
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_pause(bool paused) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* aio = AudioIO::Get();
        if (!aio || !aio->IsBusy()) return false;
        aio->SetPaused(paused);
        if (!paused) {
            // Re-sync clock extrapolation after resuming from pause
            if (st.recordingTake) st.recordingTake->lastInput = std::chrono::steady_clock::now();
            st.playbackClockTarget.reset();
            st.consumedSamplesSoFar = 0;
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_stop(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return tryStopStream(st);
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_discard_pending_recording(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !st.hasPendingRecording() || st.activeStreamToken > 0) {
            st.setError("There is no stopped recording waiting to be saved.");
            return false;
        }
        st.finishRecordingTake(false);
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_seek(double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* aio = AudioIO::Get();
        // Never disrupt an active recording stream!
        if (st.recordingTake || (aio && aio->IsCapturing())) {
            return false;
        }
        if (st.previewReturnTime) stopStreamAndReset(st);

        double target = std::max(0.0, std::isfinite(time_sec) ? time_sec : 0.0);
        const bool activePlay = (aio && st.activeStreamToken > 0 && aio->IsStreamActive(st.activeStreamToken));
        if (activePlay) {
            if (st.loopEnabled && st.loopEnd > st.loopStart + 0.01) {
                target = std::clamp(target, st.loopStart, std::max(st.loopStart, st.loopEnd - 0.01));
            } else if (st.project) {
                double dur = std::max(studioEndTime(TrackList::Get(*st.project)),st.monitoredPictureEnd);
                if (dur > 0.0) target = std::min(target, dur);
            }
            st.playheadFallback = target;
            aio->SeekTo(target);
            AudioIoCallback::AudioCallbackInfo stale{};
            while (aio->GetAudioCallbackInfoQueue().Get(stale)) {}
            st.playbackClockTarget.reset();
            st.consumedSamplesSoFar = 0;
        } else {
            // When stopped, allow positioning playhead freely anywhere >= 0 (e.g., past track end!)
            st.playheadFallback = target;
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_set_speed(double speed) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!std::isfinite(speed)) return false;
        st.playbackSpeed = std::clamp(speed, 0.25, 3.0);
        if (auto aio = AudioIO::Get(); aio && !st.recordingTake)
            aio->deviceMonitor.click.speed.store(st.playbackSpeed, std::memory_order_relaxed);
        if (st.project && !st.recordingTake) {
            ProjectAudioIO::Get(*st.project).SetPlaySpeed(st.playbackSpeed);
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_set_loop(bool enabled, double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        st.loopEnabled = enabled;
        if (t1 > t0) {
            st.loopStart = std::max(0.0, t0);
            st.loopEnd = t1;
        } else if (!enabled && t0 == 0.0 && t1 == 0.0) {
            st.loopStart = 0.0;
            st.loopEnd = 0.0;
        }
        if (st.project) {
            auto& vi = ViewInfo::Get(*st.project);
            vi.playRegion.SetTimes(st.loopStart, st.loopEnd);
            vi.playRegion.SetActive(enabled);
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

static bool recordInputs(double start_time, bool overdub, bool new_track, int channels, int64_t target_track_id,
                         const AURecordingInput* inputs, int count, const AUPunchSpec* punch = nullptr) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        auto* aio = AudioIO::Get();
        if (!aio) return false;

        stopStreamAndReset(st);

        std::vector<size_t> sources;
        st.punchComplete = false;
        if (punch) {
            st.preparePunch(*punch, sources);
        } else if (inputs) {
            if (!st.prepareRecordingInputs(start_time, inputs, count, sources)) return false;
        } else if (!st.prepareRecordingTake(start_time, new_track, channels, target_track_id)) return false;
        bool started = false;
        auto rollback = finally([&] {
            if (started) return;
            st.finishRecordingTake(false);
            if (st.captureMeter) st.captureMeter->prepareTracks({});
            st.retainedPlaybackTracks.clear();
        });
        auto& tracks = TrackList::Get(*st.project);
        const auto& recTrack = st.recordingTake->track;
        const double t0 = st.recordingTake->clip->GetPlayStartTime();

        TransportSequences seqs;
        std::vector<std::pair<int64_t, bool>> meterTracks;
        st.retainedPlaybackTracks.clear();
        if (overdub) {
            for (const WaveTrack* wt : tracks.Any<const WaveTrack>()) {
                bool recording = false;
                st.recordingTake->each([&](auto& item) { recording |= wt == item.track.get(); });
                if (recording) continue;
                auto sharedWt = punch ? st.punchGuide(*wt) : wt->ForStudioPlayback().SharedPointer<const WaveTrack>();
                st.retainedPlaybackTracks.push_back(sharedWt);
                seqs.playbackSequences.push_back(
                    StretchingSequence::Create(*sharedWt, sharedWt->GetClipInterfaces()));
                meterTracks.emplace_back(static_cast<int64_t>(wt->GetId()), wt->NChannels() >= 2);
            }
        }
        if (st.playbackMeter) {
            st.playbackMeter->prepareTracks(meterTracks);
        }

        std::vector<std::pair<int64_t, bool>> inputsToMeter;
        st.recordingTake->each([&](auto& item) {
            item.writer = std::make_shared<RecordingWriter>(item.track, item.clip, *aio,
                punch ? size_t(st.recordingTake->punch->length()) : 0);
            seqs.captureSequences.push_back(item.writer);
            inputsToMeter.emplace_back(static_cast<int64_t>(item.track->GetId()), item.track->NChannels() > 1);
        });
        if (st.captureMeter) st.captureMeter->prepareTracks(inputsToMeter);

        auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
        // AudioIO resamples capture to options.rate before appending.
        options.rate = recTrack->GetRate();
        options.captureSources = std::move(sources);
        if (punch) {
            const auto& plan = *st.recordingTake->punch;
            options.captureDuration = double(plan.length()) / plan.rate;
            options.click.passes = static_cast<unsigned>(plan.spec.passes);
            options.click.passFrom = plan.spec.from;
            options.click.passUntil = plan.spec.until;
        }
        prepareClick(st, options, true);
        options.pStartTime = t0;
        options.captureMeter = st.captureMeter;
        options.playbackMeter = st.playbackMeter;

        // StartStream clamps the recording end to the mixer limit. A take
        // must continue past the current material, even on a blank timeline.
        constexpr double endTime = std::numeric_limits<double>::max();
        ProjectAudioIO::Get(*st.project).SetPlaySpeed(1.);
        int token = aio->StartStream(seqs, t0, endTime, endTime, options);
        if (token <= 0) {
            st.setError("Failed to start recording: " + wxToUtf8(aio->LastPaErrorString()));
            return false;
        }

        started = true;
        st.recordingTake->lastInput = std::chrono::steady_clock::now();
        st.recordingInterrupted = false;
        st.firstRecordingDropout = -1;
        ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
        st.activeStreamToken = token;
        st.playbackClockTarget.reset();
        st.consumedSamplesSoFar = 0;
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_punch(AUPunchSpec spec) {
    return recordInputs(spec.from, true, true, spec.channels, -1, nullptr, 0, &spec);
}

bool au_transport_record_targeted(double start_time, bool overdub, bool new_track, int channels, int64_t target_track_id) {
    return recordInputs(start_time, overdub, new_track, channels, target_track_id, nullptr, 0);
}

bool au_transport_record_inputs(double start_time, bool overdub, const AURecordingInput* inputs, int count) {
    if (!inputs || count < 1) return false;
    return recordInputs(start_time, overdub, true, 0, -1, inputs, count);
}

bool au_transport_record(double start_time, bool overdub, bool new_track, int channels) {
    return au_transport_record_targeted(start_time, overdub, new_track, channels, -1);
}

bool au_transport_start_monitoring(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        auto* aio = AudioIO::Get();
        if (!aio || aio->IsBusy()) return false;
        auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
        options.rate = ProjectRate::Get(*st.project).GetRate();
        options.captureMeter = st.captureMeter;
        options.inputMonitoring = true;
        aio->StartMonitoring(options);
        if (!aio->IsMonitoring()) {
            st.setError("Failed to start input monitoring: " + wxToUtf8(aio->LastPaErrorString()));
            return false;
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_stop_monitoring(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (auto* aio = AudioIO::Get()) {
            aio->StopMonitoring();
            ++st.transportGeneration;
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_poll_fast(AUTransportSnapshot* out_snapshot) {
    try {
        if (!out_snapshot) return false;
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return pollTransportSnapshotLocked(st, *out_snapshot);
    } AU_CATCH_ALL_RET(false)
}

double au_transport_first_dropout(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return st.firstRecordingDropout;
    } AU_CATCH_ALL_RET(-1.0)
}

char* au_transport_state_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        AUTransportSnapshot snap{};
        if (!pollTransportSnapshotLocked(st, snap)) return dupCString("{}");

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        doc.AddMember("playing", snap.playing, alloc);
        doc.AddMember("paused", snap.paused, alloc);
        doc.AddMember("recording", snap.recording, alloc);
        doc.AddMember("countInSeconds", snap.count_in_seconds, alloc);
        doc.AddMember("recordingPending", snap.recording_pending, alloc);
        doc.AddMember("recordingInterrupted", snap.recording_interrupted, alloc);
        if (st.firstRecordingDropout >= 0)
            doc.AddMember("firstDropout", st.firstRecordingDropout, alloc);
        doc.AddMember("recoveryFailed", snap.recovery_failed, alloc);
        doc.AddMember("monitoring", snap.monitoring, alloc);
        doc.AddMember("playhead", snap.playhead, alloc);
        doc.AddMember("loop", snap.loop_enabled, alloc);
        doc.AddMember("loopStart", snap.loop_start, alloc);
        doc.AddMember("loopEnd", snap.loop_end, alloc);
        doc.AddMember("speed", snap.speed, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_meter_poll_fast(AUMeterSnapshot* out_snapshot) {
    try {
        if (!out_snapshot) return false;
        auto& st = EngineState::get();
        // Completely lock-free! Does NOT take apiMutex!
        ChannelMeterValues master = st.playbackMeter ? st.playbackMeter->pollMaster() : ChannelMeterValues{};
        ChannelMeterValues input = st.captureMeter ? st.captureMeter->pollMaster() : ChannelMeterValues{};

        out_snapshot->master.peak_l = master.peakL;
        out_snapshot->master.peak_r = master.peakR;
        out_snapshot->master.rms_l = master.rmsL;
        out_snapshot->master.rms_r = master.rmsR;
        out_snapshot->master.clipped = master.clipped;

        out_snapshot->input.peak_l = input.peakL;
        out_snapshot->input.peak_r = input.peakR;
        out_snapshot->input.rms_l = input.rmsL;
        out_snapshot->input.rms_r = input.rmsR;
        out_snapshot->input.clipped = input.clipped;

        auto& count = out_snapshot->track_count;
        count = st.captureMeter ? st.captureMeter->pollTracksFast(out_snapshot->tracks, AU_MAX_TRACK_METERS) : 0;
        if (st.playbackMeter && count < AU_MAX_TRACK_METERS)
            count += st.playbackMeter->pollTracksFast(out_snapshot->tracks + count, AU_MAX_TRACK_METERS - count);
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_meter_poll_json(void) {
    try {
        AUMeterSnapshot snap{};
        au_meter_poll_fast(&snap);

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();

        auto writeMeter = [&](const AUChannelMeterData& m) {
            rapidjson::Value obj(rapidjson::kObjectType);
            obj.AddMember("peakL", m.peak_l, alloc);
            obj.AddMember("peakR", m.peak_r, alloc);
            obj.AddMember("rmsL", m.rms_l, alloc);
            obj.AddMember("rmsR", m.rms_r, alloc);
            obj.AddMember("clipped", m.clipped, alloc);
            return obj;
        };

        doc.AddMember("master", writeMeter(snap.master), alloc);
        doc.AddMember("input", writeMeter(snap.input), alloc);

        rapidjson::Value tMap(rapidjson::kObjectType);
        for (int i = 0; i < snap.track_count; ++i) {
            tMap.AddMember(jsonStr(std::to_string(snap.tracks[i].track_id), alloc),
                           writeMeter(snap.tracks[i].meter), alloc);
        }
        doc.AddMember("tracks", tMap, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

int au_meter_read_scope_samples(float* out_left, float* out_right, int max_frames) {
    try {
        auto& st = EngineState::get();
        auto* aio = AudioIO::Get();
        const bool isMonitoring = (aio && aio->IsMonitoring());
        const bool isRecordingOnly = (aio && aio->IsCapturing());
        if ((isMonitoring || isRecordingOnly) && st.captureMeter) {
            int n = st.captureMeter->readScopeSamples(out_left, out_right, max_frames);
            if (n > 0) return n;
        }
        if (!st.playbackMeter) return 0;
        return st.playbackMeter->readScopeSamples(out_left, out_right, max_frames);
    } AU_CATCH_ALL_RET(0)
}

bool au_loudness_poll_fast(AULoudnessSnapshot* out_snapshot) {
    try {
        if (!out_snapshot) return false;
        auto& st = EngineState::get();
        if (st.playbackMeter) {
            double sr = 48000.0;
            const auto before = st.liveLoudnessCursor;
            size_t n = st.playbackMeter->drainNewScopeSamples(
                st.liveLoudnessCursor, st.liveLoudnessScratchL, st.liveLoudnessScratchR, sr);
            if (n > 0) {
                if (std::abs(sr - st.liveLoudness.sampleRate()) > 1.0) {
                    st.liveLoudness.reset(sr);
                    st.liveLoudnessIncomplete = false;
                }
                if (st.liveLoudnessCursor > before + n) st.liveLoudnessIncomplete = true;
                st.liveLoudness.processStereo(
                    st.liveLoudnessScratchL.data(), st.liveLoudnessScratchR.data(), n);
            }
        }
        LoudnessMetrics m = st.liveLoudness.metrics();
        out_snapshot->momentary_lufs  = m.momentaryLufs;
        out_snapshot->short_term_lufs = m.shortTermLufs;
        out_snapshot->integrated_lufs = m.integratedLufs;
        out_snapshot->loudness_range  = m.loudnessRange;
        out_snapshot->true_peak_l     = m.truePeakL;
        out_snapshot->true_peak_r     = m.truePeakR;
        out_snapshot->true_peak_max   = m.truePeakMax;
        out_snapshot->sample_peak_max = m.samplePeakMax;
        out_snapshot->momentary_max   = m.momentaryMax;
        out_snapshot->short_term_max  = m.shortTermMax;
        out_snapshot->has_signal      = m.hasSignal;
        out_snapshot->incomplete      = st.liveLoudnessIncomplete;
        return true;
    } AU_CATCH_ALL_RET(false)
}

void au_loudness_reset(void) {
    try {
        auto& st = EngineState::get();
        double sr = st.playbackMeter ? st.playbackMeter->currentSampleRate() : 48000.0;
        if (st.project && sr <= 0.0) {
            sr = ProjectRate::Get(*st.project).GetRate();
        }
        st.liveLoudness.reset(sr > 0.0 ? sr : 48000.0);
        st.liveLoudnessIncomplete = false;
        st.liveLoudnessCursor = st.playbackMeter ? st.playbackMeter->scopePosition() : 0;
    } AU_CATCH_ALL_VOID()
}

char* au_analyze_contrast_json(double fg_t0, double fg_t1, double bg_t0, double bg_t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();

        WaveTrack* wt = nullptr;
        if (st.project) {
            for (WaveTrack* cand : TrackList::Get(*st.project).Selected<WaveTrack>()) { wt = cand; break; }
            if (!wt) { for (WaveTrack* cand : TrackList::Get(*st.project).Any<WaveTrack>()) { wt = cand; break; } }
        }
        auto measureRmsDb = [&](double a, double b) -> std::optional<double> {
            if (!wt || !std::isfinite(a) || !std::isfinite(b) || a < 0 || b <= a
                || b > wt->GetEndTime() + 0.5 / wt->GetRate()) return {};
            auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
            if (!seq) return {};
            const double rate = wt->GetRate();
            const size_t nCh = seq->NChannels();
            sampleCount pos = wt->TimeToLongSamples(a);
            const size_t totalFrames = (wt->TimeToLongSamples(b) - pos).as_size_t();
            if (totalFrames == 0) return {};

            constexpr size_t kChunk = 65536;
            const auto capacity = std::min(kChunk, totalFrames);
            std::vector<float> bufL(capacity), bufR(capacity);
            std::vector<double> envelope(capacity);
            size_t rem = totalFrames;
            double sumSq = 0.0;
            while (rem > 0) {
                size_t n = std::min(rem, kChunk);
                float* bufs[2] = { bufL.data(), bufR.data() };
                if (!seq->GetFloats(bufs, pos, n, false)) return {};
                seq->GetEnvelopeValues(envelope.data(), n, pos.as_double() / rate, false);
                for (size_t i = 0; i < n; ++i) {
                    double power = double(bufL[i]) * bufL[i];
                    if (nCh >= 2) power += double(bufR[i]) * bufR[i];
                    sumSq += power * envelope[i] * envelope[i];
                }
                pos += static_cast<long long>(n);
                rem -= n;
            }
            double denom = static_cast<double>(totalFrames) * static_cast<double>(nCh >= 2 ? 2 : 1);
            double rms = std::sqrt(sumSq / std::max(1.0, denom));
            if (!std::isfinite(rms)) return {};
            return (rms > 1e-6) ? 20.0 * std::log10(rms) : -120.0;
        };

        const auto fg = measureRmsDb(fg_t0, fg_t1);
        const auto bg = measureRmsDb(bg_t0, bg_t1);
        const bool valid = fg && bg;
        const double diff = valid ? *fg - *bg : 0.0;
        doc.AddMember("valid", valid, alloc);
        doc.AddMember("fgRmsDb", fg.value_or(-120.0), alloc);
        doc.AddMember("bgRmsDb", bg.value_or(-120.0), alloc);
        doc.AddMember("diffDb", diff, alloc);
        doc.AddMember("wcagPass", valid && diff >= 20.0, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

namespace {
// Preserve integer lengths for marker labels. Converting the timestamps
// back into sample counts loses a sample at some clip positions.
template<typename OnRegion>
bool scanTrackClipping(WaveTrack& wt, double t0, double t1,
                       size_t startTh, size_t stopTh, OnRegion onRegion) {
    double wt0 = t0, wt1 = t1;
    if (wt1 <= wt0) { wt0 = wt.GetStartTime(); wt1 = wt.GetEndTime(); }
    wt0 = std::max(wt0, wt.GetStartTime());
    wt1 = std::min(wt1, wt.GetEndTime());
    if (wt1 <= wt0) return true;

    const double rate = wt.GetRate();
    const sampleCount startS = wt.TimeToLongSamples(wt0);
    const size_t totalS = (wt.TimeToLongSamples(wt1) - startS).as_size_t();
    if (totalS == 0) return true;
    wt0 = startS.as_double() / rate;

    auto seq = StretchingSequence::Create(wt, wt.GetClipInterfaces());
    if (!seq) return false;
    const bool isStereo = (seq->NChannels() >= 2);

    constexpr size_t kChunk = 65536;
    std::vector<float> bufL(kChunk, 0.0f), bufR(kChunk, 0.0f);

    size_t clipRun = 0, okRun = 0;
    size_t runStart = 0;
    bool inClip = false;

    auto recordRun = [&](size_t s0, size_t s1, size_t count) {
        onRegion(wt0 + double(s0) / rate, wt0 + double(s1) / rate, count, s1 - s0);
    };

    size_t processed = 0;
    while (processed < totalS) {
        const size_t n = std::min(totalS - processed, kChunk);
        float* bufs[2] = { bufL.data(), bufR.data() };
        if (!seq->GetFloats(bufs, startS + static_cast<long long>(processed), n, false))
            return false;
        for (size_t j = 0; j < n; ++j) {
            const size_t i = processed + j;
            const bool isClipped = std::abs(bufL[j]) >= MAX_AUDIO || (isStereo && std::abs(bufR[j]) >= MAX_AUDIO);
            if (!inClip) {
                if (isClipped) {
                    if (clipRun == 0) runStart = i;
                    ++clipRun;
                    if (clipRun >= startTh) { inClip = true; okRun = 0; }
                } else {
                    clipRun = 0;
                }
            } else {
                if (isClipped) {
                    ++clipRun;
                    okRun = 0;
                } else {
                    ++okRun;
                    if (okRun >= stopTh) {
                        recordRun(runStart, i - static_cast<size_t>(okRun) + 1, clipRun);
                        inClip = false;
                        clipRun = 0;
                        okRun = 0;
                    }
                }
            }
        }
        processed += n;
    }
    if (inClip) recordRun(runStart, totalS - okRun, clipRun);
    return true;
}
} // namespace

int au_analyze_find_clipping(double t0, double t1, int start_threshold, int stop_threshold) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1)) return 0;

        auto& list = TrackList::Get(*st.project);
        std::vector<WaveTrack*> targets;
        for (WaveTrack* cand : list.Selected<WaveTrack>()) targets.push_back(cand);
        if (targets.empty()) {
            for (WaveTrack* cand : list.Any<WaveTrack>()) targets.push_back(cand);
        }
        if (targets.empty()) return 0;

        const size_t startTh = static_cast<size_t>(std::max(1, start_threshold));
        const size_t stopTh = static_cast<size_t>(std::max(1, stop_threshold));

        LabelTrack* lt = nullptr;
        int found = 0;

        for (WaveTrack* wt : targets) {
            scanTrackClipping(*wt, t0, t1, startTh, stopTh,
                [&](double rt0, double rt1, size_t count, size_t length) {
                    if (!lt) lt = LabelTrack::Create(list, wxT("Clipping"));
                    lt->AddLabel(SelectedRegion(rt0, rt1),
                        utf8ToWx(std::to_string(count) + " of " + std::to_string(length)));
                    ++found;
                });
        }

        if (found > 0) st.pushUndo("Found Clipping", "Find Clipping");
        return found;
    } AU_CATCH_ALL_RET(0)
}

char* au_track_clipping_json(int64_t track_id, double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) {
            st.setError("No open project");
            return nullptr;
        }
        if (!std::isfinite(t0) || !std::isfinite(t1) || t1 < t0) {
            st.setError("Invalid time range");
            return nullptr;
        }
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt) {
            st.setError("Track not found");
            return nullptr;
        }

        constexpr size_t kMaxRegions = 256;
        size_t count = 0;
        std::vector<std::pair<double, double>> regions;
        regions.reserve(kMaxRegions);
        const bool ok = scanTrackClipping(*wt, t0, t1, 3, 3,
            [&](double rt0, double rt1, size_t, size_t) {
                if (regions.size() < kMaxRegions) regions.emplace_back(rt0, rt1);
                ++count;
            });
        if (!ok) {
            st.setError("Failed to read track audio");
            return nullptr;
        }

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        doc.AddMember("count", static_cast<uint64_t>(count), alloc);
        rapidjson::Value arr(rapidjson::kArrayType);
        for (const auto& r : regions) {
            rapidjson::Value o(rapidjson::kObjectType);
            o.AddMember("t0", r.first, alloc);
            o.AddMember("t1", r.second, alloc);
            arr.PushBack(o, alloc);
        }
        doc.AddMember("regions", arr, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(nullptr)
}

// ============================================================================
// Offline ITU-R BS.1770-4 Loudness & 4x True Peak Analyzer + Target Normalizer
// ============================================================================

static std::vector<const WaveTrack*> collectLoudnessTargets(EngineState& st, bool selectedTracksOnly) {
    std::vector<const WaveTrack*> out;
    if (st.project) {
        for (auto* wt : ExportUtils::FindExportWaveTracks(TrackList::Get(*st.project), selectedTracksOnly))
            out.push_back(wt);
    }
    return out;
}

static LoudnessMetrics measureTracksLoudness(EngineState& st,
                                             const std::vector<const WaveTrack*>& targets,
                                             double t0, double t1,
                                             bool selectedTracksOnly,
                                             double& outStart, double& outEnd,
                                             double& outRate) {
    LoudnessMetrics empty{};
    if (!st.project || targets.empty()) return empty;

    const double rate = ProjectRate::Get(*st.project).GetRate();
    outRate = (rate > 0.0) ? rate : 48000.0;

    double a = t0, b = t1;
    if (!std::isfinite(a) || !std::isfinite(b)) return empty;
    double first = std::numeric_limits<double>::max();
    double last = std::numeric_limits<double>::lowest();
    for (const WaveTrack* wt : targets) {
        if (wt->GetEndTime() > wt->GetStartTime()) {
            first = std::min(first, wt->GetStartTime());
            last = std::max(last, wt->GetEndTime());
        }
    }
    if (b <= a) {
        a = first;
        b = last;
    } else {
        a = std::max(a, first);
        b = std::min(b, last);
    }
    if (a >= b) return empty;
    outStart = a;
    outEnd = b;

    // Measure the same stereo signal the export codecs receive. This includes
    // envelopes, rate conversion, panning, track racks and the master bus.
    auto mixer = ExportPluginHelpers::CreateMixer(*st.project, selectedTracksOnly, a, b,
                                                   2, 32768, false, outRate, floatSample, nullptr);
    LoudnessMeterBS1770 meter(outRate);
    while (const size_t frames = mixer->Process()) {
        meter.processStereo(reinterpret_cast<const float*>(mixer->GetBuffer(0)),
                            reinterpret_cast<const float*>(mixer->GetBuffer(1)), frames);
    }
    meter.finishOffline();
    return meter.metrics();
}

char* au_analyze_loudness_json(double t0, double t1, bool selected_tracks_only) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();

        auto targets = collectLoudnessTargets(st, selected_tracks_only);
        double a = 0.0, b = 0.0, rate = 48000.0;
        LoudnessMetrics m = measureTracksLoudness(st, targets, t0, t1, selected_tracks_only, a, b, rate);

        doc.AddMember("hasSignal", m.hasSignal, alloc);
        doc.AddMember("sampleRate", rate, alloc);
        doc.AddMember("startSec", a, alloc);
        doc.AddMember("endSec", b, alloc);
        doc.AddMember("durationSec", std::max(0.0, b - a), alloc);
        doc.AddMember("trackCount", static_cast<int>(targets.size()), alloc);
        doc.AddMember("integratedLufs", static_cast<double>(m.integratedLufs), alloc);
        doc.AddMember("shortTermMaxLufs", static_cast<double>(m.shortTermMax), alloc);
        doc.AddMember("momentaryMaxLufs", static_cast<double>(m.momentaryMax), alloc);
        doc.AddMember("loudnessRangeLu", static_cast<double>(m.loudnessRange), alloc);
        doc.AddMember("truePeakL", static_cast<double>(m.truePeakL), alloc);
        doc.AddMember("truePeakR", static_cast<double>(m.truePeakR), alloc);
        doc.AddMember("truePeakMaxDbtp", static_cast<double>(m.truePeakMax), alloc);
        doc.AddMember("samplePeakMaxDbfs", static_cast<double>(m.samplePeakMax), alloc);

        // Broadcast & Streaming Platform Compliance Flags
        rapidjson::Value compliance(rapidjson::kObjectType);
        compliance.AddMember("spotifyYoutubePass",
            m.hasSignal && std::abs(m.integratedLufs - (-14.0f)) <= 1.0f && m.truePeakMax <= -1.0f, alloc);
        compliance.AddMember("applePodcastsPass",
            m.hasSignal && std::abs(m.integratedLufs - (-16.0f)) <= 1.0f && m.truePeakMax <= -1.0f, alloc);
        compliance.AddMember("ebuR128Pass",
            m.hasSignal && std::abs(m.integratedLufs - (-23.0f)) <= 0.5f && m.truePeakMax <= -1.0f, alloc);
        compliance.AddMember("atscA85Pass",
            m.hasSignal && std::abs(m.integratedLufs - (-24.0f)) <= 1.0f && m.truePeakMax <= -2.0f, alloc);
        doc.AddMember("compliance", compliance, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_loudness_normalize_target(double t0, double t1, double target_lufs,
                                  double max_true_peak_dbtp, bool selected_tracks_only) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        if (!std::isfinite(t0) || !std::isfinite(t1) || !std::isfinite(target_lufs)
            || !std::isfinite(max_true_peak_dbtp) || target_lufs < -50.0 || target_lufs > -3.0) {
            st.setError("Invalid loudness range, target or peak ceiling.");
            return false;
        }
        stopStreamAndReset(st);

        auto targets = collectLoudnessTargets(st, selected_tracks_only);
        if (targets.empty()) {
            st.setError("No audible audio tracks found to normalize.");
            return false;
        }

        double a = 0.0, b = 0.0, rate = 48000.0;
        LoudnessMetrics before = measureTracksLoudness(st, targets, t0, t1, selected_tracks_only, a, b, rate);
        if (!before.hasSignal || before.integratedLufs <= -69.5f) {
            st.setError("No audible audio signal detected in the selected range.");
            return false;
        }

        std::vector<int64_t> targetIds;
        for (const WaveTrack* wt : targets) {
            if (wt->GetEndTime() > a && wt->GetStartTime() < b)
                targetIds.push_back(static_cast<int64_t>(wt->GetId()));
        }

        // Processing replaces WaveTracks. Keep IDs across passes, and restore
        // the original track selection before measuring or capturing history.
        auto& history = ProjectHistory::Get(*st.project);
        history.ModifyState(false);
        const auto amplify = [&](double db) {
            // Amplify accepts +/-50 dB per pass. Very quiet sources can need more.
            while (std::abs(db) > 0.0001) {
                const auto step = std::clamp(db, -50.0, 50.0);
                const auto ratio = std::pow(10.0, step / 20.0);
                if (!applyLoudnessStep(st, "builtin:Amplify",
                    "{\"Ratio\":" + std::to_string(ratio) + ",\"AllowClipping\":true}", targetIds, a, b))
                    return false;
                db -= step;
            }
            return true;
        };
        const auto measure = [&] {
            double start, end, sr;
            return measureTracksLoudness(st, collectLoudnessTargets(st, selected_tracks_only),
                                         a, b, selected_tracks_only, start, end, sr);
        };
        const auto normalize = [&] {
            if (!amplify(target_lufs - before.integratedLufs)) return false;
            if (max_true_peak_dbtp >= 0.0) return true;
            auto actual = measure();
            if (actual.truePeakMax > max_true_peak_dbtp) {
                const double db = std::clamp(max_true_peak_dbtp - 0.15, -30.0, 0.0);
                const std::string limiter = "{\"thresholdDb\":" + std::to_string(db) +
                    ",\"makeupTargetDb\":" + std::to_string(db) +
                    ",\"kneeWidthDb\":1.0,\"lookaheadMs\":2.0,\"releaseMs\":45.0}";
                if (!applyLoudnessStep(st, "builtin:Limiter", limiter, targetIds, a, b)) return false;
                actual = measure();
                // The combined mix may still exceed individual track ceilings.
                if (actual.truePeakMax > max_true_peak_dbtp) {
                    if (!amplify(std::max(-100.0, max_true_peak_dbtp - actual.truePeakMax - 0.05))) return false;
                    actual = measure();
                }
            }
            if (!actual.hasSignal || !(actual.truePeakMax <= max_true_peak_dbtp)) {
                st.setError("Could not meet the true peak ceiling. Audio was left unchanged.");
                return false;
            }
            return true;
        };
        try {
            if (normalize()) {
                st.pushUndo("Normalized Loudness", "Normalize Loudness");
                return true;
            }
        } catch (...) {
            history.RollbackState();
            throw;
        }
        history.RollbackState();
        return false;
    } AU_CATCH_ALL_RET(false)
}
