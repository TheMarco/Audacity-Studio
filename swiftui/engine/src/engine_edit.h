#pragma once
#include "engine_internal.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-wave-track/WaveTrack.h"
#include <map>

namespace au_studio {
// Group identifiers span all lanes. A copied lane needs its own groups.
void remapCopiedGroups(TrackList& tracks, WaveTrack& copy);

// Source offsets change when a clip is rendered or several clips become
// one. Save only the affected spans, since split siblings can share a key.
class CueRebinding {
    struct Span { int64_t track; double start, end; };
    std::map<wxString, std::vector<Span>> spans;
public:
    void remember(const WaveTrack& track, const WaveClip& clip);
    void apply(EngineState& st, WaveClip* joined = nullptr) const;
};

// AU3 can write a prefix of a multi-clip, multi-channel or multi-track edit
// before a later block fails. Restore the whole edit, including the selection.
template<typename Edit>
inline bool applyTrackEdit(EngineState& st, Edit edit) {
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

inline bool requireMovable(EngineState& st, const WaveClip& clip) {
    if (!clip.IsTimeLocked()) return true;
    st.setError("Unlock “" + wxToUtf8(clip.GetName()) + "” in Clip Settings before changing its timing.");
    return false;
}

// A destructive splice changes source offsets, including cues on the right
// side of the cut. Isolate the removed piece so surviving halves retain the
// original source coordinates used by followCues.
inline void protectCueOffsets(WaveTrack& lane, double start, double end) {
    bool anchored = false;
    for (const auto& clip : lane.Intervals()) {
        if (!clip->CueSource().empty() && clip->GetPlayStartTime() < end && clip->GetPlayEndTime() > start) {
            anchored = true;
            break;
        }
    }
    if (anchored) lane.Split(start, end);
}

inline bool canClear(EngineState& st, const WaveTrack& track, double start, double end, bool ripple) {
    for (const auto& clip : track.Intervals()) {
        if (clip->GetPlayEndTime() > start && (ripple || clip->GetPlayStartTime() < end)
            && !requireMovable(st, *clip)) return false;
    }
    return true;
}

} // namespace au_studio
