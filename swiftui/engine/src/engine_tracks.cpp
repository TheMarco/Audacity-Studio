#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-effects/MixAndRender.h"
#include "au3-import-export/ExportUtils.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/Envelope.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-stretching-sequence/StretchingSequence.h"
#include "au3-stretching-sequence/TempoChange.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <vector>

using namespace au_studio;

// Public definitions inherit C linkage from audacity_engine.h.
// Keep file-local helpers with C++ return types outside that linkage.
// ============================================================================
// Tracks & Multitrack Mixer
// ============================================================================

int64_t au_track_add_wave(const char* name, int channels, double sample_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || (sample_rate != 0 && !validSampleRate(sample_rate))) return -1;

        size_t ch = (channels == 1) ? 1 : 2;
        double rate = sample_rate > 0 ? sample_rate : ProjectRate::Get(*st.project).GetRate();
        auto& factory = WaveTrackFactory::Get(*st.project);
        auto wt = factory.Create(ch, floatSample, rate);
        std::string tname = (name && name[0]) ? name : ("Audio Track " + std::to_string(TrackList::Get(*st.project).Size() + 1));
        wt->SetName(utf8ToWx(tname));

        TrackList::Get(*st.project).Add(wt);
        int64_t id = static_cast<int64_t>(wt->GetId());
        setTrackColor(*wt, (st.nextColorIndex++) % 10);
        st.pushUndo("Added " + tname, "Add Track");
        return id;
    } AU_CATCH_ALL_RET(-1)
}

int64_t au_track_add_label(const char* name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return -1;

        auto& list = TrackList::Get(*st.project);
        auto* lt = (name && name[0]) ? LabelTrack::Create(list, utf8ToWx(name)) : LabelTrack::Create(list);
        int64_t id = static_cast<int64_t>(lt->GetId());
        setTrackColor(*lt, 8);
        st.pushUndo("Added Marker Track", "Add Markers");
        return id;
    } AU_CATCH_ALL_RET(-1)
}

bool au_track_delete(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Track* t = st.findTrack(track_id);
        if (!t) return false;
        stopStreamAndReset(st);
        TrackList::Get(*st.project).Remove(*t);
        st.pushUndo("Deleted Track", "Delete Track");
        return true;
    } AU_CATCH_ALL_RET(false)
}

int64_t au_track_duplicate(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Track* t = st.findTrack(track_id);
        if (!t) return -1;
        stopStreamAndReset(st);
        auto cloned = t->Duplicate();
        if (!cloned) return -1;
        if (auto* wave = dynamic_cast<WaveTrack*>(cloned.get()))
            RealtimeEffectList::Get(*wave).CloneStates();
        cloned->SetName(t->GetName() + wxT(" (Copy)"));
        TrackList::Get(*st.project).Add(cloned);
        int64_t newId = static_cast<int64_t>(cloned->GetId());
        setTrackColor(*cloned, (st.nextColorIndex++) % 10);
        st.pushUndo("Duplicated Track", "Duplicate Track");
        return newId;
    } AU_CATCH_ALL_RET(-1)
}

bool au_track_move(int64_t track_id, int new_index) {
    try {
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
        const int original = curIdx;
        while (curIdx < new_index && list.CanMoveDown(*t)) {
            list.MoveDown(*t);
            ++curIdx;
        }
        while (curIdx > new_index && list.CanMoveUp(*t)) {
            list.MoveUp(*t);
            --curIdx;
        }
        if (curIdx != original) st.pushUndo("Reordered Track", "Move Track");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_rename(int64_t track_id, const char* name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Track* t = st.findTrack(track_id);
        if (!t || !name) return false;
        const auto next = utf8ToWx(name);
        if (t->GetName() == next) return true;
        t->SetName(next);
        st.pushUndo("Renamed Track", "Rename Track");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_color(int64_t track_id, int color_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* track = st.findTrack(track_id);
        if (!track) return false;
        if (setTrackColor(*track, color_index)) st.pushUndo("Changed Track Color", "Track Color");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_gain_db(int64_t track_id, float gain_db) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(gain_db)) return false;
        // Splitting a hard-panned pair can produce a truly silent channel.
        // Preserve it across project interchange without silencing its PCM.
        float clamped = std::clamp(gain_db, -120.0f, 36.0f);
        const auto volume = dbToLinear(clamped);
        if (wt->GetVolume() == volume) return true;
        wt->SetVolume(volume);
        st.pushMixerUndo("Track Gain", track_id);
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_pan(int64_t track_id, float pan) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(pan)) return false;
        const auto clamped = std::clamp(pan, -1.0f, 1.0f);
        if (wt->GetPan() == clamped) return true;
        wt->SetPan(clamped);
        st.pushMixerUndo("Track Pan", track_id);
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_mute(int64_t track_id, bool muted) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt) return false;
        if (wt->GetMute() == muted) return true;
        wt->SetMute(muted);
        st.pushUndo("Changed Track Mute", "Mute");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_solo(int64_t track_id, bool soloed) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt) return false;
        if (wt->GetSolo() == soloed) return true;
        wt->SetSolo(soloed);
        st.pushUndo("Changed Track Solo", "Solo");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_selected(int64_t track_id, bool selected) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Track* t = st.findTrack(track_id);
        if (!t) return false;
        t->SetSelected(selected);
        return true;
    } AU_CATCH_ALL_RET(false)
}

// AU3 can write a prefix of a multi-clip, multi-channel or multi-track edit
// before a later block fails. Restore the whole edit, including the selection.
template<typename Edit>
static bool applyTrackEdit(EngineState& st, Edit edit) {
    auto& history = ProjectHistory::Get(*st.project);
    history.ModifyState(false);
    const auto playhead = st.playheadFallback;
    try {
        edit();
    } catch (...) {
        history.RollbackState();
        st.playheadFallback = playhead;
        st.syncSelectionFromViewInfo();
        throw;
    }
    return true;
}

bool au_track_mix_to_mono(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || wt->NChannels() < 2) return false;
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            if (wt->GetNumClips() == 0) wt->MakeMono();
            else if (!wt->MixDownToMono([](double) {}, [] { return false; }))
                throw std::runtime_error("Could not mix the track to mono");
            st.pushUndo("Mixed Stereo Track to Mono", "Mix to Mono");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_track_split_stereo(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || wt->NChannels() < 2) return false;
        stopStreamAndReset(st);
        auto& list = TrackList::Get(*st.project);
        std::vector<Track*> order;
        order.reserve(list.Size() + 1);
        // A stereo pan is a balance control. Transfer each bus gain to
        // its new mono fader before routing the two channels separately.
        const float gains[] = {wt->GetChannelVolume(0), wt->GetChannelVolume(1)};
        const auto split = wt->SplitChannels();
        if (split.size() != 2) return false;
        // AU3 appends the two new mono tracks and transfers the right
        // channel out of each original clip. The source is no longer a
        // valid stereo track and must be removed before history/autosave.
        for (auto* track : list) {
            if (track == wt) {
                order.push_back(split[0].get());
                order.push_back(split[1].get());
            } else if (track != split[0].get() && track != split[1].get()) {
                order.push_back(track);
            }
        }
        list.Remove(*wt);
        list.Permute(order);
        for (size_t ch = 0; ch < split.size(); ++ch) {
            RealtimeEffectList::Get(*split[ch]).CloneStates();
            split[ch]->SetVolume(gains[ch]);
            split[ch]->SetPan(ch == 0 ? -1.0f : 1.0f);
        }
        st.pushUndo("Split Stereo Track", "Split Stereo");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_swap_channels(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || wt->NChannels() != 2) return false;
        stopStreamAndReset(st);
        wt->SwapChannels();
        st.pushUndo("Swapped Stereo Channels", "Swap Channels");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_make_stereo(int64_t left_track_id, int64_t right_track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* left = st.findWaveTrack(left_track_id);
        WaveTrack* right = st.findWaveTrack(right_track_id);
        if (!left || !right || left == right || left->NChannels() != 1 || right->NChannels() != 1) return false;
        stopStreamAndReset(st);

        auto& list = TrackList::Get(*st.project);
        // Route temporary copies so the mixer applies each channel's
        // automation, gain and effects and leaves the originals intact
        // until the whole conversion has succeeded.
        auto pair = TrackList::Temporary(st.project.get());
        for (auto* track : {left, right}) {
            auto copy = std::static_pointer_cast<WaveTrack>(track->Duplicate());
            copy->SetPan(track == left ? -1.0f : 1.0f);
            pair->Add(copy);
        }
        auto& factory = WaveTrackFactory::Get(*st.project);
        auto mixed = MixAndRender(pair->Any<const WaveTrack>(), Mixer::WarpOptions{st.project.get()},
                                  left->GetName(), &factory, std::max(left->GetRate(), right->GetRate()),
                                  floatSample, 0, 0);
        auto stereo = std::dynamic_pointer_cast<WaveTrack>(mixed);
        if (!stereo || stereo->NChannels() != 2
            || (stereo->GetNumClips() == 0 && (left->GetNumClips() || right->GetNumClips()))) {
            st.setError("Could not combine the tracks into stereo");
            return false;
        }
        stereo->SetSelected(left->GetSelected() || right->GetSelected());
        stereo->SetMute(left->GetMute() && right->GetMute());
        stereo->SetSolo(left->GetSolo() || right->GetSolo());
        list.Insert(left, stereo, true);
        list.Remove(*left);
        list.Remove(*right);
        st.pushUndo("Combined Tracks to Stereo", "Make Stereo");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_resample(int64_t track_id, double new_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !validSampleRate(new_rate)) return false;
        if (wt->GetRate() == new_rate) return true;
        stopStreamAndReset(st);
        // Convert a copy so that a failed conversion cannot leave a track
        // containing a mixture of sample rates or erase a short clip.
        auto converted = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
        const auto clips = converted->SortedIntervalArray();
        if (clips.size() != static_cast<size_t>(wt->GetNumClips())) return false;
        for (const auto& clip : clips) {
            if (std::round(clip->GetPlayStartTime() * new_rate) >= std::round(clip->GetPlayEndTime() * new_rate)) {
                st.setError("A clip is shorter than one sample at the destination rate");
                return false;
            }
        }
        converted->Resample(static_cast<int>(new_rate), [](double) {});
        const auto original = wt->SortedIntervalArray();
        for (size_t i = 0; i < clips.size(); ++i) {
            auto& clip = *clips[i];
            // A split stores two trims on the same source. Rounding the
            // sequence length and the right trim separately can put the
            // two edges a frame apart. Restore the shared edit position.
            if (i && original[i - 1]->GetPlayEndTime() == original[i]->GetPlayStartTime()) {
                auto& left = *clips[i - 1];
                left.TrimRightTo(clip.GetPlayStartTime());
                if (left.GetPlayEndTime() != clip.GetPlayStartTime())
                    clip.SetPlayStartTime(left.GetPlayEndTime());
            }
            if (clip.IsEmpty() || (i && (clips[i - 1]->IsEmpty()
                    || clips[i - 1]->GetPlayEndTime() > clip.GetPlayStartTime()))) {
                st.setError("The new sample rate would remove or overlap a clip");
                return false;
            }
        }
        TrackList::Get(*st.project).ReplaceOne(*wt, std::move(*TrackList::Temporary(nullptr, converted)));
        st.pushUndo("Resampled Track", "Resample");
        return true;
    } AU_CATCH_ALL_RET(false)
}

int64_t au_track_mix_and_render(bool replace_originals, bool selected_only) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return -1;
        stopStreamAndReset(st);

        auto& list = TrackList::Get(*st.project);
        // Match playback/export. Never delete a muted, excluded or empty
        // track that did not contribute audio to the render.
        auto range = ExportUtils::FindExportWaveTracks(list, selected_only)
            + [](const WaveTrack* track) { return track->GetEndTime() > track->GetStartTime(); };
        if (range.empty()) {
            st.setError(selected_only ? "No audible audio tracks selected" : "No audible audio tracks to mix");
            return -1;
        }

        std::vector<Track*> originals;
        auto next = range.begin();
        for (auto* track : list) {
            if (next == range.end()) break;
            if (track == *next) {
                originals.push_back(track);
                ++next;
            }
        }
        double rate = ProjectRate::Get(*st.project).GetRate();
        auto& factory = WaveTrackFactory::Get(*st.project);
        auto mixed = MixAndRender(range, Mixer::WarpOptions{ st.project.get() }, wxT("Mixdown"),
                                  &factory, rate, floatSample, 0.0, 0.0);
        auto* wave = dynamic_cast<WaveTrack*>(mixed.get());
        if (!wave || wave->GetEndTime() <= wave->GetStartTime()) {
            st.setError("Mix and Render did not produce any audio");
            return -1;
        }
        wave->SetMute(false);
        wave->SetSolo((*range.begin())->GetSolo());

        if (replace_originals) {
            list.Insert(originals.front(), mixed, true);
            for (auto* track : originals) list.Remove(*track);
        } else {
            list.Add(mixed);
        }

        int64_t newId = static_cast<int64_t>(mixed->GetId());
        setTrackColor(*mixed, (st.nextColorIndex++) % 10);
        st.pushUndo(replace_originals ? "Mix and Render" : "Mix and Render to New Track", "Mix & Render");
        return newId;
    } AU_CATCH_ALL_RET(-1)
}

bool au_master_set_gain_db(float gain_db) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(gain_db)) return false;
        const auto clamped = std::clamp(gain_db, -60.0f, 12.0f);
        if (st.masterGainDb() == clamped) return true;
        st.setMasterGainDb(clamped);
        st.pushMixerUndo("Master Gain", -1);
        return true;
    } AU_CATCH_ALL_RET(false)
}

float au_master_get_gain_db(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return st.masterGainDb();
    } AU_CATCH_ALL_RET(0.0f)
}

// ============================================================================
// Clips (Audition Multitrack Tools: Move, Trim, Slip, Razor, Fades, Crossfade, Stretch)
// ============================================================================

// Helper: enforce AU3 non-overlapping clip invariant on any track!
static bool rangeOverlapsTrack(WaveTrack* track, const WaveClip* ignoreClip, double start, double end) {
    if (!track) return false;
    const double kEps = 0.5 / track->GetRate();
    for (const auto& other : track->Intervals()) {
        if (!other || other.get() == ignoreClip) continue;
        if (start < other->GetPlayEndTime() - kEps && end > other->GetPlayStartTime() + kEps) {
            return true;
        }
    }
    return false;
}

static std::optional<double> resolveNonOverlappingStart(WaveTrack* track, const WaveClip* ignoreClip,
                                                        double desiredStart, double duration) {
    double start = std::max(0.0, desiredStart);
    if (!rangeOverlapsTrack(track, ignoreClip, start, start + duration)) {
        return start;
    }
    // Try snapping cleanly against edges of colliding clips (closest valid magnetic stop)
    double bestStart = -1.0;
    double bestDist = 1e18;
    for (const auto& other : track->Intervals()) {
        if (!other || other.get() == ignoreClip) continue;
        double leftCand = other->GetPlayStartTime() - duration;
        if (leftCand >= 0.0 && !rangeOverlapsTrack(track, ignoreClip, leftCand, leftCand + duration)) {
            double d = std::abs(leftCand - start);
            if (d < bestDist) { bestDist = d; bestStart = leftCand; }
        }
        double rightCand = other->GetPlayEndTime();
        if (rightCand >= 0.0 && !rangeOverlapsTrack(track, ignoreClip, rightCand, rightCand + duration)) {
            double d = std::abs(rightCand - start);
            if (d < bestDist) { bestDist = d; bestStart = rightCand; }
        }
    }
    if (bestStart >= 0.0) return bestStart;
    return std::nullopt;
}

bool au_clip_move(int64_t track_id, int64_t clip_id, double new_play_start, int64_t dest_track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* srcTrack = st.findWaveTrack(track_id);
        auto clip = st.findClip(srcTrack, clip_id);
        if (!srcTrack || !clip || !std::isfinite(new_play_start)) return false;

        WaveTrack* dstTrack = (dest_track_id >= 0 && dest_track_id != track_id) ? st.findWaveTrack(dest_track_id) : srcTrack;
        if (!dstTrack) {
            st.setError("Destination track not found");
            return false;
        }

        if (dstTrack != srcTrack && dstTrack->NChannels() != clip->NChannels()) {
            st.setError("Cannot move clip between tracks with different channel counts");
            return false;
        }

        auto moved = clip;
        if (srcTrack != dstTrack) {
            moved = WaveClip::NewSharedFrom(*clip, dstTrack->GetSampleBlockFactory(), true, true);
            moved->Resample(static_cast<int>(dstTrack->GetRate()));
            if (moved->IsEmpty()) {
                st.setError("Clip is shorter than one sample at the destination rate");
                return false;
            }
        }
        const auto desiredStart = dstTrack->SnapToSample(std::max(0.0, new_play_start));
        const double dur = moved->GetPlayDuration();
        auto resolved = resolveNonOverlappingStart(dstTrack, (dstTrack == srcTrack) ? clip.get() : nullptr, desiredStart, dur);
        if (!resolved.has_value()) {
            st.setError("Clip cannot overlap another clip on the destination track");
            return false;
        }

        double targetStart = *resolved;
        double delta = targetStart - moved->GetPlayStartTime();
        if (dstTrack == srcTrack && dstTrack->TimeToLongSamples(delta) == 0) {
            return true;
        }

        stopStreamAndReset(st);
        moved->ShiftBy(delta);
        if (dstTrack != srcTrack) {
            dstTrack->InsertInterval(moved, false);
            srcTrack->RemoveInterval(clip);
        }

        st.pushUndo("Moved Clip", "Move Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_trim_left(int64_t track_id, int64_t clip_id, double new_play_start) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!wt || !clip || !std::isfinite(new_play_start)) return false;
        double minStart = std::max(0.0, wt->SnapToSample(clip->GetSequenceStartTime()));
        for (const auto& other : wt->Intervals()) {
            if (other && other.get() != clip.get() && other->GetPlayEndTime() <= clip->GetPlayStartTime()) {
                minStart = std::max(minStart, other->GetPlayEndTime());
            }
        }
        const auto maxStart = wt->SnapToSample(clip->GetPlayEndTime() - 1.0 / wt->GetRate());
        if (maxStart < minStart) return false;
        const auto clamped = std::clamp(wt->SnapToSample(new_play_start), minStart, maxStart);
        if (clamped == clip->GetPlayStartTime()) return true;
        stopStreamAndReset(st);
        clip->TrimLeftTo(clamped);
        st.pushUndo("Trimmed Clip Start", "Trim Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_trim_right(int64_t track_id, int64_t clip_id, double new_play_end) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!wt || !clip || !std::isfinite(new_play_end)) return false;
        double maxEnd = wt->SnapToSample(clip->GetSequenceEndTime());
        for (const auto& other : wt->Intervals()) {
            if (other && other.get() != clip.get() && other->GetPlayStartTime() >= clip->GetPlayEndTime()) {
                maxEnd = std::min(maxEnd, other->GetPlayStartTime());
            }
        }
        const auto minEnd = wt->SnapToSample(clip->GetPlayStartTime() + 1.0 / wt->GetRate());
        if (maxEnd < minEnd) return false;
        const auto clamped = std::clamp(wt->SnapToSample(new_play_end), minEnd, maxEnd);
        if (clamped == clip->GetPlayEndTime()) return true;
        stopStreamAndReset(st);
        clip->TrimRightTo(clamped);
        st.pushUndo("Trimmed Clip End", "Trim Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

/// Adobe Audition Slip Tool: slides audio inside fixed play bounds [playStart, playEnd]!
bool au_clip_slip(int64_t track_id, int64_t clip_id, double delta_seconds) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip || !std::isfinite(delta_seconds)) return false;

        double origPlayStart = clip->GetPlayStartTime();
        double origPlayEnd = clip->GetPlayEndTime();
        double trimLeft = clip->GetTrimLeft();
        double trimRight = clip->GetTrimRight();

        // Positive delta moves underlying audio right -> reduces trimLeft, increases trimRight
        double maxPos = trimLeft;
        double maxNeg = -trimRight;
        double clampedDelta = std::clamp(delta_seconds, maxNeg, maxPos);
        if (std::abs(clampedDelta) < 1e-6) return true;

        stopStreamAndReset(st);
        clip->ShiftBy(clampedDelta);
        clip->TrimLeftTo(origPlayStart);
        clip->TrimRightTo(origPlayEnd);
        st.pushUndo("Slipped Clip Content", "Slip Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_split_at(int64_t track_id, double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(time_sec)) return false;
        stopStreamAndReset(st);

        auto res = wt->SplitAt(time_sec);
        if (!res.first && !res.second) return false;
        st.pushUndo("Split Clip (Razor)", "Razor Split");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_split_all_tracks_at(double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(time_sec)) return false;
        stopStreamAndReset(st);

        bool anySplit = false;
        for (WaveTrack* wt : TrackList::Get(*st.project).Any<WaveTrack>()) {
            auto res = wt->SplitAt(time_sec);
            if (res.first || res.second) anySplit = true;
        }
        if (anySplit) st.pushUndo("Split All Tracks (Razor All)", "Razor All");
        return anySplit;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_join(int64_t track_id, double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt) return false;
        stopStreamAndReset(st);
        if (t1 <= t0) {
            t0 = wt->GetStartTime();
            t1 = wt->GetEndTime();
        }
        if (t1 <= t0) return false;
        return applyTrackEdit(st, [&] {
            const int before = wt->GetNumClips();
            wt->Join(t0, t1, [](double) {}, true);
            if (wt->GetNumClips() != before) st.pushUndo("Joined Clips", "Join Clips");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_delete(int64_t track_id, int64_t clip_id, bool ripple) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!wt || !clip) return false;
        stopStreamAndReset(st);

        double t0 = clip->GetPlayStartTime();
        double t1 = clip->GetPlayEndTime();
        if (ripple) {
            wt->Clear(t0, t1, true);
        } else {
            wt->RemoveInterval(clip);
        }
        st.collapseSelectionAt(t0);
        st.pushUndo(ripple ? "Ripple Deleted Clip" : "Deleted Clip", ripple ? "Ripple Delete" : "Delete Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

// A pitch shifter's output depends on its earlier input. Starting a new
// StretchingSequence at each staging block changes the signal and can click
// at every boundary. Keep the owners of the sequence and clip alive, in
// that order, until the reader is finished or the project changes.
struct au_studio::ClipReadCursor {
    static constexpr int block = 16384;
    std::shared_ptr<const WaveTrack> track;
    std::shared_ptr<WaveClip> clip;
    int64_t version;
    std::shared_ptr<StretchingSequence> sequence;
    int next = 0;

    ClipReadCursor(WaveTrack& source, const std::shared_ptr<WaveClip>& interval)
        : track(source.SharedPointer<const WaveTrack>()), clip(interval), version(clip->GetVersion()),
          sequence(StretchingSequence::Create(source, {clip})) {}

    bool read(float* left, float* right, int count) {
        float* output[] = {left, right};
        if (!sequence->GetFloats(output, clip->GetPlayStartSample() + next, count, false)) return false;
        next += count;
        return true;
    }

    bool advance(int first) {
        if (first == next) return true;
        if (!clip->HasPitchOrSpeed()) {
            next = first;
            return true;
        }
        // Starting a selection partway through a stretched clip must agree
        // with a continuous read. Discard the prefix in bounded buffers.
        std::vector<float> scratch(2 * block);
        while (next < first)
            if (!read(scratch.data(), scratch.data() + block, std::min(block, first - next))) return false;
        return true;
    }
};

static int readClipAudio(int64_t track_id, int64_t clip_id, int first, float* left, float* right,
                         int frames, bool whole, bool automation) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* track = st.findWaveTrack(track_id);
        auto clip = track ? st.findClip(track, clip_id) : nullptr;
        if (!clip || track->NChannels() < 1 || track->NChannels() > 2) return 0;
        const auto length = clip->GetPlayEndSample() - clip->GetPlayStartSample();
        if (length <= 0 || length > std::numeric_limits<int>::max()) return 0;
        if (whole && !left && !right) return static_cast<int>(length.as_size_t());
        if (!left || !right || first < 0 || frames <= 0 || (whole && length != frames)
            || frames > length || first > length - frames) return 0;
        const auto start = clip->GetPlayStartSample() + first;

        // Reading the clip directly avoids changing selection, solo, mute or
        // transport state to isolate a track for a temporary mixdown.
        auto cursor = std::move(st.clipReader);
        if (!cursor || cursor->track.get() != track || cursor->clip != clip
            || cursor->version != clip->GetVersion() || cursor->next > first)
            cursor = std::make_shared<ClipReadCursor>(*track, clip);
        if (!cursor->advance(first)) return 0;
        constexpr int block = ClipReadCursor::block;
        std::vector<double> gains(automation ? block : 0);
        for (int offset = 0; offset < frames;) {
            const int n = std::min(block, frames - offset);
            float* output[] = {left + offset, right + offset};
            if (!cursor->read(output[0], output[1], n)) return 0;
            if (!automation) {
                if (track->NChannels() == 1) std::copy_n(output[0], n, output[1]);
                offset += n;
                continue;
            }
            clip->GetEnvelope().GetValues(gains.data(), n, (start + offset).as_double() / track->GetRate(),
                                          1.0 / track->GetRate());
            for (int i = 0; i < n; ++i) {
                output[0][i] *= gains[i];
                if (track->NChannels() == 2) output[1][i] *= gains[i];
                else output[1][i] = output[0][i];
            }
            offset += n;
        }
        if (clip->HasPitchOrSpeed() && cursor->next < length)
            st.clipReader = std::move(cursor);
        return frames;
    } AU_CATCH_ALL_RET(0)
}

int au_clip_stem_audio(int64_t track_id, int64_t clip_id, float* left, float* right, int frames) {
    return readClipAudio(track_id, clip_id, 0, left, right, frames, true, true);
}

int au_clip_stem_range(int64_t track_id, int64_t clip_id, int first, float* left, float* right, int frames) {
    return readClipAudio(track_id, clip_id, first, left, right, frames, false, true);
}

int au_clip_edit_range(int64_t track_id, int64_t clip_id, int first, float* left, float* right, int frames) {
    return readClipAudio(track_id, clip_id, first, left, right, frames, false, false);
}

// Generic ApplyPitchAndSpeed warms up the stretcher with hidden trim handles.
// The editor previews the visible clip. Mixing these two renders changes even
// unselected samples and can introduce a jump at either edge of an edit.
static bool applyStretchedEdit(WaveTrack& track, const std::shared_ptr<WaveClip>& clip, const AUClipEdit& edit) {
    const auto length = clip->GetPlayEndSample() - clip->GetPlayStartSample();
    if (length > std::numeric_limits<int>::max()) return false;
    const int frames = static_cast<int>(length.as_size_t());
    const auto channels = track.NChannels();
    auto rendered = WaveClip::NewShared(channels, track.GetSampleBlockFactory(), floatSample,
                                        track.GetRate(), GetProjectTempo(track));
    ClipReadCursor cursor(track, clip);
    constexpr int block = ClipReadCursor::block;
    std::vector<float> scratch(block * channels);
    for (int pos = 0; pos < frames; ) {
        const int count = std::min(block, frames - pos);
        const int from = std::max(edit.offset, pos);
        const int to = std::min(edit.offset + edit.frames, pos + count);
        // Advance through the changed part too if there is a tail to render.
        if ((pos < edit.offset || edit.offset + edit.frames < frames)
            && !cursor.read(scratch.data(), scratch.data() + block, count)) return false;
        constSamplePtr buffers[2]{};
        for (size_t ch = 0; ch < channels; ++ch) {
            auto* out = scratch.data() + ch * block;
            if (from < to) {
                const float* input = ch == 0 ? edit.left : edit.right;
                std::copy_n(input + (from - edit.offset), to - from, out + (from - pos));
            }
            buffers[ch] = reinterpret_cast<constSamplePtr>(out);
        }
        rendered->Append(buffers, floatSample, count, 1, floatSample);
        pos += count;
    }
    rendered->Flush();
    const double start = clip->GetPlayStartTime();
    rendered->SetPlayStartTime(start);
    rendered->SetEnvelope(std::make_unique<Envelope>(clip->GetEnvelope(), start, clip->GetPlayEndTime()));
    rendered->SetColorIndex(clip->GetColorIndex());
    if (rendered->GetPlayStartSample() != clip->GetPlayStartSample()
        || rendered->GetPlayEndSample() != clip->GetPlayEndSample()) return false;
    track.RemoveInterval(clip);
    track.InsertInterval(rendered, false);
    rendered->SetName(clip->GetName());
    return true;
}

bool au_apply_clip_edits(const AUClipEdit* edits, int count, const char* title) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !edits || count < 1 || count > 16 || !title || !*title)
            return false;
        for (int i = 0; i < count; ++i) {
            const auto& edit = edits[i];
            auto* track = st.findWaveTrack(edit.track_id);
            auto clip = track ? st.findClip(track, edit.clip_id) : nullptr;
            if (!clip || clip->GetVersion() != edit.version || clip->NChannels() > 2
                || edit.frames <= 0 || edit.offset < 0
                || clip->GetPlayEndSample() - clip->GetPlayStartSample() - edit.offset < edit.frames)
                return false;
            for (int j = 0; j < i; ++j)
                if (edits[j].track_id == edit.track_id) return false;
            for (size_t ch = 0; ch < clip->NChannels(); ++ch) {
                const auto* data = ch == 0 ? edit.left : edit.right;
                if (!data || !std::all_of(data, data + edit.frames, [](float x){ return std::isfinite(x); }))
                    return false;
            }
        }
        stopStreamAndReset(st);
        auto& history = ProjectHistory::Get(*st.project);
        history.ModifyState(false);
        try {
            for (int i = 0; i < count; ++i) {
                const auto& edit = edits[i];
                auto* track = st.findWaveTrack(edit.track_id);
                auto clip = st.findClip(track, edit.clip_id);
                if (clip->HasPitchOrSpeed()) {
                    if (!applyStretchedEdit(*track, clip, edit)) {
                        history.RollbackState();
                        st.syncSelectionFromViewInfo();
                        return false;
                    }
                    continue;
                }
                // SetSamples preserves trims, cut lines, envelopes and mixer settings.
                for (size_t ch = 0; ch < clip->NChannels(); ++ch)
                    clip->SetSamples(ch, reinterpret_cast<constSamplePtr>(ch == 0 ? edit.left : edit.right),
                                     floatSample, edit.offset, edit.frames, floatSample);
            }
            st.pushUndo(title, title);
        } catch (...) {
            history.RollbackState();
            st.syncSelectionFromViewInfo();
            throw;
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

static bool addClipParts(int64_t track_id, int64_t clip_id, int64_t version, int offset,
                         const char* const* names, const int* channels,
                         const float* const* planes, int count, int frames, bool mute_source,
                         bool previously_soloed = false) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake) return false;
        auto* source = st.findWaveTrack(track_id);
        auto clip = source ? st.findClip(source, clip_id) : nullptr;
        if (!clip || !names || !planes || frames < 1 || offset < 0 || count < 2 || count > 12)
            return false;
        const auto length = clip->GetPlayEndSample() - clip->GetPlayStartSample();
        if (length - offset < frames || (channels && clip->GetVersion() != version)
            || ((!channels || mute_source) && (offset || length != frames))) return false;

        auto& factory = WaveTrackFactory::Get(*st.project);
        std::vector<std::shared_ptr<WaveTrack>> parts;
        for (int i = 0; i < count; ++i) {
            const int width = channels ? channels[i] : 2;
            if (!names[i] || !*names[i] || (width != 1 && width != 2)) return false;
            auto part = factory.Create(width, floatSample, source->GetRate());
            for (int ch = 0; ch < width; ++ch) {
                auto* data = planes[2*i + ch];
                if (!data || !std::all_of(data, data + frames, [](float x){ return std::isfinite(x); })) return false;
                part->Append(ch, reinterpret_cast<constSamplePtr>(data), floatSample, frames);
            }
            part->Flush();
            part->MoveTo(clip->GetPlayStartTime() + double(offset) / source->GetRate());
            part->SetName(utf8ToWx(names[i]));
            part->GetClip(0)->SetName(part->GetName());
            part->SetMute(!mute_source);
            part->SetSolo(mute_source && (source->GetSolo() || previously_soloed));
            part->SetVolume(source->GetVolume());
            part->SetPan(source->GetPan());
            parts.push_back(std::move(part));
        }
        auto& history = ProjectHistory::Get(*st.project);
        history.ModifyState(false);
        try {
            if (mute_source) {
                source->SetMute(true);
                source->SetSolo(false);
            }
            auto& list = TrackList::Get(*st.project);
            for (auto& part : parts) list.Add(part);
            st.pushUndo("Split clip into " + std::to_string(count) + " stems", "Split Stems");
        } catch (...) {
            history.RollbackState();
            st.syncSelectionFromViewInfo();
            throw;
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_add_stems(int64_t track_id, int64_t clip_id, const char* const* names,
                       const float* const* planes, int count, int frames, bool mute_source) {
    return au_clip_add_queued_stems(track_id, clip_id, names, planes, count, frames, mute_source, false);
}

bool au_clip_add_queued_stems(int64_t track_id, int64_t clip_id, const char* const* names,
                             const float* const* planes, int count, int frames, bool mute_source,
                             bool previously_soloed) {
    // Existing separators always process the entire clip and return stereo.
    return count <= 7 && addClipParts(track_id, clip_id, 0, 0, names, nullptr, planes, count, frames,
                                     mute_source, previously_soloed);
}

bool au_clip_add_stems_in_range(int64_t track_id, int64_t clip_id, int64_t version, int offset,
                                const char* const* names, const int* channels,
                                const float* const* planes, int count, int frames, bool mute_source) {
    return channels && addClipParts(track_id, clip_id, version, offset, names, channels, planes, count, frames, mute_source);
}

int64_t au_clip_duplicate(int64_t track_id, int64_t clip_id, double dest_time) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!wt || !clip || !std::isfinite(dest_time)) return -1;
        stopStreamAndReset(st);

        auto copy = WaveClip::NewSharedFrom(*clip, wt->GetSampleBlockFactory(), false, false);
        double desired = (dest_time >= 0.0) ? dest_time : clip->GetPlayEndTime();
        auto resolved = resolveNonOverlappingStart(wt, nullptr, desired, copy->GetPlayDuration());
        double target = resolved.value_or(wt->GetEndTime());
        copy->ShiftBy(target - copy->GetPlayStartTime());
        copy->SetName(clip->GetName() + wxT(" (Copy)"));
        wt->InsertInterval(copy, false);
        st.pushUndo("Duplicated Clip", "Duplicate Clip");
        return copy->GetId();
    } AU_CATCH_ALL_RET(-1)
}

bool au_clip_rename(int64_t track_id, int64_t clip_id, const char* name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip || !name) return false;
        const auto next = utf8ToWx(name);
        if (clip->GetName() == next) return true;
        clip->SetName(next);
        st.pushUndo("Renamed Clip", "Rename Clip");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_set_color(int64_t track_id, int64_t clip_id, int color_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto clip = st.findClip(st.findWaveTrack(track_id), clip_id);
        if (!clip) return false;
        const auto next = ((color_index % 10) + 10) % 10 + 1;
        if (clip->GetColorIndex() == next) return true;
        clip->SetColorIndex(next);
        st.pushUndo("Changed Clip Color", "Clip Color");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_set_stretch_ratio(int64_t track_id, int64_t clip_id, double ratio) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!wt || !clip || !std::isfinite(ratio) || ratio <= 0.05 || ratio > 20.0) return false;
        double current = clip->GetStretchRatio();
        if (std::abs(current - ratio) < 1e-12) return true;
        if (current > 0.0) {
            // Validate the real stretched trims before changing the clip.
            // Multiplying an already rounded duration can be off by frames.
            auto preview = WaveClip::NewSharedFrom(*clip, wt->GetSampleBlockFactory(), true, true);
            preview->StretchBy(ratio / current);
            if (preview->IsEmpty()) {
                st.setError("The stretched clip would be shorter than one sample");
                return false;
            }
            if (rangeOverlapsTrack(wt, clip.get(), preview->GetPlayStartTime(), preview->GetPlayEndTime())) {
                st.setError("Cannot stretch clip into an adjacent clip");
                return false;
            }
            stopStreamAndReset(st);
            clip->StretchBy(ratio / current);
            st.pushUndo("Time-Stretched Clip", "Time Stretch");
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_set_pitch_cents(int64_t track_id, int64_t clip_id, int cents) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip) return false;
        const auto next = std::clamp(cents, -1200, 1200);
        if (clip->GetCentShift() == next) return true;
        stopStreamAndReset(st);
        bool ok = clip->SetCentShift(next);
        if (ok) st.pushUndo("Pitch-Shifted Clip", "Pitch Shift");
        return ok;
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_set_gain_db(int64_t track_id, int64_t clip_id, float gain_db) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip || !std::isfinite(gain_db)) return false;
        const auto lin = std::clamp(static_cast<double>(dbToLinear(gain_db)), 1e-7, 4.0);
        auto& env = clip->GetEnvelope();
        if (env.GetNumberOfPoints() == 0) {
            if (env.GetDefaultValue() == lin) return true;
            stopStreamAndReset(st);
            // AUP3 stores envelope points, but omits the default (flat) value.
            env.InsertOrReplace(clip->GetPlayStartTime(), lin);
        } else {
            // Set the peak of the existing automation without erasing its shape.
            double peak = 1e-7;
            for (size_t i = 0; i < env.GetNumberOfPoints(); ++i)
                peak = std::max(peak, env[i].GetVal());
            if (std::abs(peak - lin) < 1e-12) return true;
            stopStreamAndReset(st);
            env.ScalePointValues(lin / peak);
        }
        st.pushUndo("Adjusted Clip Gain", "Clip Gain");
        return true;
    } AU_CATCH_ALL_RET(false)
}

static void clearEnvelopeRange(Envelope& env, double tStart, double tEnd) {
    const double off = env.GetOffset();
    for (int i = static_cast<int>(env.GetNumberOfPoints()) - 1; i >= 0; --i) {
        double ptT = env[static_cast<size_t>(i)].GetT() + off;
        if (ptT >= tStart - 1e-5 && ptT <= tEnd + 1e-5) {
            env.Delete(i);
        }
    }
}

static bool applyClipFade(int64_t trackId, int64_t clipId, double duration, int curve, bool fadeIn) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    auto* wt = st.findWaveTrack(trackId);
    auto clip = st.findClip(wt, clipId);
    if (!clip || !std::isfinite(duration) || duration <= 0 || curve < 0 || curve > 2)
        return false;
    stopStreamAndReset(st);

    const double start = clip->GetPlayStartTime();
    const double end = clip->GetPlayEndTime();
    const double length = std::min(duration, end - start);
    if (length <= 0) return false;
    const double a = fadeIn ? start : end - length;
    const double b = fadeIn ? start + length : end;
    auto& env = clip->GetEnvelope();
    const double level = env.GetValue(fadeIn ? b : a);
    clearEnvelopeRange(env, a, b);

    // WaveClip envelopes interpolate in dB. Space the control points more
    // tightly near silence to approximate the requested linear-amplitude curve.
    const int steps = static_cast<int>(std::clamp(std::round(length * wt->GetRate()), 1.0, 32.0));
    for (int i = 0; i <= steps; ++i) {
        const double x = static_cast<double>(fadeIn ? i : steps - i) / steps;
        const double u = x * x;
        const double gain = curve == 1 ? 0.5 * (1.0 - std::cos(M_PI * u))
                          : curve == 2 ? std::sin(0.5 * M_PI * u) : u;
        const double t = fadeIn ? a + u * length : b - u * length;
        env.InsertOrReplace(t, std::max(1e-7, level * gain));
    }
    st.pushUndo(fadeIn ? "Applied Clip Fade In" : "Applied Clip Fade Out", fadeIn ? "Fade In" : "Fade Out");
    return true;
}

bool au_clip_apply_fade_in(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type) {
    try {
        return applyClipFade(track_id, clip_id, duration_sec, curve_type, true);
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_apply_fade_out(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type) {
    try {
        return applyClipFade(track_id, clip_id, duration_sec, curve_type, false);
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_crossfade(int64_t track_id, double t0, double t1, bool equal_power) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
        stopStreamAndReset(st);

        // Collect clips intersecting [t0, t1] sorted by start time
        std::vector<std::shared_ptr<WaveClip>> clips;
        for (auto c : wt->Intervals()) {
            if (c && c->IntersectsPlayRegion(t0, t1)) clips.push_back(c);
        }
        std::sort(clips.begin(), clips.end(), [](const auto& a, const auto& b) {
            return a->GetPlayStartTime() < b->GetPlayStartTime();
        });

        if (clips.size() != 2) {
            st.setError("Select a region spanning exactly two adjacent clips to crossfade");
            return false;
        }

        auto& clipA = clips[0];
        auto& clipB = clips[1];
        const double rate = wt->GetRate();
        const size_t nCh = wt->NChannels();
        const auto begin = wt->TimeToLongSamples(std::max(t0, clipA->GetPlayStartTime()));
        const auto end = wt->TimeToLongSamples(std::min(t1, clipB->GetPlayEndTime()));
        if (end - begin < 2) return false;
        t0 = begin.as_double() / rate;
        t1 = end.as_double() / rate;

        // Render a copy of each full source, including handles hidden by
        // non-destructive trims. StretchingSequence reads the play region.
        const auto untrim = [&](const WaveClip& clip) {
            auto copy = WaveClip::NewSharedFrom(clip, wt->GetSampleBlockFactory(), false, true);
            copy->SetTrimLeft(0);
            copy->SetTrimRight(0);
            return copy;
        };
        const auto sourceA = untrim(*clipA);
        const auto sourceB = untrim(*clipB);
        auto seqA = StretchingSequence::Create(*wt, {sourceA});
        auto seqB = StretchingSequence::Create(*wt, {sourceB});
        if (!seqA || !seqB) return false;

        const double aSeqEnd = std::min(t1, clipA->GetSequenceEndTime());
        const double bSeqStart = std::max(t0, clipB->GetSequenceStartTime());
        const bool hasHandleOverlap = (aSeqEnd > bSeqStart + 2.0 / rate);
        const double aFadeEnd = hasHandleOverlap ? aSeqEnd : std::clamp(clipA->GetPlayEndTime(), t0 + 1.0 / rate, t1);
        const double bFadeStart = hasHandleOverlap ? bSeqStart : std::clamp(clipB->GetPlayStartTime(), t0, t1 - 1.0 / rate);
        const double aFadeStart = hasHandleOverlap ? bSeqStart : t0;
        const double bFadeEnd = hasHandleOverlap ? aSeqEnd : t1;

        // Bound scratch memory independently of selection duration.
        constexpr size_t block = 16384;
        std::vector<float> bufA(block * nCh), bufB(block * nCh);
        float* a[] = {bufA.data(), bufA.data() + block};
        float* b[] = {bufB.data(), bufB.data() + block};
        std::vector<double> envA(block), envB(block);
        auto xfTrack = WaveTrackFactory::Get(*st.project).Create(nCh, floatSample, rate);
        for (auto pos = begin; pos < end;) {
            const auto n = limitSampleBufferSize(block, end - pos);
            if (!seqA->GetFloats(a, pos, n, false) || !seqB->GetFloats(b, pos, n, false)) return false;
            const double time = pos.as_double() / rate;
            sourceA->GetEnvelope().GetValues(envA.data(), static_cast<int>(n), time, 1.0 / rate);
            sourceB->GetEnvelope().GetValues(envB.data(), static_cast<int>(n), time, 1.0 / rate);
            for (size_t i = 0; i < n; ++i) {
                const double t = time + i / rate;
                const auto uA = std::clamp((t - aFadeStart) / (aFadeEnd - aFadeStart), 0.0, 1.0);
                const auto uB = std::clamp((t - bFadeStart) / (bFadeEnd - bFadeStart), 0.0, 1.0);
                const auto gainA = envA[i] * (equal_power ? std::cos(0.5 * M_PI * uA) : 1.0 - uA);
                const auto gainB = envB[i] * (equal_power ? std::sin(0.5 * M_PI * uB) : uB);
                for (size_t ch = 0; ch < nCh; ++ch)
                    a[ch][i] = static_cast<float>(a[ch][i] * gainA + b[ch][i] * gainB);
            }
            for (size_t ch = 0; ch < nCh; ++ch)
                xfTrack->Append(ch, reinterpret_cast<constSamplePtr>(a[ch]), floatSample, n);
            pos += static_cast<long long>(n);
        }
        xfTrack->Flush();
        xfTrack->MoveTo(t0);
        auto rendered = xfTrack->GetClip(0);
        if (!rendered) return false;
        rendered->SetName(wxT("Crossfade"));
        auto& history = ProjectHistory::Get(*st.project);
        history.ModifyState(false);
        try {
            // Keep the rendered region separate so the neighboring clips'
            // envelopes, pitch and speed are not applied to it a second time.
            wt->SplitDelete(t0, t1);
            wt->InsertInterval(rendered, true);
            st.collapseSelectionAt(t0);
            st.pushUndo("Crossfaded Clips", "Crossfade");
        } catch (...) {
            history.RollbackState();
            st.syncSelectionFromViewInfo();
            throw;
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Range Editing, Selection & Clipboard
// ============================================================================

bool au_selection_set(double t0, double t1, double f0, double f1) {
    try {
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
    } AU_CATCH_ALL_RET(false)
}

static std::vector<WaveTrack*> selectedWaveTracks(EngineState& st) {
    std::vector<WaveTrack*> out;
    if (!st.project) return out;
    auto& list = TrackList::Get(*st.project);
    for (WaveTrack* wt : list.Selected<WaveTrack>()) out.push_back(wt);
    return out;
}

static std::vector<WaveTrack*> rangeEditTargets(EngineState& st, double t0, double t1, bool stopTransport = true) {
    // Reject an empty selection before interrupting playback or a take.
    // Finishing a take can remove an empty track, so only keep pointers
    // obtained after the transport has stopped.
    const auto selected = TrackList::Get(*st.project).Selected<WaveTrack>();
    if (!selected.empty()) {
        for (const auto* track : selected) {
            if (track->TimeToLongSamples(t1) <= track->TimeToLongSamples(t0)) {
                st.setError("Select at least one sample on each selected track.");
                return {};
            }
        }
        if (stopTransport) stopStreamAndReset(st);
        auto targets = selectedWaveTracks(st);
        if (!targets.empty()) return targets;
    }
    st.setError("Select an audio track before editing the time range.");
    return {};
}

static std::shared_ptr<WaveTrack> adaptTrackChannels(const WaveTrack& src, size_t targetCh) {
    // Convert each clip separately. Flattening start..end into one buffer
    // shifts leading silence, drops automation and turns gaps into audio.
    auto copy = std::static_pointer_cast<WaveTrack>(src.Duplicate());
    if (targetCh == 2) return copy->MonoToStereo();
    if (!copy->MixDownToMono([](double) {}, [] { return false; }))
        throw std::runtime_error("Could not mix clipboard channels");
    return copy;
}

static bool copyOrCut(EngineState& st, double t0, double t1, bool cut, bool split) {
    if (!st.project || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
    auto targets = rangeEditTargets(st, t0, t1, cut);
    if (targets.empty()) return false;
    auto& history = ProjectHistory::Get(*st.project);
    if (cut) history.ModifyState(false);
    std::vector<Track::Holder> copied;
    try {
        for (auto* wt : targets) {
            auto part = !cut ? wt->Copy(t0, t1, true)
                             : (split ? wt->SplitCut(t0, t1) : wt->Cut(t0, t1, true));
            if (!part) throw std::runtime_error("Could not copy track");
            copied.push_back(std::move(part));
        }
        if (cut) {
            st.collapseSelectionAt(t0);
            st.pushUndo(split ? "Split Cut Audio" : "Cut Audio", split ? "Split Cut" : "Cut");
        }
    } catch (...) {
        if (cut) {
            history.RollbackState();
            st.syncSelectionFromViewInfo();
        }
        throw;
    }
    st.clearClipboard();
    st.clipboardTracks = std::move(copied);
    return true;
}

bool au_edit_copy(double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return copyOrCut(st, t0, t1, false, false);
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_cut(double t0, double t1, bool split_cut) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return copyOrCut(st, t0, t1, true, split_cut);
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_paste_replacing(double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.clipboardTracks.empty() || !std::isfinite(t0) || !std::isfinite(t1)) return false;
        stopStreamAndReset(st);
        const auto pasteStart = std::max(0.0, std::min(t0, t1));
        const auto pasteEnd = std::max(pasteStart, std::max(t0, t1));
        auto targets = selectedWaveTracks(st);
        auto& history = ProjectHistory::Get(*st.project);
        history.ModifyState(false);
        const auto color = st.nextColorIndex;
        try {
            // One source can fill several targets. Never silently drop
            // additional source tracks when there are fewer destinations.
            auto& factory = WaveTrackFactory::Get(*st.project);
            const auto rate = ProjectRate::Get(*st.project).GetRate();
            const auto sources = st.clipboardTracks.size();
            const auto count = sources == 1 ? std::max<size_t>(1, targets.size()) : sources;
            double nextCursor = pasteStart;
            for (size_t i = 0; i < count; ++i) {
                const auto& source = static_cast<const WaveTrack&>(*st.clipboardTracks[sources == 1 ? 0 : i]);
                if (i >= targets.size()) {
                    auto added = factory.Create(source.NChannels(), floatSample, rate);
                    added->SetName(source.GetName().empty() ? wxString("Pasted Audio") : source.GetName());
                    TrackList::Get(*st.project).Add(added);
                    setTrackColor(*added, (st.nextColorIndex++) % 10);
                    added->SetSelected(true);
                    targets.push_back(added.get());
                }
                auto& target = *targets[i];
                const auto adapted = source.NChannels() != target.NChannels()
                    ? adaptTrackChannels(source, target.NChannels()) : nullptr;
                // ClearAndPaste is an effect operation with immovable clips.
                // An editor paste must make room for the full copied duration,
                // including gaps and every clip after the insertion point.
                if (pasteEnd > pasteStart) target.Clear(pasteStart, pasteEnd, true);
                const auto end = target.PasteWaveTrack(pasteStart, adapted ? *adapted : source, true);
                if (end <= target.SnapToSample(pasteStart))
                    throw std::runtime_error("The copied range is shorter than one sample at the destination rate");
                // A single playhead follows the first target's grid. Adding
                // the unsnapped selection length drifts on every repeat.
                if (i == 0) nextCursor = end;
            }
            st.collapseSelectionAt(nextCursor);
            st.pushUndo("Pasted Audio", "Paste");
        } catch (...) {
            history.RollbackState();
            st.nextColorIndex = color;
            st.syncSelectionFromViewInfo();
            throw;
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_paste(double t0) {
    return au_edit_paste_replacing(t0, t0);
}

template<typename Edit>
static bool applyRangeEdit(EngineState& st, double t0, double t1, Edit edit) {
    const auto targets = rangeEditTargets(st, t0, t1);
    if (targets.empty()) return false;
    return applyTrackEdit(st, [&] { edit(targets); });
}

bool au_edit_delete(double t0, double t1, bool ripple) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
        return applyRangeEdit(st, t0, t1, [&](const auto& targets) {
            for (WaveTrack* wt : targets) {
                if (ripple) wt->Clear(t0, t1, true);
                else wt->SplitDelete(t0, t1);
            }
            st.collapseSelectionAt(t0);
            st.pushUndo(ripple ? "Ripple Deleted Selection" : "Split Deleted Selection", ripple ? "Delete" : "Split Delete");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_silence(double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
        return applyRangeEdit(st, t0, t1, [&](const auto& targets) {
            for (auto* wt : targets) wt->Silence(wt->SnapToSample(t0), wt->SnapToSample(t1), [](double) {});
            st.pushUndo("Silenced Selection", "Silence Audio");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_trim_to_selection(double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
        return applyRangeEdit(st, t0, t1, [&](const auto& targets) {
            for (auto* wt : targets) wt->Trim(wt->SnapToSample(t0), wt->SnapToSample(t1));
            st.collapseSelectionAt(t0);
            st.pushUndo("Trimmed Audio to Selection", "Trim");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_edit_insert_silence(double t0, double duration) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(duration) || t0 < 0 || duration <= 0) return false;
        return applyRangeEdit(st, 0, duration, [&](const auto& targets) {
            for (auto* wt : targets) {
                const auto start = wt->SnapToSample(t0);
                const auto len = wt->SnapToSample(duration);
                const auto clip = wt->GetIntervalAtTime(start);
                if (clip && clip->SplitsPlayRegion(start) && clip->HasPitchOrSpeed()) {
                    // Padding the raw source feeds the pause through the pitch
                    // shifter. Insert a silent timeline clip instead, keeping
                    // both sides editable and the following clips aligned.
                    auto pause = WaveTrackFactory::Get(*st.project).Create(
                        wt->NChannels(), wt->GetSampleFormat(), wt->GetRate());
                    pause->InsertSilence(0, len);
                    wt->PasteWaveTrack(start, *pause, true);
                } else {
                    wt->InsertSilence(start, len);
                }
            }
            const auto& first = *targets.front();
            st.collapseSelectionAt(first.SnapToSample(t0) + first.SnapToSample(duration));
            st.pushUndo("Inserted Silence", "Insert Silence");
        });
    } AU_CATCH_ALL_RET(false)
}

double au_edit_find_zero_crossing(int64_t track_id, double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(time_sec) || time_sec <= 0.0 || time_sec >= wt->GetEndTime())
            return time_sec;

        const auto rate = wt->GetRate();
        const auto radius = std::max<long long>(16, std::llround(rate * 0.01));
        const auto center = wt->TimeToLongSamples(time_sec);
        const auto start = std::max(sampleCount{0}, center - radius);
        const size_t window = (center + radius - start + 1).as_size_t();
        const auto offset = (center - start).as_double();

        auto seq = StretchingSequence::Create(*wt, wt->GetClipInterfaces());
        if (!seq) return time_sec;
        std::vector<float> buf(window), bufR(window);
        float* bufs[] = {buf.data(), bufR.data()};
        if (!seq->GetFloats(bufs, start, window, false)) return time_sec;

        double bestScore = std::numeric_limits<double>::max();
        double bestTime = time_sec;
        const bool stereo = wt->NChannels() == 2;
        for (size_t i = 0; i < window; ++i) {
            const auto crosses = [i](const auto& samples) {
                return samples[i] == 0 || (i && std::signbit(samples[i - 1]) != std::signbit(samples[i]));
            };
            if (!crosses(buf) && !(stereo && crosses(bufR))) continue;
            const double magnitude = std::max(std::abs(buf[i]), std::abs(bufR[i]));
            const double score = std::abs(static_cast<double>(i) - offset) + magnitude * 50.0;
            if (score < bestScore) {
                bestScore = score;
                bestTime = wt->LongSamplesToTime(start + static_cast<long long>(i));
            }
        }
        return bestTime;
    } AU_CATCH_ALL_RET(time_sec)
}

// ============================================================================
// Automation Envelopes (Real AU3 Clip Volume Envelopes)
// ============================================================================

bool au_envelope_set_point(int64_t track_id, int64_t clip_id, double time_sec, double linear_gain) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip || !std::isfinite(time_sec) || !std::isfinite(linear_gain)) return false;
        stopStreamAndReset(st);

        auto& env = clip->GetEnvelope();
        double clampedTime = std::clamp(time_sec, clip->GetPlayStartTime(), clip->GetPlayEndTime());
        double clampedGain = std::clamp(linear_gain, 0.0001, 4.0);
        env.InsertOrReplace(clampedTime, clampedGain);
        st.pushUndo("Edited Volume Automation", "Envelope");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_envelope_move_point(int64_t track_id, int64_t clip_id, int point_index, double new_time_sec, double new_linear_gain) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip || !std::isfinite(new_time_sec) || !std::isfinite(new_linear_gain)) return false;
        auto& env = clip->GetEnvelope();
        if (point_index < 0 || static_cast<size_t>(point_index) >= env.GetNumberOfPoints()) return false;
        // Drag in place so meeting another point never replaces it. Keep
        // one sample of separation unless the points are already closer.
        const auto offset = env.GetOffset();
        const auto current = env[point_index].GetT();
        const auto gap = 1.0 / wt->GetRate();
        auto lo = clip->GetPlayStartTime() - offset;
        auto hi = clip->GetPlayEndTime() - offset;
        if (point_index > 0) lo = std::max(lo, env[point_index - 1].GetT() + gap);
        if (static_cast<size_t>(point_index + 1) < env.GetNumberOfPoints())
            hi = std::min(hi, env[point_index + 1].GetT() - gap);
        const auto time = std::clamp(new_time_sec - offset, std::min(lo, current), std::max(hi, current));
        const auto gain = std::clamp(new_linear_gain, 0.0001, 4.0);
        if (time == current && gain == env[point_index].GetVal()) return true;
        stopStreamAndReset(st);
        env.SetDragPoint(point_index);
        env.MoveDragPoint(time, gain);
        env.ClearDragPoint();
        st.pushUndo("Moved Automation Point", "Move Envelope");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_envelope_remove_point(int64_t track_id, int64_t clip_id, int point_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip) return false;
        stopStreamAndReset(st);

        auto& env = clip->GetEnvelope();
        if (point_index < 0 || static_cast<size_t>(point_index) >= env.GetNumberOfPoints()) return false;
        env.Delete(point_index);
        st.pushUndo("Removed Automation Point", "Envelope");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_envelope_clear(int64_t track_id, int64_t clip_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        auto clip = st.findClip(wt, clip_id);
        if (!clip) return false;
        auto& env = clip->GetEnvelope();
        if (env.GetNumberOfPoints() == 0 && env.GetDefaultValue() == 1.0) return true;
        stopStreamAndReset(st);
        env.Flatten(1.0);
        st.pushUndo("Reset Clip Automation", "Reset Envelope");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_envelope_sample_curve(int64_t track_id, int64_t clip_id, double t0, double t1, float* out_values, int num_samples) {
    try {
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
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Labels / Markers (AU3 LabelTrack)
// ============================================================================

int64_t au_label_add(int64_t label_track_id, double t0, double t1, const char* title) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1)) return -1;

        LabelTrack* lt = st.findLabelTrack(label_track_id);
        if (!lt) {
            if (label_track_id != -1) {
                st.setError("Marker track no longer exists");
                return -1;
            }
            for (LabelTrack* cand : TrackList::Get(*st.project).Any<LabelTrack>()) { lt = cand; break; }
            if (!lt) lt = LabelTrack::Create(TrackList::Get(*st.project), wxT("Markers"));
        }
        SelectedRegion reg(std::min(t0, t1), std::max(t0, t1));
        int64_t id = lt->AddLabel(reg, utf8ToWx(title ? title : "Marker"));
        st.pushUndo("Added Marker", "Add Marker");
        return id;
    } AU_CATCH_ALL_RET(-1)
}

bool au_label_update(int64_t label_track_id, int64_t label_id, double t0, double t1, const char* title) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        LabelTrack* lt = st.findLabelTrack(label_track_id);
        if (!lt || !std::isfinite(t0) || !std::isfinite(t1)) return false;
        int idx = lt->GetLabelIndex(label_id);
        if (idx < 0) return false;
        const auto* existing = lt->GetLabel(idx);
        if (!existing) return false;
        LabelStruct updated = *existing;
        updated.selectedRegion.setTimes(std::min(t0, t1), std::max(t0, t1));
        if (title) updated.title = utf8ToWx(title);
        if (updated.getT0() == existing->getT0() && updated.getT1() == existing->getT1()
            && updated.title == existing->title) return true;
        lt->SetLabel(static_cast<size_t>(idx), updated);
        lt->SortLabels();
        st.pushUndo("Updated Marker", "Edit Marker");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_label_delete(int64_t label_track_id, int64_t label_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        LabelTrack* lt = st.findLabelTrack(label_track_id);
        if (!lt || lt->GetLabelIndex(label_id) < 0) {
            st.setError("Marker no longer exists");
            return false;
        }
        lt->DeleteLabelById(label_id);
        st.pushUndo("Deleted Marker", "Delete Marker");
        return true;
    } AU_CATCH_ALL_RET(false)
}
