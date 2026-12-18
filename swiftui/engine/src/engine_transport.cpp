#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-audio-io/PlaybackSchedule.h"
#include "au3-audio-io/ProjectAudioIO.h"
#include "au3-fft/FFT.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/AudioIOSequences.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-stretching-sequence/StretchingSequence.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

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
            if (stride == 1) {
                // Mono output: duplicate L to R and commit stereo scope pair immediately
                AtomicMeterSlot::atomicMax(m_master.peakR, peakDb);
                AtomicMeterSlot::atomicMax(m_master.rmsR, rmsDb);
                uint64_t pos = m_scopeCommitted.load(std::memory_order_relaxed);
                for (size_t i = 0; i < frames; ++i) {
                    const float s = data.buffer[i];
                    const size_t idx = static_cast<size_t>(pos & kScopeMask);
                    m_scopeL[idx] = s;
                    m_scopeR[idx] = s;
                    ++pos;
                }
                m_scopeCommitted.store(pos, std::memory_order_release);
                m_pendingLFrames = 0;
            } else {
                // Stereo output: stage L into m_pendingL; channel 1 will commit paired L+R!
                m_master.flags.fetch_or(2u, std::memory_order_relaxed);
                const size_t count = std::min(frames, kScopeCapacity);
                const size_t start = frames - count;
                for (size_t i = 0; i < count; ++i) {
                    m_pendingL[i] = data.buffer[(start + i) * stride];
                }
                m_pendingLFrames = count;
            }
        } else if (channel == 1) {
            m_master.flags.fetch_or(2u, std::memory_order_relaxed);
            AtomicMeterSlot::atomicMax(m_master.peakR, peakDb);
            AtomicMeterSlot::atomicMax(m_master.rmsR, rmsDb);

            // Commit aligned L+R pair atomically to the lock-free scope ring!
            const size_t count = std::min(frames, kScopeCapacity);
            const size_t start = frames - count;
            const size_t paired = std::min(count, m_pendingLFrames);
            uint64_t pos = m_scopeCommitted.load(std::memory_order_relaxed);
            for (size_t i = 0; i < count; ++i) {
                const size_t idx = static_cast<size_t>(pos & kScopeMask);
                m_scopeL[idx] = (i < paired) ? m_pendingL[i] : 0.0f;
                m_scopeR[idx] = data.buffer[(start + i) * stride];
                ++pos;
            }
            m_scopeCommitted.store(pos, std::memory_order_release);
            m_pendingLFrames = 0;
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
    m_pendingLFrames = 0;
    m_scopeCommitted.store(0, std::memory_order_release);
}

void EngineMeterSender::stop() {
    m_master.resetValues();
    const int count = m_trackSlotCount.load(std::memory_order_acquire);
    for (int i = 0; i < count; ++i) {
        m_trackSlots[i].resetValues();
    }
    m_pendingLFrames = 0;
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
    // Seqlock-style snapshot read from lock-free ring buffer (paired L/R guaranteed!)
    for (int attempt = 0; attempt < 3; ++attempt) {
        const uint64_t end1 = m_scopeCommitted.load(std::memory_order_acquire);
        if (end1 == 0) return 0;
        const size_t avail = static_cast<size_t>(std::min<uint64_t>(end1, kScopeCapacity / 2));
        const size_t count = std::min(static_cast<size_t>(maxFrames), avail);
        const uint64_t start = end1 - count;
        for (size_t i = 0; i < count; ++i) {
            const size_t idx = static_cast<size_t>((start + i) & kScopeMask);
            outL[i] = m_scopeL[idx];
            outR[i] = m_scopeR[idx];
        }
        std::atomic_thread_fence(std::memory_order_acquire);
        const uint64_t end2 = m_scopeCommitted.load(std::memory_order_relaxed);
        // Safe as long as writer did not wrap over our read window
        if (end2 - start < kScopeCapacity) {
            return static_cast<int>(count);
        }
    }
    return 0;
}

size_t EngineMeterSender::drainNewScopeSamples(uint64_t& cursor,
                                               std::vector<float>& outL,
                                               std::vector<float>& outR,
                                               double& outSampleRate) {
    outSampleRate = m_sampleRate.load(std::memory_order_relaxed);
    const uint64_t end1 = m_scopeCommitted.load(std::memory_order_acquire);
    if (end1 == 0) {
        cursor = 0;
        return 0;
    }
    // Detect stream restart (m_scopeCommitted reset to 0 on EngineMeterSender::start)
    if (end1 < cursor) {
        cursor = 0;
    }
    uint64_t delta = end1 - cursor;
    if (delta == 0) return 0;
    if (delta > kScopeCapacity - 512) {
        // Writer advanced more than ring capacity since last poll; clamp to newest safe window
        cursor = end1 - (kScopeCapacity - 512);
        delta = end1 - cursor;
    }
    const size_t count = static_cast<size_t>(delta);
    outL.resize(count);
    outR.resize(count);
    const uint64_t start = cursor;
    for (size_t i = 0; i < count; ++i) {
        const size_t idx = static_cast<size_t>((start + i) & kScopeMask);
        outL[i] = m_scopeL[idx];
        outR[i] = m_scopeR[idx];
    }
    std::atomic_thread_fence(std::memory_order_acquire);
    const uint64_t end2 = m_scopeCommitted.load(std::memory_order_relaxed);
    cursor = end1;
    if (end2 - start >= kScopeCapacity) {
        // Rare wrap during copy; discard corrupted chunk and resync cursor
        cursor = end2;
        return 0;
    }
    return count;
}

// ============================================================================
// Centralized Safe Stream Teardown (Fixes Pause->Stop->Play & Dangling Track Refs)
// ============================================================================

void stopStreamAndReset(EngineState& st) {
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

    if (st.isRecording) {
        for (auto& wt : st.recordingTracks) {
            if (wt) wt->Flush();
        }
        st.recordingTracks.clear();
        st.isRecording = false;
        if (st.project) {
            st.pushUndo("Recorded Audio", "Record");
        }
    }

    if (st.project) {
        ProjectAudioIO::Get(*st.project).SetAudioIOToken(0);
    }
    st.retainedPlaybackTracks.clear();
    st.activeStreamToken = -1;
    st.playbackClockTarget.reset();
    st.consumedSamplesSoFar = 0;
    st.pendingSeekTarget = -1.0;
    ++st.transportGeneration;
}

// Helper: advance AU3 playback clock from PortAudio DAC timestamps & populate snapshot
static void pollTransportSnapshotLocked(EngineState& st, AUTransportSnapshot& out) {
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

        // If playback/recording stream naturally finished on its own, tear down cleanly
        if (!streamActive && st.activeStreamToken > 0 && !aio->IsMonitoring()) {
            double finalPos = aio->GetStreamTime();
            if (finalPos >= 0.0 && std::isfinite(finalPos)) {
                st.playheadFallback = finalPos;
            }
            stopStreamAndReset(st);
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
                if (st.pendingSeekTarget >= 0.0) {
                    auto now = steady_clock::now();
                    if (std::abs(t - st.pendingSeekTarget) < 0.08 || now >= st.pendingSeekUntil) {
                        st.pendingSeekTarget = -1.0;
                        playhead = t;
                        st.playheadFallback = t;
                    } else {
                        playhead = st.pendingSeekTarget;
                        st.playheadFallback = st.pendingSeekTarget;
                    }
                } else {
                    playhead = t;
                    st.playheadFallback = t;
                }
            }
        }
    }

    out.generation = st.transportGeneration;
    out.playhead = playhead;
    out.sample_rate = sr;
    out.loop_start = st.loopStart;
    out.loop_end = st.loopEnd;
    out.speed = st.playbackSpeed;
    out.playing = playing;
    out.paused = paused;
    out.recording = recording;
    out.monitoring = monitoring;
    out.loop_enabled = st.loopEnabled;
}

} // namespace au_studio

using namespace au_studio;

extern "C" {

// ============================================================================
// Transport, Playback, Recording & Live Metering
// ============================================================================

bool au_transport_play(double start_time, double end_time, bool loop) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        auto* aio = AudioIO::Get();
        if (!aio) return false;

        stopStreamAndReset(st);

        auto& tracks = TrackList::Get(*st.project);
        double trackEnd = tracks.GetEndTime();
        if (trackEnd <= 0.0) {
            st.setError("No audio on timeline to play");
            return false;
        }

        double t0 = std::max(0.0, start_time);
        double t1 = (end_time > t0) ? end_time : trackEnd;
        if (!loop && t0 >= t1) t0 = 0.0;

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
            st.retainedPlaybackTracks.push_back(sharedWt);
            seqs.playbackSequences.push_back(
                StretchingSequence::Create(*sharedWt, sharedWt->GetClipInterfaces()));
            meterTracks.emplace_back(static_cast<int64_t>(wt->GetId()), wt->NChannels() >= 2);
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
        vi.playRegion.SetTimes(loop ? loopStart : t0, loop ? loopEnd : t1);
        vi.playRegion.SetActive(loop);

        auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
        options.rate = ProjectRate::Get(*st.project).GetRate();
        options.loopEnabled = loop;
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

        ProjectAudioIO::Get(*st.project).SetPlaySpeed(st.playbackSpeed);
        aio->SetPaused(false);

        // For non-looped playback with unrestricted backward seek, start schedule at 0.0 with pStartTime = t0
        double schedT0 = loop ? loopStart : 0.0;
        double schedT1 = loop ? loopEnd : t1;
        if (!loop && t0 > schedT1) schedT1 = trackEnd;

        st.playbackClockTarget.reset();
        st.consumedSamplesSoFar = 0;
        st.pendingSeekTarget = -1.0;
        int token = aio->StartStream(seqs, schedT0, schedT1, trackEnd, options);
        if (token <= 0) {
            st.retainedPlaybackTracks.clear();
            st.setError("Failed to start audio playback: " + wxToUtf8(aio->LastPaErrorString()));
            return false;
        }

        ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
        st.activeStreamToken = token;
        st.loopEnabled = loop;
        if (loop) {
            st.loopStart = loopStart;
            st.loopEnd = loopEnd;
        }
        st.playheadFallback = t0;
        st.isRecording = false;
        ++st.transportGeneration;
        return true;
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
        stopStreamAndReset(st);
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_seek(double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* aio = AudioIO::Get();
        // Never disrupt an active recording stream!
        if (st.isRecording || (aio && aio->IsCapturing())) {
            return false;
        }

        double target = std::max(0.0, std::isfinite(time_sec) ? time_sec : 0.0);
        const bool activePlay = (aio && st.activeStreamToken > 0 && aio->IsStreamActive(st.activeStreamToken));
        if (activePlay) {
            if (st.loopEnabled && st.loopEnd > st.loopStart + 0.01) {
                target = std::clamp(target, st.loopStart, std::max(st.loopStart, st.loopEnd - 0.01));
            } else if (st.project) {
                double dur = TrackList::Get(*st.project).GetEndTime();
                if (dur > 0.0) target = std::min(target, dur);
            }
            double cur = aio->GetStreamTime();
            if (cur < 0.0 || !std::isfinite(cur)) cur = st.playheadFallback;
            st.playheadFallback = target;
            st.pendingSeekTarget = target;
            st.pendingSeekUntil = std::chrono::steady_clock::now() + std::chrono::milliseconds(140);
            aio->SeekStream(target - cur);
            AudioIoCallback::AudioCallbackInfo stale{};
            while (aio->GetAudioCallbackInfoQueue().Get(stale)) {}
            st.playbackClockTarget.reset();
            st.consumedSamplesSoFar = 0;
        } else {
            // When stopped, allow positioning playhead freely anywhere >= 0 (e.g., past track end!)
            st.playheadFallback = target;
            st.pendingSeekTarget = -1.0;
        }
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_transport_set_speed(double speed) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        st.playbackSpeed = std::clamp(speed, 0.25, 3.0);
        if (st.project) {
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

bool au_transport_record_targeted(double start_time, bool overdub, bool new_track, int channels, int64_t target_track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        auto* aio = AudioIO::Get();
        if (!aio) return false;

        stopStreamAndReset(st);

        auto& tracks = TrackList::Get(*st.project);
        double rate = ProjectRate::Get(*st.project).GetRate();
        size_t nCh = (channels == 1) ? 1 : 2;
        double t0 = std::max(0.0, start_time);

        // Honor explicit armed track ID first, then selected track, else create new track
        std::shared_ptr<WaveTrack> recTrack;
        if (!new_track && target_track_id >= 0) {
            if (auto* wt = st.findWaveTrack(target_track_id)) {
                recTrack = wt->SharedPointer<WaveTrack>();
                nCh = recTrack->NChannels();
            }
        }
        if (!new_track && !recTrack) {
            for (WaveTrack* wt : tracks.Selected<WaveTrack>()) {
                recTrack = wt->SharedPointer<WaveTrack>();
                nCh = recTrack->NChannels();
                break;
            }
        }
        if (!recTrack) {
            auto& factory = WaveTrackFactory::Get(*st.project);
            recTrack = factory.Create(nCh, floatSample, rate);
            recTrack->SetName(utf8ToWx("Recording " + std::to_string(tracks.Size() + 1)));
            tracks.Add(recTrack);
            st.trackColors[static_cast<int64_t>(recTrack->GetId())] = 0;
        }
        if (t0 > 0.0 && recTrack->IsEmpty()) {
            recTrack->MoveTo(t0);
        }

        TransportSequences seqs;
        std::vector<std::pair<int64_t, bool>> meterTracks;
        st.retainedPlaybackTracks.clear();
        if (overdub) {
            for (const WaveTrack* wt : tracks.Any<const WaveTrack>()) {
                if (wt->GetId() == recTrack->GetId()) continue;
                auto sharedWt = wt->SharedPointer<const WaveTrack>();
                st.retainedPlaybackTracks.push_back(sharedWt);
                seqs.playbackSequences.push_back(
                    StretchingSequence::Create(*sharedWt, sharedWt->GetClipInterfaces()));
                meterTracks.emplace_back(static_cast<int64_t>(wt->GetId()), wt->NChannels() >= 2);
            }
        }
        if (st.playbackMeter) {
            st.playbackMeter->prepareTracks(meterTracks);
        }

        seqs.captureSequences.push_back(recTrack);
        st.recordingTracks = { recTrack };

        auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
        options.rate = rate;
        options.pStartTime = t0;
        options.captureMeter = st.captureMeter;
        options.playbackMeter = st.playbackMeter;

        double endTime = std::numeric_limits<double>::max();
        double mixerEnd = tracks.GetEndTime();
        int token = aio->StartStream(seqs, t0, endTime, mixerEnd, options);
        if (token <= 0) {
            st.recordingTracks.clear();
            st.retainedPlaybackTracks.clear();
            st.setError("Failed to start recording: " + wxToUtf8(aio->LastPaErrorString()));
            return false;
        }

        ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
        st.activeStreamToken = token;
        st.playbackClockTarget.reset();
        st.consumedSamplesSoFar = 0;
        st.pendingSeekTarget = -1.0;
        st.isRecording = true;
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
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
        pollTransportSnapshotLocked(st, *out_snapshot);
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_transport_state_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        AUTransportSnapshot snap{};
        pollTransportSnapshotLocked(st, snap);

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        doc.AddMember("playing", snap.playing, alloc);
        doc.AddMember("paused", snap.paused, alloc);
        doc.AddMember("recording", snap.recording, alloc);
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

        out_snapshot->track_count = st.playbackMeter
            ? st.playbackMeter->pollTracksFast(out_snapshot->tracks, AU_MAX_TRACK_METERS)
            : 0;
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
            size_t n = st.playbackMeter->drainNewScopeSamples(
                st.liveLoudnessCursor, st.liveLoudnessScratchL, st.liveLoudnessScratchR, sr);
            if (n > 0) {
                if (std::abs(sr - st.liveLoudness.sampleRate()) > 1.0) {
                    st.liveLoudness.reset(sr);
                }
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
        // Keep cursor synced to current committed position so old buffered audio isn't re-ingested
        if (st.playbackMeter) {
            double dummySr = 48000.0;
            st.playbackMeter->drainNewScopeSamples(
                st.liveLoudnessCursor, st.liveLoudnessScratchL, st.liveLoudnessScratchR, dummySr);
        }
    } AU_CATCH_ALL_VOID()
}

// ============================================================================
// High-Speed Waveform & Multi-Hop Calibrated Metal Spectrogram Pipelines
// ============================================================================

static void computeClipPeaksIntoBuffer(const std::shared_ptr<WaveClip>& clip, size_t ch,
                                       double t0, double t1, int num_columns,
                                       bool allowTrimHandles, float* out_triplets) {
    const double colDur = (t1 - t0) / static_cast<double>(num_columns);
    const double rate = static_cast<double>(clip->GetRate());
    const double stretch = std::max(0.01, clip->GetStretchRatio());
    const double samplesPerCol = (colDur / stretch) * rate;
    const double playStart = clip->GetPlayStartTime();
    const double boundStart = allowTrimHandles ? clip->GetSequenceStartTime() : playStart;
    const double boundEnd = allowTrimHandles ? clip->GetSequenceEndTime() : clip->GetPlayEndTime();
    const bool touchesHandles = allowTrimHandles && (t0 < playStart - 1e-6 || t1 > clip->GetPlayEndTime() + 1e-6);

    if (samplesPerCol <= 64.0 || touchesHandles) {
        double clampedT0 = std::max(t0, boundStart);
        double clampedT1 = std::min(t1, boundEnd);
        if (clampedT1 <= clampedT0) return;

        // If touchesHandles and zoomed very far out, sample per column using stride so we never allocate gigabytes
        long long trimLeftSamples = clip->TimeToSamples(clip->GetTrimLeft()).as_long_long();
        long long seqTotalSamples = clip->TimeToSamples(clip->GetSequenceEndTime() - clip->GetSequenceStartTime()).as_long_long();
        long long relStart = clip->TimeToSamples(clampedT0 - playStart).as_long_long();
        long long relEnd = clip->TimeToSamples(clampedT1 - playStart).as_long_long();
        if (relStart + trimLeftSamples < 0) relStart = -trimLeftSamples;
        if (relEnd + trimLeftSamples > seqTotalSamples) relEnd = seqTotalSamples - trimLeftSamples;
        if (relEnd <= relStart) return;

        long long totalLL = std::max<long long>(1, relEnd - relStart + 1);
        if (totalLL <= 524288) {
            size_t totalSamples = static_cast<size_t>(totalLL);
            std::vector<float> raw(totalSamples, 0.0f);
            clip->GetSamples(ch, reinterpret_cast<samplePtr>(raw.data()), floatSample, sampleCount(relStart), totalSamples, false);

            for (int c = 0; c < num_columns; ++c) {
                double ct0 = t0 + c * colDur;
                double ct1 = ct0 + colDur;
                if (ct1 <= boundStart || ct0 >= boundEnd) continue;
                double u0 = std::clamp((ct0 - clampedT0) / std::max(1e-9, clampedT1 - clampedT0), 0.0, 1.0);
                double u1 = std::clamp((ct1 - clampedT0) / std::max(1e-9, clampedT1 - clampedT0), 0.0, 1.0);
                size_t s0 = static_cast<size_t>(u0 * totalSamples);
                size_t s1 = std::min(totalSamples, std::max(s0 + 1, static_cast<size_t>(u1 * totalSamples)));
                if (s0 >= totalSamples) s0 = totalSamples - 1;
                if (s1 <= s0) s1 = std::min(totalSamples, s0 + 1);
                float mn = raw[s0], mx = raw[s0];
                double sq = 0.0;
                for (size_t s = s0; s < s1; ++s) {
                    float v = raw[s];
                    if (v < mn) mn = v;
                    if (v > mx) mx = v;
                    sq += double(v) * double(v);
                }
                float rms = static_cast<float>(std::sqrt(sq / static_cast<double>(s1 - s0)));
                out_triplets[c * 3 + 0] = mn;
                out_triplets[c * 3 + 1] = mx;
                out_triplets[c * 3 + 2] = rms;
            }
            return;
        }
    }

    // Zoomed out: leverage AU3 hierarchical block summary cache (O(1) per column!)
    for (int c = 0; c < num_columns; ++c) {
        double ct0 = t0 + c * colDur;
        double ct1 = ct0 + colDur;
        if (ct1 <= boundStart || ct0 >= boundEnd) continue;
        double q0 = std::max(ct0, boundStart);
        double q1 = std::min(ct1, boundEnd);
        auto mm = clip->GetMinMax(ch, q0, q1, false);
        float rms = clip->GetRMS(ch, q0, q1, false);
        out_triplets[c * 3 + 0] = mm.first;
        out_triplets[c * 3 + 1] = mm.second;
        out_triplets[c * 3 + 2] = rms;
    }
}

bool au_waveform_get_peaks(int64_t track_id, int64_t clip_id, int channel,
                           double t0, double t1, int num_columns, float* out_triplets) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!out_triplets || num_columns <= 0 || t1 <= t0) return false;

        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip) return false;

        std::memset(out_triplets, 0, static_cast<size_t>(num_columns) * 3 * sizeof(float));
        size_t ch = static_cast<size_t>(std::clamp(channel, 0, static_cast<int>(clip->NChannels()) - 1));
        computeClipPeaksIntoBuffer(clip, ch, t0, t1, num_columns, true, out_triplets);
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_waveform_get_track_peaks(int64_t track_id, int channel,
                                 double t0, double t1, int num_columns, float* out_triplets) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!out_triplets || num_columns <= 0 || t1 <= t0) return false;

        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt) return false;

        std::memset(out_triplets, 0, static_cast<size_t>(num_columns) * 3 * sizeof(float));
        size_t ch = static_cast<size_t>(std::clamp(channel, 0, static_cast<int>(wt->NChannels()) - 1));
        for (const auto& clip : wt->Intervals()) {
            if (!clip) continue;
            if (clip->GetPlayEndTime() <= t0 || clip->GetPlayStartTime() >= t1) continue;
            size_t clipCh = std::min(ch, clip->NChannels() - 1);
            computeClipPeaksIntoBuffer(clip, clipCh, t0, t1, num_columns, false, out_triplets);
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

static double freqForRow(int y, int height, int scaleMode, double minHz, double maxHz) {
    double u = (height > 1) ? static_cast<double>(y) / (height - 1) : 0.0;
    if (scaleMode == 1) { // Logarithmic
        double lo = std::max(10.0, minHz);
        double hi = std::max(lo + 1.0, maxHz);
        return lo * std::pow(hi / lo, u);
    } else if (scaleMode == 2) { // Mel
        auto hzToMel = [](double f) { return 2595.0 * std::log10(1.0 + f / 700.0); };
        auto melToHz = [](double m) { return 700.0 * (std::pow(10.0, m / 2595.0) - 1.0); };
        double m0 = hzToMel(minHz);
        double m1 = hzToMel(maxHz);
        return melToHz(m0 + u * (m1 - m0));
    }
    return minHz + u * (maxHz - minHz);
}

bool au_spectrogram_compute(int64_t track_id, int64_t clip_id, int channel,
                            double t0, double t1, int width, int height,
                            int fft_size, int window_type, int scale_mode,
                            float min_freq_hz, float max_freq_hz,
                            float min_db, float max_db, float* out_pixels) {
    try {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!out_pixels || width <= 0 || height <= 0 || t1 <= t0) return false;

    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    auto clip = clip_id >= 0 ? st.findClip(wt, clip_id) : nullptr;

    double rate = clip ? static_cast<double>(clip->GetRate()) : wt->GetRate();
    size_t nCh = clip ? clip->NChannels() : wt->NChannels();
    // channel == -1 enables stereo combined-power mode (L+R power sum so anti-phase audio never vanishes!)
    bool combineStereo = (channel < 0 && nCh >= 2);
    size_t ch0 = combineStereo ? 0 : static_cast<size_t>(std::clamp(channel, 0, static_cast<int>(nCh) - 1));
    size_t chCount = combineStereo ? 2 : 1;

    // Clamp FFT size to power of 2 in [128, 8192]
    size_t fftN = 1024;
    for (size_t cand = 128; cand <= 8192; cand <<= 1) {
        if (static_cast<int>(cand) >= fft_size) { fftN = cand; break; }
    }
    size_t halfN = fftN / 2;

    std::vector<float> win(fftN, 1.0f);
    int wtIdx = std::clamp(window_type, 0, static_cast<int>(eWinFuncCount) - 1);
    NewWindowFunc(wtIdx, fftN, false, win.data());
    double winSum = 0.0;
    for (float w : win) winSum += w;
    float normScale = (winSum > 0.0) ? static_cast<float>(2.0 / winSum) : 1.0f;

    // Precompute row -> FFT bin range for proper vertical bin max/interpolation
    double nyquist = rate * 0.5;
    double fMin = std::clamp(static_cast<double>(min_freq_hz), 0.0, nyquist - 10.0);
    double fMax = std::clamp(static_cast<double>(max_freq_hz), fMin + 10.0, nyquist);
    std::vector<float> rowBins(height);
    for (int y = 0; y < height; ++y) {
        double f = freqForRow(y, height, scale_mode, fMin, fMax);
        rowBins[y] = static_cast<float>(std::clamp(f / nyquist * (halfN - 1), 0.0, double(halfN - 1)));
    }

    // P1 FIX: When zoomed out (dt > fftDur), aggregate multiple overlapping sub-hops per column
    // so short drum hits, sibilants, and clicks are NEVER missed!
    double dt = (t1 - t0) / std::max(1, width);
    double fftDur = static_cast<double>(fftN) / std::max(1.0, rate);
    int subHops = 1;
    if (dt > fftDur * 0.75) {
        subHops = std::clamp(static_cast<int>(std::ceil(dt / (fftDur * 0.5))), 2, 6);
    }

    // Use StretchingSequence if reading a whole track with potentially stretched clips
    std::shared_ptr<StretchingSequence> stretchSeq;
    if (!clip) {
        stretchSeq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
    }

    std::vector<float> frame(fftN, 0.0f);
    std::vector<float> stretchScratch0(fftN, 0.0f);
    std::vector<float> stretchScratch1(fftN, 0.0f);
    std::vector<float> realOut(fftN, 0.0f);
    std::vector<float> imagOut(fftN, 0.0f);
    std::vector<float> peakPower(halfN, 0.0f);
    std::vector<float> hopPower(halfN, 0.0f);
    std::vector<float> magDb(halfN, min_db);

    float dbRange = std::max(1.0f, max_db - min_db);
    double playStart = clip ? clip->GetPlayStartTime() : 0.0;

    auto readWindow = [&](size_t ch, double centerT) {
        std::fill(frame.begin(), frame.end(), 0.0f);
        if (clip) {
            // Stretch-safe relative sample offset inside clip!
            sampleCount centerS = clip->TimeToSamples(centerT - playStart);
            long long sStart = centerS.as_long_long() - static_cast<long long>(halfN);
            size_t skip = (sStart < 0) ? static_cast<size_t>(-sStart) : 0;
            if (skip < fftN) {
                sampleCount readStart(std::max<long long>(0, sStart));
                size_t toRead = fftN - skip;
                clip->GetSamples(ch, reinterpret_cast<samplePtr>(frame.data() + skip), floatSample, readStart, toRead, false);
            }
        } else if (stretchSeq) {
            sampleCount centerS = wt->TimeToLongSamples(centerT);
            long long sStart = centerS.as_long_long() - static_cast<long long>(halfN);
            size_t skip = (sStart < 0) ? static_cast<size_t>(-sStart) : 0;
            if (skip < fftN) {
                size_t toRead = fftN - skip;
                // StretchingSequence::GetFloats ALWAYS writes ALL NChannels() buffers!
                float* bufs[2] = { stretchScratch0.data(), stretchScratch1.data() };
                stretchSeq->GetFloats(bufs, sampleCount(std::max<long long>(0, sStart)), toRead, false);
                const float* src = (ch == 1 && stretchSeq->NChannels() >= 2) ? stretchScratch1.data() : stretchScratch0.data();
                std::memcpy(frame.data() + skip, src, toRead * sizeof(float));
            }
        }
    };

    for (int x = 0; x < width; ++x) {
        std::fill(peakPower.begin(), peakPower.end(), 0.0f);

        for (int h = 0; h < subHops; ++h) {
            double frac = (subHops == 1) ? 0.5 : (static_cast<double>(h) + 0.5) / static_cast<double>(subHops);
            double centerT = t0 + (x + frac) * dt;
            std::fill(hopPower.begin(), hopPower.end(), 0.0f);

            for (size_t cIdx = 0; cIdx < chCount; ++cIdx) {
                readWindow(ch0 + cIdx, centerT);
                for (size_t i = 0; i < fftN; ++i) frame[i] *= win[i];
                RealFFT(fftN, frame.data(), realOut.data(), imagOut.data());
                float chWeight = combineStereo ? 0.5f : 1.0f;
                for (size_t b = 0; b < halfN; ++b) {
                    float re = realOut[b] * normScale;
                    float im = imagOut[b] * normScale;
                    hopPower[b] += (re * re + im * im) * chWeight;
                }
            }

            // Peak-hold across sub-hops in this pixel column so transients stay vivid!
            for (size_t b = 0; b < halfN; ++b) {
                if (hopPower[b] > peakPower[b]) peakPower[b] = hopPower[b];
            }
        }

        for (size_t b = 0; b < halfN; ++b) {
            float p = peakPower[b];
            magDb[b] = (p > 1e-14f) ? (10.0f * std::log10(p)) : min_db;
        }

        for (int y = 0; y < height; ++y) {
            float fb = rowBins[y];
            size_t b0 = static_cast<size_t>(fb);
            size_t b1 = std::min(halfN - 1, b0 + 1);
            float frac = fb - static_cast<float>(b0);
            float db = magDb[b0] * (1.0f - frac) + magDb[b1] * frac;
            float norm = std::clamp((db - min_db) / dbRange, 0.0f, 1.0f);
            out_pixels[y * width + x] = norm;
        }
    }
    return true;
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Audacity Analyzers: Plot Spectrum, Contrast (WCAG), Find Clipping
// ============================================================================

char* au_analyze_spectrum_json(double t0, double t1, int fft_size, int window_type) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();

        if (!st.project) return jsonToCString(doc);
        WaveTrack* wt = nullptr;
        auto& list = TrackList::Get(*st.project);
        for (WaveTrack* cand : list.Selected<WaveTrack>()) { wt = cand; break; }
        if (!wt) { for (WaveTrack* cand : list.Any<WaveTrack>()) { wt = cand; break; } }
        if (!wt) return jsonToCString(doc);

        if (t1 <= t0) {
            t0 = wt->GetStartTime();
            t1 = wt->GetEndTime();
        }
        if (t1 <= t0) return jsonToCString(doc);

        size_t fftN = 2048;
        for (size_t cand = 256; cand <= 16384; cand <<= 1) {
            if (static_cast<int>(cand) >= fft_size) { fftN = cand; break; }
        }
        size_t halfN = fftN / 2;
        double rate = wt->GetRate();
        sampleCount startS = wt->TimeToLongSamples(t0);
        size_t totalS = static_cast<size_t>(std::min<double>(rate * 60.0, (t1 - t0) * rate));
        if (totalS < fftN) totalS = fftN;

        auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
        const bool isStereo = (seq && seq->NChannels() >= 2);
        std::vector<float> audioL(totalS, 0.0f);
        std::vector<float> audioR(isStereo ? totalS : 1, 0.0f);
        if (seq) {
            float* bufs[2] = { audioL.data(), audioR.data() };
            seq->GetFloats(bufs, startS, totalS, false);
        }

        std::vector<float> win(fftN, 1.0f);
        NewWindowFunc(std::clamp(window_type, 0, static_cast<int>(eWinFuncCount) - 1), fftN, false, win.data());
        double winSum = 0.0;
        for (float w : win) winSum += w;
        double norm = (winSum > 0.0) ? (2.0 / winSum) : 1.0;

        std::vector<double> accPower(halfN, 0.0);
        std::vector<float> frame(fftN), re(fftN), im(fftN);
        size_t hop = fftN / 2;
        size_t blocks = 0;
        const size_t chCount = isStereo ? 2 : 1;
        const double chWeight = isStereo ? 0.5 : 1.0;
        for (size_t pos = 0; pos + fftN <= totalS; pos += hop) {
            for (size_t ch = 0; ch < chCount; ++ch) {
                const float* src = (ch == 1) ? audioR.data() : audioL.data();
                for (size_t i = 0; i < fftN; ++i) frame[i] = src[pos + i] * win[i];
                RealFFT(fftN, frame.data(), re.data(), im.data());
                for (size_t b = 0; b < halfN; ++b) {
                    double r = re[b] * norm;
                    double m = im[b] * norm;
                    accPower[b] += (r * r + m * m) * chWeight;
                }
            }
            ++blocks;
        }

        rapidjson::Value freqs(rapidjson::kArrayType);
        rapidjson::Value dbs(rapidjson::kArrayType);
        if (blocks > 0) {
            for (size_t b = 1; b < halfN; ++b) {
                double hz = static_cast<double>(b) * rate / static_cast<double>(fftN);
                double p = accPower[b] / blocks;
                double db = (p > 1e-14) ? (10.0 * std::log10(p)) : -140.0;
                freqs.PushBack(hz, alloc);
                dbs.PushBack(db, alloc);
            }
        }
        doc.AddMember("sampleRate", rate, alloc);
        doc.AddMember("fftSize", static_cast<int>(fftN), alloc);
        doc.AddMember("freqs", freqs, alloc);
        doc.AddMember("db", dbs, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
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
        auto measureRmsDb = [&](double a, double b) -> double {
            if (!wt || b <= a) return -120.0;
            auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
            if (!seq) return -120.0;
            const double rate = wt->GetRate();
            const size_t nCh = seq->NChannels();
            const size_t totalFrames = static_cast<size_t>(std::max(0.0, std::round((b - a) * rate)));
            if (totalFrames == 0) return -120.0;

            constexpr size_t kChunk = 65536;
            std::vector<float> bufL(kChunk, 0.0f), bufR(kChunk, 0.0f);
            sampleCount pos = wt->TimeToLongSamples(a);
            size_t rem = totalFrames;
            double sumSq = 0.0;
            while (rem > 0) {
                size_t n = std::min(rem, kChunk);
                float* bufs[2] = { bufL.data(), bufR.data() };
                seq->GetFloats(bufs, pos, n, false);
                for (size_t i = 0; i < n; ++i) {
                    sumSq += double(bufL[i]) * double(bufL[i]);
                    if (nCh >= 2) sumSq += double(bufR[i]) * double(bufR[i]);
                }
                pos += static_cast<long long>(n);
                rem -= n;
            }
            double denom = static_cast<double>(totalFrames) * static_cast<double>(nCh >= 2 ? 2 : 1);
            double rms = std::sqrt(sumSq / std::max(1.0, denom));
            return (rms > 1e-6) ? 20.0 * std::log10(rms) : -120.0;
        };

        double fgDb = measureRmsDb(fg_t0, fg_t1);
        double bgDb = measureRmsDb(bg_t0, bg_t1);
        double diff = fgDb - bgDb;
        doc.AddMember("fgRmsDb", fgDb, alloc);
        doc.AddMember("bgRmsDb", bgDb, alloc);
        doc.AddMember("diffDb", diff, alloc);
        doc.AddMember("wcagPass", diff >= 20.0, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

int au_analyze_find_clipping(double t0, double t1, int start_threshold, int stop_threshold) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return 0;

        auto& list = TrackList::Get(*st.project);
        std::vector<WaveTrack*> targets;
        for (WaveTrack* cand : list.Selected<WaveTrack>()) targets.push_back(cand);
        if (targets.empty()) {
            for (WaveTrack* cand : list.Any<WaveTrack>()) targets.push_back(cand);
        }
        if (targets.empty()) return 0;

        int startTh = std::max(1, start_threshold);
        int stopTh = std::max(1, stop_threshold);

        LabelTrack* lt = nullptr;
        int found = 0;
        constexpr size_t kChunk = 65536;
        std::vector<float> bufL(kChunk, 0.0f), bufR(kChunk, 0.0f);

        for (WaveTrack* wt : targets) {
            double wt0 = t0, wt1 = t1;
            if (wt1 <= wt0) { wt0 = wt->GetStartTime(); wt1 = wt->GetEndTime(); }
            if (wt1 <= wt0) continue;

            double rate = wt->GetRate();
            sampleCount startS = wt->TimeToLongSamples(wt0);
            size_t totalS = static_cast<size_t>((wt1 - wt0) * rate);
            if (totalS == 0) continue;

            auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
            if (!seq) continue;
            const bool isStereo = (seq->NChannels() >= 2);

            int clipRun = 0, okRun = 0;
            size_t runStart = 0;
            bool inClip = false;

            auto recordRun = [&](size_t s0, size_t s1, int count) {
                if (!lt) lt = LabelTrack::Create(list, wxT("Clipping"));
                double rt0 = wt0 + double(s0) / rate;
                double rt1 = wt0 + double(s1) / rate;
                lt->AddLabel(SelectedRegion(rt0, rt1), utf8ToWx(std::to_string(count) + " of " + std::to_string(s1 - s0)));
                ++found;
            };

            size_t processed = 0;
            while (processed < totalS) {
                size_t n = std::min(totalS - processed, kChunk);
                float* bufs[2] = { bufL.data(), bufR.data() };
                seq->GetFloats(bufs, startS + static_cast<long long>(processed), n, false);
                for (size_t j = 0; j < n; ++j) {
                    size_t i = processed + j;
                    bool isClipped = (std::abs(bufL[j]) >= 0.9999f) || (isStereo && std::abs(bufR[j]) >= 0.9999f);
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
            if (inClip) recordRun(runStart, totalS, clipRun);
        }

        if (found > 0) st.pushUndo("Found Clipping", "Find Clipping");
        return found;
    } AU_CATCH_ALL_RET(0)
}

// ============================================================================
// Offline ITU-R BS.1770-4 Loudness & 4x True Peak Analyzer + Target Normalizer
// ============================================================================

static std::vector<WaveTrack*> collectLoudnessTargets(EngineState& st, bool selectedTracksOnly) {
    std::vector<WaveTrack*> out;
    if (!st.project) return out;
    auto& list = TrackList::Get(*st.project);
    if (selectedTracksOnly) {
        for (WaveTrack* wt : list.Selected<WaveTrack>()) out.push_back(wt);
        if (!out.empty()) return out;
    }
    bool anySolo = false;
    for (WaveTrack* wt : list.Any<WaveTrack>()) {
        if (wt->GetSolo()) { anySolo = true; break; }
    }
    for (WaveTrack* wt : list.Any<WaveTrack>()) {
        if (anySolo ? wt->GetSolo() : !wt->GetMute()) {
            out.push_back(wt);
        }
    }
    return out;
}

static LoudnessMetrics measureTracksLoudness(EngineState& st,
                                             const std::vector<WaveTrack*>& targets,
                                             double t0, double t1,
                                             bool includeMasterGain,
                                             double& outStart, double& outEnd,
                                             double& outRate) {
    LoudnessMetrics empty{};
    if (!st.project || targets.empty()) return empty;

    const double rate = ProjectRate::Get(*st.project).GetRate();
    outRate = (rate > 0.0) ? rate : 48000.0;

    double a = t0, b = t1;
    if (b <= a) {
        a = std::numeric_limits<double>::max();
        b = 0.0;
        for (WaveTrack* wt : targets) {
            if (wt->GetEndTime() > wt->GetStartTime()) {
                a = std::min(a, wt->GetStartTime());
                b = std::max(b, wt->GetEndTime());
            }
        }
        if (a >= b) return empty;
    }
    outStart = a;
    outEnd = b;

    const size_t totalFrames = static_cast<size_t>(std::max<long long>(0LL, std::llround((b - a) * outRate)));
    if (totalFrames == 0) return empty;

    struct TrackReader {
        WaveTrack* wt = nullptr;
        std::shared_ptr<StretchingSequence> seq;
        size_t nCh = 1;
        float gainL = 1.0f;
        float gainR = 1.0f;
        double trackRate = 48000.0;
    };
    std::vector<TrackReader> readers;
    readers.reserve(targets.size());
    const float masterLin = includeMasterGain ? dbToLinear(st.masterGainDb) : 1.0f;

    for (WaveTrack* wt : targets) {
        auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
        if (!seq) continue;
        TrackReader tr;
        tr.wt = wt;
        tr.seq = std::move(seq);
        tr.nCh = tr.seq->NChannels();
        tr.trackRate = wt->GetRate();
        const float vol = wt->GetVolume() * masterLin;
        const float pan = std::clamp(wt->GetPan(), -1.0f, 1.0f);
        // Constant-balance stereo panning matching AU3 Mixer
        tr.gainL = vol * (pan > 0.0f ? (1.0f - pan) : 1.0f);
        tr.gainR = vol * (pan < 0.0f ? (1.0f + pan) : 1.0f);
        readers.push_back(std::move(tr));
    }
    if (readers.empty()) return empty;

    LoudnessMeterBS1770 meter(outRate);
    constexpr size_t kChunk = 32768;
    std::vector<float> mixL(kChunk, 0.0f), mixR(kChunk, 0.0f);
    std::vector<float> tmpL(kChunk, 0.0f), tmpR(kChunk, 0.0f);

    size_t processed = 0;
    while (processed < totalFrames) {
        const size_t n = std::min(totalFrames - processed, kChunk);
        std::fill(mixL.begin(), mixL.begin() + static_cast<ptrdiff_t>(n), 0.0f);
        std::fill(mixR.begin(), mixR.begin() + static_cast<ptrdiff_t>(n), 0.0f);
        const double chunkStartSec = a + static_cast<double>(processed) / outRate;

        for (auto& r : readers) {
            if (std::abs(r.trackRate - outRate) < 1.0) {
                sampleCount startS = r.wt->TimeToLongSamples(chunkStartSec);
                float* bufs[2] = { tmpL.data(), tmpR.data() };
                r.seq->GetFloats(bufs, startS, n, false);
                if (r.nCh >= 2) {
                    for (size_t i = 0; i < n; ++i) {
                        mixL[i] += tmpL[i] * r.gainL;
                        mixR[i] += tmpR[i] * r.gainR;
                    }
                } else {
                    for (size_t i = 0; i < n; ++i) {
                        mixL[i] += tmpL[i] * r.gainL;
                        mixR[i] += tmpL[i] * r.gainR;
                    }
                }
            } else {
                // Linear resampling for mixed sample-rate tracks
                const size_t srcN = std::max<size_t>(2, static_cast<size_t>(std::ceil(static_cast<double>(n) * r.trackRate / outRate)) + 2);
                std::vector<float> sL(srcN, 0.0f), sR(srcN, 0.0f);
                sampleCount startS = r.wt->TimeToLongSamples(chunkStartSec);
                float* bufs[2] = { sL.data(), sR.data() };
                r.seq->GetFloats(bufs, startS, srcN, false);
                const double ratio = r.trackRate / outRate;
                for (size_t i = 0; i < n; ++i) {
                    double srcIdx = static_cast<double>(i) * ratio;
                    size_t i0 = std::min(static_cast<size_t>(srcIdx), srcN - 1);
                    size_t i1 = std::min(i0 + 1, srcN - 1);
                    float frac = static_cast<float>(srcIdx - static_cast<double>(i0));
                    float vL = sL[i0] + (sL[i1] - sL[i0]) * frac;
                    float vR = (r.nCh >= 2) ? (sR[i0] + (sR[i1] - sR[i0]) * frac) : vL;
                    mixL[i] += vL * r.gainL;
                    mixR[i] += vR * r.gainR;
                }
            }
        }

        meter.processStereo(mixL.data(), mixR.data(), n);
        processed += n;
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
        LoudnessMetrics m = measureTracksLoudness(st, targets, t0, t1, !selected_tracks_only, a, b, rate);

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
        stopStreamAndReset(st);

        auto targets = collectLoudnessTargets(st, selected_tracks_only);
        if (targets.empty()) {
            st.setError("No audible audio tracks found to normalize.");
            return false;
        }

        double a = 0.0, b = 0.0, rate = 48000.0;
        LoudnessMetrics before = measureTracksLoudness(st, targets, t0, t1, !selected_tracks_only, a, b, rate);
        if (!before.hasSignal || before.integratedLufs <= -69.5f) {
            st.setError("No audible audio signal detected in the selected range.");
            return false;
        }

        const double clampedTarget = std::clamp(target_lufs, -50.0, -3.0);
        const double gainDb = std::clamp(clampedTarget - static_cast<double>(before.integratedLufs), -48.0, 36.0);
        const double gainRatio = std::pow(10.0, gainDb / 20.0);
        const bool needsLimiter = (max_true_peak_dbtp < 0.0) && (static_cast<double>(before.truePeakMax) + gainDb > max_true_peak_dbtp);

        std::vector<int64_t> targetIds;
        targetIds.reserve(targets.size());
        for (WaveTrack* wt : targets) targetIds.push_back(static_cast<int64_t>(wt->GetId()));

        const std::string ampJson = "{\"Ratio\":" + std::to_string(gainRatio) + ",\"AllowClipping\":true}";
        for (int64_t tid : targetIds) {
            if (!au_effect_apply_targeted("builtin:Amplify", tid, a, b, -1.0, -1.0, ampJson.c_str())) {
                return false;
            }
        }

        if (needsLimiter) {
            const double ceilingDb = std::clamp(max_true_peak_dbtp - 0.15, -12.0, -0.1);
            const std::string limJson =
                "{\"thresholdDb\":" + std::to_string(ceilingDb) +
                ",\"makeupTargetDb\":" + std::to_string(ceilingDb) +
                ",\"kneeWidthDb\":1.0,\"lookaheadMs\":2.0,\"releaseMs\":45.0}";
            for (int64_t tid : targetIds) {
                au_effect_apply_targeted("builtin:Limiter", tid, a, b, -1.0, -1.0, limJson.c_str());
            }
            // Final tiny linear trim if 4x inter-sample True Peak still marginally exceeds ceiling
            auto refreshed = collectLoudnessTargets(st, selected_tracks_only);
            double a2 = 0.0, b2 = 0.0, r2 = 48000.0;
            LoudnessMetrics afterLim = measureTracksLoudness(st, refreshed, a, b, !selected_tracks_only, a2, b2, r2);
            if (afterLim.hasSignal && static_cast<double>(afterLim.truePeakMax) > max_true_peak_dbtp) {
                const double trimDb = max_true_peak_dbtp - static_cast<double>(afterLim.truePeakMax) - 0.05;
                const double trimRatio = std::pow(10.0, trimDb / 20.0);
                const std::string trimJson = "{\"Ratio\":" + std::to_string(trimRatio) + ",\"AllowClipping\":true}";
                for (int64_t tid : targetIds) {
                    au_effect_apply_targeted("builtin:Amplify", tid, a, b, -1.0, -1.0, trimJson.c_str());
                }
            }
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

} // extern "C"
