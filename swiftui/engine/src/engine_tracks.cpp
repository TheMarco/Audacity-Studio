#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-effects/MixAndRender.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/Envelope.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-stretching-sequence/TempoChange.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

#include <algorithm>
#include <cmath>
#include <vector>

using namespace au_studio;

extern "C" {

// ============================================================================
// Tracks & Multitrack Mixer
// ============================================================================

int64_t au_track_add_wave(const char* name, int channels, double sample_rate) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return -1;

    size_t ch = (channels == 1) ? 1 : 2;
    double rate = sample_rate > 0 ? sample_rate : ProjectRate::Get(*st.project).GetRate();
    auto& factory = WaveTrackFactory::Get(*st.project);
    auto wt = factory.Create(ch, floatSample, rate);
    std::string tname = (name && name[0]) ? name : ("Audio Track " + std::to_string(TrackList::Get(*st.project).Size() + 1));
    wt->SetName(utf8ToWx(tname));

    TrackList::Get(*st.project).Add(wt);
    DoProjectTempoChange(*wt, ProjectTimeSignature::Get(*st.project).GetTempo());
    int64_t id = static_cast<int64_t>(wt->GetId());
    st.trackColors[id] = (st.nextColorIndex++) % 10;
    st.pushUndo("Added " + tname, "Add Track");
    return id;
}

int64_t au_track_add_label(const char* name) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return -1;

    auto& list = TrackList::Get(*st.project);
    auto* lt = (name && name[0]) ? LabelTrack::Create(list, utf8ToWx(name)) : LabelTrack::Create(list);
    int64_t id = static_cast<int64_t>(lt->GetId());
    st.trackColors[id] = 8;
    st.pushUndo("Added Marker Track", "Add Markers");
    return id;
}

bool au_track_delete(int64_t track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    Track* t = st.findTrack(track_id);
    if (!t) return false;
    TrackList::Get(*st.project).Remove(*t);
    st.trackColors.erase(track_id);
    st.pushUndo("Deleted Track", "Delete Track");
    return true;
}

int64_t au_track_duplicate(int64_t track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    Track* t = st.findTrack(track_id);
    if (!t) return -1;
    auto cloned = t->Duplicate();
    if (!cloned) return -1;
    cloned->SetName(t->GetName() + wxT(" (Copy)"));
    TrackList::Get(*st.project).Add(cloned);
    int64_t newId = static_cast<int64_t>(cloned->GetId());
    st.trackColors[newId] = (st.nextColorIndex++) % 10;
    st.pushUndo("Duplicated Track", "Duplicate Track");
    return newId;
}

bool au_track_move(int64_t track_id, int new_index) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    Track* t = st.findTrack(track_id);
    if (!t) return false;
    auto& list = TrackList::Get(*st.project);
    int curIdx = 0;
    for (Track* cand : list) {
        if (cand == t) break;
        ++curIdx;
    }
    while (curIdx < new_index && list.CanMoveDown(*t)) {
        list.MoveDown(*t);
        ++curIdx;
    }
    while (curIdx > new_index && list.CanMoveUp(*t)) {
        list.MoveUp(*t);
        --curIdx;
    }
    st.pushUndo("Reordered Track", "Move Track");
    return true;
}

bool au_track_rename(int64_t track_id, const char* name) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    Track* t = st.findTrack(track_id);
    if (!t || !name) return false;
    t->SetName(utf8ToWx(name));
    st.pushUndo("Renamed Track", "Rename Track");
    return true;
}

bool au_track_set_color(int64_t track_id, int color_index) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.findTrack(track_id)) return false;
    st.trackColors[track_id] = ((color_index % 10) + 10) % 10;
    return true;
}

bool au_track_set_gain_db(int64_t track_id, float gain_db) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    float clamped = std::clamp(gain_db, -60.0f, 36.0f);
    wt->SetVolume(dbToLinear(clamped));
    return true;
}

bool au_track_set_pan(int64_t track_id, float pan) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    wt->SetPan(std::clamp(pan, -1.0f, 1.0f));
    return true;
}

bool au_track_set_mute(int64_t track_id, bool muted) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    wt->SetMute(muted);
    return true;
}

bool au_track_set_solo(int64_t track_id, bool soloed) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    wt->SetSolo(soloed);
    return true;
}

bool au_track_set_selected(int64_t track_id, bool selected) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    Track* t = st.findTrack(track_id);
    if (!t) return false;
    t->SetSelected(selected);
    return true;
}

bool au_track_mix_to_mono(int64_t track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt || wt->NChannels() < 2) return false;
    bool ok = wt->MixDownToMono([](double) {}, []() { return false; });
    if (ok) st.pushUndo("Mixed Stereo Track to Mono", "Mix to Mono");
    return ok;
}

bool au_track_split_stereo(int64_t track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt || wt->NChannels() < 2) return false;
    auto split = wt->SplitChannels();
    if (split.empty()) return false;
    st.pushUndo("Split Stereo Track", "Split Stereo");
    return true;
}

bool au_track_swap_channels(int64_t track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt || wt->NChannels() != 2) return false;
    wt->SwapChannels();
    st.pushUndo("Swapped Stereo Channels", "Swap Channels");
    return true;
}

bool au_track_make_stereo(int64_t left_track_id, int64_t right_track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* left = st.findWaveTrack(left_track_id);
    WaveTrack* right = st.findWaveTrack(right_track_id);
    if (!left || !right || left == right || left->NChannels() != 1 || right->NChannels() != 1) return false;

    auto& list = TrackList::Get(*st.project);
    double rate = left->GetRate();
    double t0 = std::min(left->GetStartTime(), right->GetStartTime());
    double t1 = std::max(left->GetEndTime(), right->GetEndTime());
    size_t len = static_cast<size_t>(std::max(0.0, std::ceil((t1 - t0) * rate)));
    auto& factory = WaveTrackFactory::Get(*st.project);
    auto stereo = factory.Create(2, floatSample, rate);
    stereo->SetName(left->GetName());
    if (len > 0) {
        std::vector<float> bufL(len, 0.0f), bufR(len, 0.0f);
        samplePtr pL = reinterpret_cast<samplePtr>(bufL.data());
        samplePtr pR = reinterpret_cast<samplePtr>(bufR.data());
        left->DoGet(0, 1, &pL, floatSample, left->TimeToLongSamples(t0), len, false, FillFormat::fillZero, false);
        right->DoGet(0, 1, &pR, floatSample, right->TimeToLongSamples(t0), len, false, FillFormat::fillZero, false);
        stereo->Append(0, reinterpret_cast<constSamplePtr>(bufL.data()), floatSample, len);
        stereo->Append(1, reinterpret_cast<constSamplePtr>(bufR.data()), floatSample, len);
        stereo->Flush();
        stereo->MoveTo(t0);
    }
    list.Remove(*left);
    list.Remove(*right);
    list.Add(stereo);
    st.pushUndo("Combined Tracks to Stereo", "Make Stereo");
    return true;
}

bool au_track_resample(int64_t track_id, double new_rate) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt || new_rate <= 0) return false;
    wt->Resample(static_cast<int>(new_rate), [](double) {});
    st.pushUndo("Resampled Track", "Resample");
    return true;
}

int64_t au_track_mix_and_render(bool replace_originals, bool selected_only) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return -1;

    auto& list = TrackList::Get(*st.project);
    auto range = selected_only ? list.Selected<const WaveTrack>() : list.Any<const WaveTrack>();
    if (range.empty()) {
        st.setError("No audio tracks to mix");
        return -1;
    }

    double rate = ProjectRate::Get(*st.project).GetRate();
    auto& factory = WaveTrackFactory::Get(*st.project);
    auto mixed = MixAndRender(range, Mixer::WarpOptions{ st.project.get() }, wxT("Mixdown"),
                              &factory, rate, floatSample, 0.0, 0.0);
    if (!mixed) return -1;

    if (replace_originals) {
        std::vector<Track*> toRemove;
        for (WaveTrack* wt : (selected_only ? list.Selected<WaveTrack>() : list.Any<WaveTrack>())) {
            toRemove.push_back(wt);
        }
        for (Track* t : toRemove) list.Remove(*t);
    }

    list.Add(mixed);
    int64_t newId = static_cast<int64_t>(mixed->GetId());
    st.trackColors[newId] = (st.nextColorIndex++) % 10;
    st.pushUndo(replace_originals ? "Mix and Render" : "Mix and Render to New Track", "Mix & Render");
    return newId;
}

bool au_master_set_gain_db(float gain_db) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    st.masterGainDb = std::clamp(gain_db, -60.0f, 12.0f);
    if (auto* aio = AudioIO::Get()) {
        int src = 0;
        float inVol = 1.0f, outVol = 1.0f;
        aio->GetMixer(&src, &inVol, &outVol);
        aio->SetMixer(src, inVol, std::clamp(dbToLinear(st.masterGainDb), 0.0f, 2.0f));
    }
    return true;
}

float au_master_get_gain_db(void) {
    return EngineState::get().masterGainDb;
}

// ============================================================================
// Clips (Audition Multitrack Tools: Move, Trim, Slip, Razor, Fades, Crossfade, Stretch)
// ============================================================================

bool au_clip_move(int64_t track_id, int64_t clip_id, double new_play_start, int64_t dest_track_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* srcTrack = st.findWaveTrack(track_id);
    auto clip = st.findClip(srcTrack, clip_id);
    if (!srcTrack || !clip) return false;

    double targetStart = std::max(0.0, new_play_start);
    WaveTrack* dstTrack = (dest_track_id >= 0 && dest_track_id != track_id) ? st.findWaveTrack(dest_track_id) : srcTrack;
    if (!dstTrack) dstTrack = srcTrack;

    double delta = targetStart - clip->GetPlayStartTime();
    if (dstTrack == srcTrack) {
        clip->ShiftBy(delta);
    } else {
        if (dstTrack->NChannels() != clip->NChannels()) {
            st.setError("Cannot move clip between tracks with different channel counts");
            return false;
        }
        srcTrack->RemoveInterval(clip);
        clip->ShiftBy(delta);
        dstTrack->InsertInterval(clip, false);
    }

    st.pushUndo("Moved Clip", "Move Clip");
    return true;
}

bool au_clip_trim_left(int64_t track_id, int64_t clip_id, double new_play_start) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double clamped = std::clamp(new_play_start, clip->GetSequenceStartTime(), clip->GetPlayEndTime() - 0.01);
    clip->TrimLeftTo(clamped);
    st.pushUndo("Trimmed Clip Start", "Trim Clip");
    return true;
}

bool au_clip_trim_right(int64_t track_id, int64_t clip_id, double new_play_end) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double clamped = std::clamp(new_play_end, clip->GetPlayStartTime() + 0.01, clip->GetSequenceEndTime());
    clip->TrimRightTo(clamped);
    st.pushUndo("Trimmed Clip End", "Trim Clip");
    return true;
}

/// Adobe Audition Slip Tool: slides audio inside fixed play bounds [playStart, playEnd]!
bool au_clip_slip(int64_t track_id, int64_t clip_id, double delta_seconds) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double origPlayStart = clip->GetPlayStartTime();
    double origPlayEnd = clip->GetPlayEndTime();
    double trimLeft = clip->GetTrimLeft();
    double trimRight = clip->GetTrimRight();

    // Positive delta moves underlying audio right -> reduces trimLeft, increases trimRight
    double maxPos = trimLeft;
    double maxNeg = -trimRight;
    double clampedDelta = std::clamp(delta_seconds, maxNeg, maxPos);
    if (std::abs(clampedDelta) < 1e-6) return true;

    clip->ShiftBy(clampedDelta);
    clip->TrimLeftTo(origPlayStart);
    clip->TrimRightTo(origPlayEnd);
    st.pushUndo("Slipped Clip Content", "Slip Clip");
    return true;
}

bool au_clip_split_at(int64_t track_id, double time_sec) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;

    auto res = wt->SplitAt(time_sec);
    if (!res.first && !res.second) return false;
    st.pushUndo("Split Clip (Razor)", "Razor Split");
    return true;
}

bool au_clip_split_all_tracks_at(double time_sec) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return false;

    bool anySplit = false;
    for (WaveTrack* wt : TrackList::Get(*st.project).Any<WaveTrack>()) {
        auto res = wt->SplitAt(time_sec);
        if (res.first || res.second) anySplit = true;
    }
    if (anySplit) st.pushUndo("Split All Tracks (Razor All)", "Razor All");
    return anySplit;
}

bool au_clip_join(int64_t track_id, double t0, double t1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return false;
    if (t1 <= t0) {
        t0 = wt->GetStartTime();
        t1 = wt->GetEndTime();
    }
    if (t1 <= t0) return false;
    wt->Join(t0, t1, [](double) {}, true);
    st.pushUndo("Joined Clips", "Join Clips");
    return true;
}

bool au_clip_delete(int64_t track_id, int64_t clip_id, bool ripple) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!wt || !clip) return false;

    double t0 = clip->GetPlayStartTime();
    double t1 = clip->GetPlayEndTime();
    if (ripple) {
        wt->Clear(t0, t1, true);
    } else {
        wt->RemoveInterval(clip);
    }
    st.pushUndo(ripple ? "Ripple Deleted Clip" : "Deleted Clip", ripple ? "Ripple Delete" : "Delete Clip");
    return true;
}

int64_t au_clip_duplicate(int64_t track_id, int64_t clip_id, double dest_time) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!wt || !clip) return -1;

    auto copy = WaveClip::NewSharedFrom(*clip, wt->GetSampleBlockFactory(), false, false);
    double target = (dest_time >= 0.0) ? dest_time : clip->GetPlayEndTime();
    copy->ShiftBy(target - copy->GetPlayStartTime());
    copy->SetName(clip->GetName() + wxT(" (Copy)"));
    wt->InsertInterval(copy, false);
    st.pushUndo("Duplicated Clip", "Duplicate Clip");
    return copy->GetId();
}

bool au_clip_rename(int64_t track_id, int64_t clip_id, const char* name) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip || !name) return false;
    clip->SetName(utf8ToWx(name));
    st.pushUndo("Renamed Clip", "Rename Clip");
    return true;
}

bool au_clip_set_color(int64_t track_id, int64_t clip_id, int color_index) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.findClip(st.findWaveTrack(track_id), clip_id)) return false;
    st.clipColors[clip_id] = ((color_index % 10) + 10) % 10;
    return true;
}

bool au_clip_set_stretch_ratio(int64_t track_id, int64_t clip_id, double ratio) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip || ratio <= 0.05 || ratio > 20.0) return false;

    double current = clip->GetStretchRatio();
    if (current > 0.0) {
        clip->StretchBy(ratio / current);
        st.pushUndo("Time-Stretched Clip", "Time Stretch");
        return true;
    }
    return false;
}

bool au_clip_set_pitch_cents(int64_t track_id, int64_t clip_id, int cents) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;
    bool ok = clip->SetCentShift(std::clamp(cents, -1200, 1200));
    if (ok) st.pushUndo("Pitch-Shifted Clip", "Pitch Shift");
    return ok;
}

bool au_clip_set_gain_db(int64_t track_id, int64_t clip_id, float gain_db) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double lin = std::clamp(static_cast<double>(dbToLinear(gain_db)), 0.0, 4.0);
    auto& env = clip->GetEnvelope();
    env.SetRange(0.0, 4.0);
    env.Flatten(lin);
    st.pushUndo("Adjusted Clip Gain", "Clip Gain");
    return true;
}

bool au_clip_apply_fade_in(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double start = clip->GetPlayStartTime();
    double end = clip->GetPlayEndTime();
    double dur = std::clamp(duration_sec, 0.005, (end - start) * 0.95);
    auto& env = clip->GetEnvelope();
    env.SetRange(0.0, 2.0);
    double targetVal = env.GetValue(start + dur);
    if (targetVal < 0.05) targetVal = 1.0;

    // Sample smooth curve points into AU3 Envelope
    const int steps = (curve_type == 0) ? 2 : 12;
    for (int i = 0; i <= steps; ++i) {
        double u = static_cast<double>(i) / steps;
        double g = u;
        if (curve_type == 1) { // Cosine S-curve
            g = 0.5 * (1.0 - std::cos(M_PI * u));
        } else if (curve_type == 2) { // Equal-power / logarithmic
            g = std::sin(0.5 * M_PI * u);
        }
        env.InsertOrReplace(start + u * dur, std::max(0.0001, g * targetVal));
    }
    st.pushUndo("Applied Clip Fade In", "Fade In");
    return true;
}

bool au_clip_apply_fade_out(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    double start = clip->GetPlayStartTime();
    double end = clip->GetPlayEndTime();
    double dur = std::clamp(duration_sec, 0.005, (end - start) * 0.95);
    double fadeStart = end - dur;
    auto& env = clip->GetEnvelope();
    env.SetRange(0.0, 2.0);
    double startVal = env.GetValue(fadeStart);
    if (startVal < 0.05) startVal = 1.0;

    const int steps = (curve_type == 0) ? 2 : 12;
    for (int i = 0; i <= steps; ++i) {
        double u = static_cast<double>(i) / steps;
        double g = 1.0 - u;
        if (curve_type == 1) {
            g = 0.5 * (1.0 + std::cos(M_PI * u));
        } else if (curve_type == 2) {
            g = std::cos(0.5 * M_PI * u);
        }
        env.InsertOrReplace(fadeStart + u * dur, std::max(0.0001, g * startVal));
    }
    st.pushUndo("Applied Clip Fade Out", "Fade Out");
    return true;
}

/// Real Adobe Audition Crossfade: smoothly crossfades two clips across [t0, t1]
/// (joins the boundary with true sample-level equal-power or linear crossfade).
bool au_clip_crossfade(int64_t track_id, double t0, double t1, bool equal_power) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt || t1 <= t0) return false;

    // Collect clips intersecting [t0, t1] sorted by start time
    std::vector<std::shared_ptr<WaveClip>> clips;
    for (auto c : wt->Intervals()) {
        if (c && c->IntersectsPlayRegion(t0, t1)) clips.push_back(c);
    }
    std::sort(clips.begin(), clips.end(), [](const auto& a, const auto& b) {
        return a->GetPlayStartTime() < b->GetPlayStartTime();
    });

    if (clips.size() < 2) {
        st.setError("Select a region spanning two adjacent clips to crossfade");
        return false;
    }

    auto& cA = clips[0];
    auto& cB = clips[1];
    double rate = wt->GetRate();
    double halfDur = 0.5 * (t1 - t0);
    double mid = 0.5 * (t0 + t1);
    size_t len = static_cast<size_t>(std::max(1.0, std::round(halfDur * rate)));
    size_t nCh = wt->NChannels();

    // Read tail of A ([t0, mid]) and head of B ([mid, t1]), crossfade them over [t0, t0 + halfDur]
    std::vector<std::vector<float>> bufA(nCh, std::vector<float>(len, 0.0f));
    std::vector<std::vector<float>> bufB(nCh, std::vector<float>(len, 0.0f));
    std::vector<std::vector<float>> outBuf(nCh, std::vector<float>(len, 0.0f));

    sampleCount startA = wt->TimeToLongSamples(t0);
    sampleCount startB = wt->TimeToLongSamples(mid);

    std::vector<samplePtr> ptrsA(nCh), ptrsB(nCh);
    for (size_t ch = 0; ch < nCh; ++ch) {
        ptrsA[ch] = reinterpret_cast<samplePtr>(bufA[ch].data());
        ptrsB[ch] = reinterpret_cast<samplePtr>(bufB[ch].data());
    }
    wt->DoGet(0, nCh, ptrsA.data(), floatSample, startA, len, false, FillFormat::fillZero, false);
    wt->DoGet(0, nCh, ptrsB.data(), floatSample, startB, len, false, FillFormat::fillZero, false);

    for (size_t i = 0; i < len; ++i) {
        double u = (len > 1) ? static_cast<double>(i) / (len - 1) : 1.0;
        float gainA = equal_power ? static_cast<float>(std::cos(0.5 * M_PI * u)) : static_cast<float>(1.0 - u);
        float gainB = equal_power ? static_cast<float>(std::sin(0.5 * M_PI * u)) : static_cast<float>(u);
        for (size_t ch = 0; ch < nCh; ++ch) {
            outBuf[ch][i] = bufA[ch][i] * gainA + bufB[ch][i] * gainB;
        }
    }

    // Build crossfaded track snippet & ClearAndPaste seamlessly over [t0, t1]
    auto& factory = WaveTrackFactory::Get(*st.project);
    auto xfTrack = factory.Create(nCh, floatSample, rate);
    for (size_t ch = 0; ch < nCh; ++ch) {
        xfTrack->Append(ch, reinterpret_cast<constSamplePtr>(outBuf[ch].data()), floatSample, len);
    }
    xfTrack->Flush();
    wt->ClearAndPaste(t0, t1, *xfTrack, true, true);
    st.pushUndo("Crossfaded Clips", "Crossfade");
    return true;
}

// ============================================================================
// Range Editing, Selection & Clipboard
// ============================================================================

bool au_selection_set(double t0, double t1, double f0, double f1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    st.selT0 = std::max(0.0, std::min(t0, t1));
    st.selT1 = std::max(0.0, std::max(t0, t1));
    st.selF0 = f0;
    st.selF1 = f1;
    if (st.project) {
        auto& vi = ViewInfo::Get(*st.project);
        vi.selectedRegion.setTimes(st.selT0, st.selT1);
        vi.selectedRegion.setFrequencies(st.selF0, st.selF1);
    }
    return true;
}

static std::vector<WaveTrack*> targetWaveTracks(EngineState& st) {
    std::vector<WaveTrack*> out;
    if (!st.project) return out;
    auto& list = TrackList::Get(*st.project);
    for (WaveTrack* wt : list.Selected<WaveTrack>()) out.push_back(wt);
    if (out.empty()) {
        for (WaveTrack* wt : list.Any<WaveTrack>()) out.push_back(wt);
    }
    return out;
}

bool au_edit_copy(double t0, double t1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || t1 <= t0) return false;
    st.clipboardTracks.clear();
    for (WaveTrack* wt : targetWaveTracks(st)) {
        auto copied = wt->Copy(t0, t1, true);
        if (copied) st.clipboardTracks.push_back(copied);
    }
    st.clipboardDuration = t1 - t0;
    return !st.clipboardTracks.empty();
}

bool au_edit_cut(double t0, double t1, bool split_cut) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || t1 <= t0) return false;
    st.clipboardTracks.clear();
    for (WaveTrack* wt : targetWaveTracks(st)) {
        Track::Holder cut = split_cut ? wt->SplitCut(t0, t1) : wt->Cut(t0, t1, true);
        if (cut) st.clipboardTracks.push_back(cut);
    }
    st.clipboardDuration = t1 - t0;
    st.pushUndo(split_cut ? "Split Cut Audio" : "Cut Audio", split_cut ? "Split Cut" : "Cut");
    return true;
}

bool au_edit_paste(double t0) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || st.clipboardTracks.empty()) return false;
    auto targets = targetWaveTracks(st);
    if (targets.empty()) {
        au_track_add_wave("Pasted Audio", 2, ProjectRate::Get(*st.project).GetRate());
        targets = targetWaveTracks(st);
    }
    size_t n = std::min(targets.size(), st.clipboardTracks.size());
    for (size_t i = 0; i < n; ++i) {
        if (auto* srcWt = dynamic_cast<WaveTrack*>(st.clipboardTracks[i].get())) {
            targets[i]->ClearAndPaste(t0, t0, *srcWt, true, true);
        }
    }
    st.pushUndo("Pasted Audio", "Paste");
    return true;
}

bool au_edit_delete(double t0, double t1, bool ripple) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || t1 <= t0) return false;
    for (WaveTrack* wt : targetWaveTracks(st)) {
        if (ripple) wt->Clear(t0, t1, true);
        else wt->SplitDelete(t0, t1);
    }
    st.pushUndo(ripple ? "Ripple Deleted Selection" : "Split Deleted Selection", ripple ? "Delete" : "Split Delete");
    return true;
}

bool au_edit_silence(double t0, double t1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || t1 <= t0) return false;
    for (WaveTrack* wt : targetWaveTracks(st)) {
        wt->Silence(t0, t1, [](double) {});
    }
    st.pushUndo("Silenced Selection", "Silence Audio");
    return true;
}

bool au_edit_trim_to_selection(double t0, double t1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || t1 <= t0) return false;
    for (WaveTrack* wt : targetWaveTracks(st)) {
        wt->Trim(t0, t1);
    }
    st.pushUndo("Trimmed Audio to Selection", "Trim");
    return true;
}

bool au_edit_insert_silence(double t0, double duration) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || duration <= 0.0) return false;
    for (WaveTrack* wt : targetWaveTracks(st)) {
        wt->InsertSilence(t0, duration);
    }
    st.pushUndo("Inserted Silence", "Insert Silence");
    return true;
}

double au_edit_find_zero_crossing(int64_t track_id, double time_sec) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    if (!wt) return time_sec;

    double rate = wt->GetRate();
    const size_t window = static_cast<size_t>(std::max(32.0, rate * 0.02));
    sampleCount center = wt->TimeToLongSamples(time_sec);
    sampleCount start = (center.as_long_long() > static_cast<long long>(window / 2))
        ? sampleCount(center.as_long_long() - static_cast<long long>(window / 2))
        : sampleCount(0);

    std::vector<float> buf(window, 0.0f);
    samplePtr ptr = reinterpret_cast<samplePtr>(buf.data());
    wt->DoGet(0, 1, &ptr, floatSample, start, window, false, FillFormat::fillZero, false);

    size_t bestIdx = window / 2;
    double bestScore = 1e9;
    for (size_t i = 1; i < window; ++i) {
        if ((buf[i - 1] <= 0.0f && buf[i] >= 0.0f) || (buf[i - 1] >= 0.0f && buf[i] <= 0.0f)) {
            double dist = std::abs(static_cast<double>(i) - static_cast<double>(window / 2));
            double score = dist + std::abs(buf[i]) * 50.0;
            if (score < bestScore) {
                bestScore = score;
                bestIdx = i;
            }
        }
    }
    return wt->LongSamplesToTime(start + static_cast<long long>(bestIdx));
}

// ============================================================================
// Automation Envelopes (Real AU3 Clip Volume Envelopes)
// ============================================================================

bool au_envelope_set_point(int64_t track_id, int64_t clip_id, double time_sec, double linear_gain) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    auto& env = clip->GetEnvelope();
    env.SetRange(0.0, 2.0);
    double clampedTime = std::clamp(time_sec, clip->GetPlayStartTime(), clip->GetPlayEndTime());
    double clampedGain = std::clamp(linear_gain, 0.0001, 2.0);
    env.InsertOrReplace(clampedTime, clampedGain);
    st.pushUndo("Edited Volume Automation", "Envelope");
    return true;
}

bool au_envelope_remove_point(int64_t track_id, int64_t clip_id, int point_index) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    auto& env = clip->GetEnvelope();
    if (point_index < 0 || static_cast<size_t>(point_index) >= env.GetNumberOfPoints()) return false;
    env.Delete(point_index);
    st.pushUndo("Removed Automation Point", "Envelope");
    return true;
}

bool au_envelope_clear(int64_t track_id, int64_t clip_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    clip->GetEnvelope().Flatten(1.0);
    st.pushUndo("Reset Clip Automation", "Reset Envelope");
    return true;
}

bool au_envelope_sample_curve(int64_t track_id, int64_t clip_id, double t0, double t1, float* out_values, int num_samples) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!out_values || num_samples <= 0 || t1 <= t0) return false;
    WaveTrack* wt = st.findWaveTrack(track_id);
    auto clip = st.findClip(wt, clip_id);
    if (!clip) return false;

    const auto& env = clip->GetEnvelope();
    std::vector<double> tmp(num_samples);
    double step = (t1 - t0) / std::max(1, num_samples - 1);
    env.GetValues(tmp.data(), num_samples, t0, step);
    for (int i = 0; i < num_samples; ++i) {
        out_values[i] = static_cast<float>(tmp[i]);
    }
    return true;
}

// ============================================================================
// Labels / Markers (AU3 LabelTrack)
// ============================================================================

int64_t au_label_add(int64_t label_track_id, double t0, double t1, const char* title) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project) return -1;

    LabelTrack* lt = st.findLabelTrack(label_track_id);
    if (!lt) {
        for (LabelTrack* cand : TrackList::Get(*st.project).Any<LabelTrack>()) { lt = cand; break; }
        if (!lt) lt = LabelTrack::Create(TrackList::Get(*st.project), wxT("Markers"));
    }
    SelectedRegion reg(std::min(t0, t1), std::max(t0, t1));
    int64_t id = lt->AddLabel(reg, utf8ToWx(title ? title : "Marker"));
    st.pushUndo("Added Marker", "Add Marker");
    return id;
}

bool au_label_update(int64_t label_track_id, int64_t label_id, double t0, double t1, const char* title) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    LabelTrack* lt = st.findLabelTrack(label_track_id);
    if (!lt) return false;
    int idx = lt->GetLabelIndex(label_id);
    if (idx < 0) return false;
    const auto* existing = lt->GetLabel(idx);
    if (!existing) return false;
    LabelStruct updated = *existing;
    updated.selectedRegion.setTimes(std::min(t0, t1), std::max(t0, t1));
    if (title) updated.title = utf8ToWx(title);
    lt->SetLabel(static_cast<size_t>(idx), updated);
    st.pushUndo("Updated Marker", "Edit Marker");
    return true;
}

bool au_label_delete(int64_t label_track_id, int64_t label_id) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    LabelTrack* lt = st.findLabelTrack(label_track_id);
    if (!lt) return false;
    lt->DeleteLabelById(label_id);
    st.pushUndo("Deleted Marker", "Delete Marker");
    return true;
}

} // extern "C"
