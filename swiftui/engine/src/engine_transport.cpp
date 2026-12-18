#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-audio-io/PlaybackSchedule.h"
#include "au3-audio-io/ProjectAudioIO.h"
#include "au3-fft/FFT.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/AudioIOSequences.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <vector>

namespace au_studio {

// ============================================================================
// EngineMeterSender (Real-Time Per-Track + Master Metering & Scope Ring Buffer)
// ============================================================================

void EngineMeterSender::push(uint8_t channel, const InterleavedSampleData& data, const std::optional<TrackId>& trackId) {
    if (!data.buffer || data.frames == 0 || data.nChannels == 0) return;

    float peakL = 0.0f, peakR = 0.0f;
    double sumSqL = 0.0, sumSqR = 0.0;
    size_t nCh = data.nChannels;
    size_t frames = data.frames;

    if (nCh >= 2) {
        for (size_t i = 0; i < frames; ++i) {
            float l = data.buffer[i * nCh + 0];
            float r = data.buffer[i * nCh + 1];
            float al = std::abs(l), ar = std::abs(r);
            if (al > peakL) peakL = al;
            if (ar > peakR) peakR = ar;
            sumSqL += double(l) * double(l);
            sumSqR += double(r) * double(r);
        }
    } else {
        for (size_t i = 0; i < frames; ++i) {
            float s = data.buffer[i];
            float a = std::abs(s);
            if (a > peakL) peakL = a;
            sumSqL += double(s) * double(s);
        }
        peakR = peakL;
        sumSqR = sumSqL;
    }

    float rmsL = static_cast<float>(std::sqrt(sumSqL / frames));
    float rmsR = static_cast<float>(std::sqrt(sumSqR / frames));
    float pDbL = linearToDb(peakL);
    float pDbR = linearToDb(peakR);
    float rDbL = linearToDb(rmsL);
    float rDbR = linearToDb(rmsR);
    bool clip = (peakL >= 0.999f || peakR >= 0.999f);

    std::lock_guard<std::mutex> lock(m_mutex);
    if (!trackId.has_value()) {
        // Master bus
        m_master.peakL = std::max(m_master.peakL, pDbL);
        m_master.peakR = std::max(m_master.peakR, pDbR);
        m_master.rmsL = std::max(m_master.rmsL, rDbL);
        m_master.rmsR = std::max(m_master.rmsR, rDbR);
        m_master.clipped = m_master.clipped || clip;

        // Feed live master ring buffer for FFT Analyzer & Stereo Phase Correlation Scope
        for (size_t i = 0; i < frames; ++i) {
            float l = (nCh >= 2) ? data.buffer[i * nCh + 0] : data.buffer[i];
            float r = (nCh >= 2) ? data.buffer[i * nCh + 1] : data.buffer[i];
            m_scopeL[m_scopeWritePos] = l;
            m_scopeR[m_scopeWritePos] = r;
            m_scopeWritePos = (m_scopeWritePos + 1) % kScopeCapacity;
        }
        m_scopeAvailable = std::min(kScopeCapacity, m_scopeAvailable + frames);
    } else {
        auto& tm = m_tracks[trackId->value];
        if (channel == 0) {
            tm.peakL = std::max(tm.peakL, pDbL);
            tm.rmsL = std::max(tm.rmsL, rDbL);
            if (nCh >= 2) {
                tm.peakR = std::max(tm.peakR, pDbR);
                tm.rmsR = std::max(tm.rmsR, rDbR);
            } else {
                tm.peakR = tm.peakL;
                tm.rmsR = tm.rmsL;
            }
        } else {
            tm.peakR = std::max(tm.peakR, pDbL);
            tm.rmsR = std::max(tm.rmsR, rDbL);
        }
        tm.clipped = tm.clipped || clip;
    }
}

void EngineMeterSender::start(double sampleRate) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_sampleRate = sampleRate;
    m_master = {};
    m_tracks.clear();
}

void EngineMeterSender::stop() {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_master = {};
    m_tracks.clear();
}

ChannelMeterValues EngineMeterSender::pollMaster() {
    std::lock_guard<std::mutex> lock(m_mutex);
    ChannelMeterValues out = m_master;
    m_master = {};
    return out;
}

std::map<int64_t, ChannelMeterValues> EngineMeterSender::pollTracks() {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto out = m_tracks;
    for (auto& [_, v] : m_tracks) v = {};
    return out;
}

int EngineMeterSender::readScopeSamples(float* outL, float* outR, int maxFrames) {
    if (!outL || !outR || maxFrames <= 0) return 0;
    std::lock_guard<std::mutex> lock(m_mutex);
    size_t count = std::min(static_cast<size_t>(maxFrames), m_scopeAvailable);
    if (count == 0) return 0;
    size_t startPos = (m_scopeWritePos + kScopeCapacity - count) % kScopeCapacity;
    for (size_t i = 0; i < count; ++i) {
        size_t idx = (startPos + i) % kScopeCapacity;
        outL[i] = m_scopeL[idx];
        outR[i] = m_scopeR[idx];
    }
    return static_cast<int>(count);
}

} // namespace au_studio

using namespace au_studio;

extern "C" {

// ============================================================================
// Transport, Playback, Recording & Live Metering
// ============================================================================

bool au_transport_play(double start_time, double end_time, bool loop) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return false;
    auto* aio = AudioIO::Get();
    if (!aio) return false;

    if (aio->IsBusy()) {
        aio->StopStream();
        aio->WaitWhileBusy();
    }

    auto& tracks = TrackList::Get(*st.project);
    double trackEnd = tracks.GetEndTime();
    if (trackEnd <= 0.0) {
        st.setError("No audio on timeline to play");
        return false;
    }

    double t0 = std::max(0.0, start_time);
    double t1 = (end_time > t0) ? end_time : trackEnd;
    if (t0 >= t1) t0 = 0.0;

    TransportSequences seqs;
    for (const WaveTrack* wt : tracks.Any<const WaveTrack>()) {
        seqs.playbackSequences.push_back(wt->SharedPointer<const WaveTrack>());
    }
    if (seqs.playbackSequences.empty()) return false;

    auto& vi = ViewInfo::Get(*st.project);
    vi.playRegion.SetTimes(t0, t1);
    vi.playRegion.SetActive(loop);

    auto options = ProjectAudioIO::DefaultOptionsFactory(*st.project, false);
    options.rate = ProjectRate::Get(*st.project).GetRate();
    options.loopEnabled = loop;
    options.variableSpeed = std::abs(st.playbackSpeed - 1.0) > 1e-4;
    options.pStartTime = t0;
    options.playbackMeter = st.playbackMeter;

    ProjectAudioIO::Get(*st.project).SetPlaySpeed(st.playbackSpeed);
    int token = aio->StartStream(seqs, t0, t1, trackEnd, options);
    if (token <= 0) {
        st.setError("Failed to start audio playback: " + wxToUtf8(aio->LastPaErrorString()));
        return false;
    }

    ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
    st.activeStreamToken = token;
    st.loopEnabled = loop;
    st.loopStart = t0;
    st.loopEnd = t1;
    st.playheadFallback = t0;
    st.isRecording = false;
    return true;
}

bool au_transport_pause(bool paused) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    auto* aio = AudioIO::Get();
    if (!aio || !aio->IsBusy()) return false;
    aio->SetPaused(paused);
    return true;
}

bool au_transport_stop(void) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    auto* aio = AudioIO::Get();
    if (aio && (aio->IsBusy() || aio->IsStreamActive() || aio->IsMonitoring())) {
        double pos = aio->GetStreamTime();
        if (pos >= 0.0) st.playheadFallback = pos;
        aio->StopStream();
        aio->WaitWhileBusy();
    }
    if (st.isRecording) {
        for (auto& wt : st.recordingTracks) {
            if (wt) wt->Flush();
        }
        st.recordingTracks.clear();
        st.isRecording = false;
        st.pushUndo("Recorded Audio", "Record");
    }
    st.activeStreamToken = -1;
    return true;
}

bool au_transport_seek(double time_sec) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    double target = std::max(0.0, time_sec);
    st.playheadFallback = target;
    auto* aio = AudioIO::Get();
    if (aio && aio->IsStreamActive()) {
        aio->SeekStream(target - aio->GetStreamTime());
    }
    return true;
}

bool au_transport_set_speed(double speed) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    st.playbackSpeed = std::clamp(speed, 0.1, 3.0);
    if (st.project) {
        ProjectAudioIO::Get(*st.project).SetPlaySpeed(st.playbackSpeed);
    }
    return true;
}

bool au_transport_record(double start_time, bool overdub, bool new_track, int channels) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return false;
    auto* aio = AudioIO::Get();
    if (!aio) return false;

    if (aio->IsBusy()) {
        aio->StopStream();
        aio->WaitWhileBusy();
    }

    auto& tracks = TrackList::Get(*st.project);
    double rate = ProjectRate::Get(*st.project).GetRate();
    size_t nCh = (channels == 1) ? 1 : 2;
    double t0 = std::max(0.0, start_time);

    TransportSequences seqs;
    if (overdub) {
        for (const WaveTrack* wt : tracks.Any<const WaveTrack>()) {
            seqs.playbackSequences.push_back(wt->SharedPointer<const WaveTrack>());
        }
    }

    std::shared_ptr<WaveTrack> recTrack;
    if (!new_track) {
        for (WaveTrack* wt : tracks.Selected<WaveTrack>()) {
            recTrack = wt->SharedPointer<WaveTrack>();
            break;
        }
    }
    if (!recTrack) {
        auto& factory = WaveTrackFactory::Get(*st.project);
        recTrack = factory.Create(nCh, floatSample, rate);
        recTrack->SetName(utf8ToWx("Recording " + std::to_string(tracks.Size() + 1)));
        tracks.Add(recTrack);
        st.trackColors[static_cast<int64_t>(recTrack->GetId())] = 0; // Reddish accent
    }
    if (t0 > 0.0 && recTrack->IsEmpty()) {
        recTrack->MoveTo(t0);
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
        st.setError("Failed to start recording: " + wxToUtf8(aio->LastPaErrorString()));
        return false;
    }

    ProjectAudioIO::Get(*st.project).SetAudioIOToken(token);
    st.activeStreamToken = token;
    st.isRecording = true;
    return true;
}

bool au_transport_start_monitoring(void) {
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
    return true;
}

bool au_transport_stop_monitoring(void) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (auto* aio = AudioIO::Get()) {
        aio->StopMonitoring();
        return true;
    }
    return false;
}

char* au_transport_state_json(void) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

    auto* aio = AudioIO::Get();
    bool playing = false, paused = false, recording = false, monitoring = false;
    double playhead = st.playheadFallback;
    if (aio) {
        playing = aio->IsStreamActive() && !aio->IsCapturing() && !aio->IsMonitoring();
        recording = aio->IsCapturing();
        monitoring = aio->IsMonitoring();
        paused = aio->IsPaused();
        if (aio->IsStreamActive() || aio->IsBusy()) {
            double t = aio->GetStreamTime();
            if (t >= 0.0) {
                playhead = t;
                st.playheadFallback = t;
            }
        }
    }

    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();
    doc.AddMember("playing", playing, alloc);
    doc.AddMember("paused", paused, alloc);
    doc.AddMember("recording", recording, alloc);
    doc.AddMember("monitoring", monitoring, alloc);
    doc.AddMember("playhead", playhead, alloc);
    doc.AddMember("loop", st.loopEnabled, alloc);
    doc.AddMember("loopStart", st.loopStart, alloc);
    doc.AddMember("loopEnd", st.loopEnd, alloc);
    doc.AddMember("speed", st.playbackSpeed, alloc);
    return jsonToCString(doc);
}

char* au_meter_poll_json(void) {
    auto& st = EngineState::get();
    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();

    ChannelMeterValues master = st.playbackMeter ? st.playbackMeter->pollMaster() : ChannelMeterValues{};
    ChannelMeterValues input = st.captureMeter ? st.captureMeter->pollMaster() : ChannelMeterValues{};
    auto trackMeters = st.playbackMeter ? st.playbackMeter->pollTracks() : std::map<int64_t, ChannelMeterValues>{};

    rapidjson::Value mObj(rapidjson::kObjectType);
    mObj.AddMember("peakL", master.peakL, alloc);
    mObj.AddMember("peakR", master.peakR, alloc);
    mObj.AddMember("rmsL", master.rmsL, alloc);
    mObj.AddMember("rmsR", master.rmsR, alloc);
    mObj.AddMember("clipped", master.clipped, alloc);
    doc.AddMember("master", mObj, alloc);

    rapidjson::Value iObj(rapidjson::kObjectType);
    iObj.AddMember("peakL", input.peakL, alloc);
    iObj.AddMember("peakR", input.peakR, alloc);
    iObj.AddMember("rmsL", input.rmsL, alloc);
    iObj.AddMember("rmsR", input.rmsR, alloc);
    iObj.AddMember("clipped", input.clipped, alloc);
    doc.AddMember("input", iObj, alloc);

    rapidjson::Value tMap(rapidjson::kObjectType);
    for (const auto& [tid, mv] : trackMeters) {
        rapidjson::Value v(rapidjson::kObjectType);
        v.AddMember("peakL", mv.peakL, alloc);
        v.AddMember("peakR", mv.peakR, alloc);
        v.AddMember("rmsL", mv.rmsL, alloc);
        v.AddMember("rmsR", mv.rmsR, alloc);
        v.AddMember("clipped", mv.clipped, alloc);
        tMap.AddMember(jsonStr(std::to_string(tid), alloc), v, alloc);
    }
    doc.AddMember("tracks", tMap, alloc);

    return jsonToCString(doc);
}

int au_meter_read_scope_samples(float* out_left, float* out_right, int max_frames) {
    auto& st = EngineState::get();
    if (!st.playbackMeter) return 0;
    return st.playbackMeter->readScopeSamples(out_left, out_right, max_frames);
}

// ============================================================================
// High-Speed Waveform & Metal Spectrogram Data Pipelines
// ============================================================================

bool au_waveform_get_peaks(int64_t track_id, int64_t clip_id, int channel,
                           double t0, double t1, int num_columns, float* out_triplets) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!out_triplets || num_columns <= 0 || t1 <= t0) return false;

    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    size_t ch = static_cast<size_t>(std::clamp(channel, 0, static_cast<int>(clip->NChannels()) - 1));
    double colDur = (t1 - t0) / static_cast<double>(num_columns);
    double rate = static_cast<double>(clip->GetRate());
    double samplesPerCol = colDur * rate;

    if (samplesPerCol <= 64.0) {
        // High zoom: read actual sample block for ultra-sharp waveforms!
        sampleCount startSample = clip->TimeToSamples(t0) - clip->GetPlayStartSample();
        if (startSample < 0) startSample = 0;
        size_t totalSamples = static_cast<size_t>(std::max(1.0, std::ceil((t1 - t0) * rate)));
        std::vector<float> raw(totalSamples, 0.0f);
        clip->GetSamples(ch, reinterpret_cast<samplePtr>(raw.data()), floatSample, startSample, totalSamples, false);

        for (int c = 0; c < num_columns; ++c) {
            size_t s0 = static_cast<size_t>((double(c) / num_columns) * totalSamples);
            size_t s1 = std::min(totalSamples, std::max(s0 + 1, static_cast<size_t>((double(c + 1) / num_columns) * totalSamples)));
            float mn = 0.0f, mx = 0.0f;
            double sq = 0.0;
            bool first = true;
            for (size_t s = s0; s < s1; ++s) {
                float v = raw[s];
                if (first) { mn = mx = v; first = false; }
                else { mn = std::min(mn, v); mx = std::max(mx, v); }
                sq += double(v) * double(v);
            }
            float rms = (s1 > s0) ? static_cast<float>(std::sqrt(sq / (s1 - s0))) : 0.0f;
            out_triplets[c * 3 + 0] = mn;
            out_triplets[c * 3 + 1] = mx;
            out_triplets[c * 3 + 2] = rms;
        }
    } else {
        // Zoomed out: leverage AU3 hierarchical block summary cache (O(1) per column!)
        for (int c = 0; c < num_columns; ++c) {
            double ct0 = t0 + c * colDur;
            double ct1 = ct0 + colDur;
            auto mm = clip->GetMinMax(ch, ct0, ct1, false);
            float rms = clip->GetRMS(ch, ct0, ct1, false);
            out_triplets[c * 3 + 0] = mm.first;
            out_triplets[c * 3 + 1] = mm.second;
            out_triplets[c * 3 + 2] = rms;
        }
    }
    return true;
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
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!out_pixels || width <= 0 || height <= 0 || t1 <= t0) return false;

    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    auto clip = clip_id >= 0 ? st.findClip(wt, clip_id) : nullptr;

    double rate = clip ? static_cast<double>(clip->GetRate()) : wt->GetRate();
    size_t ch = static_cast<size_t>(std::clamp(channel, 0, static_cast<int>(wt->NChannels()) - 1));

    // Clamp FFT size to power of 2 in [128, 8192]
    size_t fftN = 1024;
    for (size_t cand = 128; cand <= 8192; cand <<= 1) {
        if (static_cast<int>(cand) >= fft_size) { fftN = cand; break; }
    }
    size_t halfN = fftN / 2;

    // Precompute window weights using AU3 FFT NewWindowFunc
    std::vector<float> win(fftN, 1.0f);
    int wtIdx = std::clamp(window_type, 0, static_cast<int>(eWinFuncCount) - 1);
    NewWindowFunc(wtIdx, fftN, false, win.data());
    double winSum = 0.0;
    for (float w : win) winSum += w;
    float normScale = (winSum > 0.0) ? static_cast<float>(2.0 / winSum) : 1.0f;

    // Precompute row -> FFT bin mapping
    double nyquist = rate * 0.5;
    double fMin = std::clamp(static_cast<double>(min_freq_hz), 0.0, nyquist - 10.0);
    double fMax = std::clamp(static_cast<double>(max_freq_hz), fMin + 10.0, nyquist);
    std::vector<float> rowBins(height);
    for (int y = 0; y < height; ++y) {
        double f = freqForRow(y, height, scale_mode, fMin, fMax);
        rowBins[y] = static_cast<float>(std::clamp(f / nyquist * (halfN - 1), 0.0, double(halfN - 1)));
    }

    std::vector<float> frame(fftN, 0.0f);
    std::vector<float> realOut(fftN, 0.0f);
    std::vector<float> imagOut(fftN, 0.0f);
    std::vector<float> magDb(halfN, min_db);

    float dbRange = std::max(1.0f, max_db - min_db);
    double dt = (t1 - t0) / std::max(1, width);

    for (int x = 0; x < width; ++x) {
        double centerT = t0 + (x + 0.5) * dt;
        std::fill(frame.begin(), frame.end(), 0.0f);

        if (clip) {
            sampleCount centerS = clip->TimeToSamples(centerT) - clip->GetPlayStartSample();
            long long sStart = centerS.as_long_long() - static_cast<long long>(halfN);
            size_t skip = (sStart < 0) ? static_cast<size_t>(-sStart) : 0;
            if (skip < fftN) {
                sampleCount readStart(std::max<long long>(0, sStart));
                size_t toRead = fftN - skip;
                clip->GetSamples(ch, reinterpret_cast<samplePtr>(frame.data() + skip), floatSample, readStart, toRead, false);
            }
        } else {
            sampleCount centerS = wt->TimeToLongSamples(centerT);
            long long sStart = centerS.as_long_long() - static_cast<long long>(halfN);
            size_t skip = (sStart < 0) ? static_cast<size_t>(-sStart) : 0;
            if (skip < fftN) {
                samplePtr ptr = reinterpret_cast<samplePtr>(frame.data() + skip);
                wt->DoGet(ch, 1, &ptr, floatSample, sampleCount(std::max<long long>(0, sStart)), fftN - skip, false, FillFormat::fillZero, false);
            }
        }

        for (size_t i = 0; i < fftN; ++i) frame[i] *= win[i];
        RealFFT(fftN, frame.data(), realOut.data(), imagOut.data());

        for (size_t b = 0; b < halfN; ++b) {
            float re = realOut[b] * normScale;
            float im = imagOut[b] * normScale;
            float mag = std::sqrt(re * re + im * im);
            magDb[b] = (mag > 1e-7f) ? (20.0f * std::log10(mag)) : min_db;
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
}

// ============================================================================
// Audacity Analyzers: Plot Spectrum, Contrast (WCAG), Find Clipping
// ============================================================================

char* au_analyze_spectrum_json(double t0, double t1, int fft_size, int window_type) {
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

    std::vector<float> audio(totalS, 0.0f);
    samplePtr ptr = reinterpret_cast<samplePtr>(audio.data());
    wt->DoGet(0, 1, &ptr, floatSample, startS, totalS, false, FillFormat::fillZero, false);

    std::vector<float> win(fftN, 1.0f);
    NewWindowFunc(std::clamp(window_type, 0, static_cast<int>(eWinFuncCount) - 1), fftN, false, win.data());
    double winSum = 0.0;
    for (float w : win) winSum += w;
    double norm = (winSum > 0.0) ? (2.0 / winSum) : 1.0;

    std::vector<double> accPower(halfN, 0.0);
    std::vector<float> frame(fftN), re(fftN), im(fftN);
    size_t hop = fftN / 2;
    size_t blocks = 0;
    for (size_t pos = 0; pos + fftN <= totalS; pos += hop) {
        for (size_t i = 0; i < fftN; ++i) frame[i] = audio[pos + i] * win[i];
        RealFFT(fftN, frame.data(), re.data(), im.data());
        for (size_t b = 0; b < halfN; ++b) {
            double r = re[b] * norm;
            double m = im[b] * norm;
            accPower[b] += r * r + m * m;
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
}

char* au_analyze_contrast_json(double fg_t0, double fg_t1, double bg_t0, double bg_t1) {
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
        double sumSq = 0.0;
        size_t count = 0;
        for (const auto& clip : wt->Intervals()) {
            if (clip && clip->IntersectsPlayRegion(a, b)) {
                double r = clip->GetRMS(0, std::max(a, clip->GetPlayStartTime()), std::min(b, clip->GetPlayEndTime()), false);
                sumSq += r * r;
                ++count;
            }
        }
        if (count == 0) return -120.0;
        double rms = std::sqrt(sumSq / count);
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
}

int au_analyze_find_clipping(double t0, double t1, int start_threshold, int stop_threshold) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return 0;

    auto& list = TrackList::Get(*st.project);
    WaveTrack* wt = nullptr;
    for (WaveTrack* cand : list.Selected<WaveTrack>()) { wt = cand; break; }
    if (!wt) { for (WaveTrack* cand : list.Any<WaveTrack>()) { wt = cand; break; } }
    if (!wt) return 0;

    if (t1 <= t0) { t0 = wt->GetStartTime(); t1 = wt->GetEndTime(); }
    if (t1 <= t0) return 0;

    int startTh = std::max(1, start_threshold);
    int stopTh = std::max(1, stop_threshold);
    double rate = wt->GetRate();
    sampleCount startS = wt->TimeToLongSamples(t0);
    size_t totalS = static_cast<size_t>((t1 - t0) * rate);

    std::vector<float> buf(totalS, 0.0f);
    samplePtr ptr = reinterpret_cast<samplePtr>(buf.data());
    wt->DoGet(0, 1, &ptr, floatSample, startS, totalS, false, FillFormat::fillZero, false);

    LabelTrack* lt = nullptr;
    int found = 0;
    int clipRun = 0, okRun = 0;
    size_t runStart = 0;
    bool inClip = false;

    auto recordRun = [&](size_t s0, size_t s1, int count) {
        if (!lt) lt = LabelTrack::Create(list, wxT("Clipping"));
        double rt0 = t0 + double(s0) / rate;
        double rt1 = t0 + double(s1) / rate;
        lt->AddLabel(SelectedRegion(rt0, rt1), utf8ToWx(std::to_string(count) + " of " + std::to_string(s1 - s0)));
        ++found;
    };

    for (size_t i = 0; i < totalS; ++i) {
        bool isClipped = std::abs(buf[i]) >= 0.9999f;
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
                    recordRun(runStart, i - okRun + 1, clipRun);
                    inClip = false;
                    clipRun = 0;
                    okRun = 0;
                }
            }
        }
    }
    if (inClip) recordRun(runStart, totalS, clipRun);
    if (found > 0) st.pushUndo("Found Clipping", "Find Clipping");
    return found;
}

} // extern "C"
