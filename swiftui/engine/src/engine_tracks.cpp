#include "engine_internal.h"
#include "engine_edit.h"
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QUuid>

#include "au3-audio-io/AudioIO.h"
#include "au3-effects/MixAndRender.h"
#include "au3-import-export/ExportUtils.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/Envelope.h"
#include "au3-mixer/Mix.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-project-history/UndoManager.h"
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

static bool canRemoveTrack(EngineState& st, const Track& track) {
    if (const auto* wave = dynamic_cast<const WaveTrack*>(&track)) {
        for (const auto& clip : wave->Intervals()) {
            if (!requireMovable(st, *clip)) return false;
        }
    }
    return true;
}

bool au_track_delete(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Track* t = st.findTrack(track_id);
        if (!t || !canRemoveTrack(st, *t)) return false;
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
        if (auto* wave = dynamic_cast<WaveTrack*>(cloned.get())) {
            RealtimeEffectList::Get(*wave).CloneStates();
            wave->SetStudioVoiceKey({});
            remapCopiedGroups(TrackList::Get(*st.project), *wave);
            for (auto c : wave->Intervals()) c->SetCueSource({});
        }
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

struct AUFreezeJob {
    std::shared_ptr<AudacityProject> owner;
    std::shared_ptr<WaveTrack> source;
    std::unique_ptr<Mixer> mixer;
    std::shared_ptr<WaveClip> wet;
    int64_t track, total, done=0;
    double rate, tail, atEnd=0;
    bool hasDecay=false;
    size_t count;
    unsigned int history;
    bool finished=false;
};

AUFreezeJob* au_freeze_begin(int64_t id, double tail) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* t=st.findWaveTrack(id);
        if (!t || st.recordingTake || t->StudioRender() || !std::isfinite(tail) || tail<0 || tail>120) return nullptr;
        stopStreamAndReset(st);
        const double start=t->GetStartTime(), end=t->GetEndTime(), rate=t->GetRate();
        if (end<=start || end+tail>86400 || t->NChannels()>2) {
            st.setError("Choose a nonempty mono or stereo track and a shorter tail.");
            return nullptr;
        }
        // Use the same latency-compensating stages as export, without master
        // processing or the fader. Feed actual silence so effects can decay.
        auto source=std::static_pointer_cast<WaveTrack>(t->Duplicate(Track::DuplicateOptions{}.Backup()));
        const auto count=t->NChannels();
        const auto finish=t->SnapToSample(end+tail);
        if (finish>end) {
            auto silence=WaveClip::NewShared(count,t->GetSampleBlockFactory(),floatSample,rate);
            silence->SetSequenceStartTime(end);
            silence->AppendSilence(finish-end,1.);
            source->InsertInterval(silence,false);
        }
        Mixer::Inputs inputs;
        inputs.emplace_back(StretchingSequence::Create(*source,source->GetClipInterfaces()),GetEffectStages(*t));
        auto mixer=std::make_unique<Mixer>(std::move(inputs),std::nullopt,true,Mixer::WarpOptions{st.project.get()},
                    start,finish,count,16384,false,rate,floatSample,true,nullptr,Mixer::ApplyVolume::Discard);
        auto wet=WaveClip::NewShared(count,t->GetSampleBlockFactory(),floatSample,rate);
        wet->SetSequenceStartTime(start);
        const auto total=std::llround((finish-start)*rate);
        auto job=std::make_unique<AUFreezeJob>();
        job->owner=st.project;
        job->source=std::move(source);
        job->mixer=std::move(mixer);
        job->wet=std::move(wet);
        job->track=id;
        job->total=total;
        job->rate=rate;
        job->tail=tail;
        job->count=count;
        job->history=UndoManager::Get(*st.project).GetCurrentState();
        return job.release();
    } AU_CATCH_ALL_RET(nullptr)
}

double au_freeze_step(AUFreezeJob* job) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!job || job->finished) return -1.;
        auto* t=st.findWaveTrack(job->track);
        if (!t || st.project!=job->owner || st.recordingTake ||
            job->history!=UndoManager::Get(*st.project).GetCurrentState()) {
            st.setError("The project changed. Try freezing this track again.");
            return -1.;
        }
        auto& [owner,source,mixer,wet,track,total,done,rate,tail,atEnd,hasDecay,count,history,finished]=*job;
        for (int i=0;i<4 && done<total;++i) {
            const auto n=mixer->Process(static_cast<size_t>(std::min<int64_t>(16384,total-done)));
            if (!n) throw std::runtime_error("The track render ended early.");
            constSamplePtr data[2]={};
            for (size_t ch=0;ch<count;++ch) {
                data[ch]=mixer->GetBuffer(ch);
                const auto* p=reinterpret_cast<const float*>(data[ch]);
                for (size_t i=0;i<n;++i) {
                    if (!std::isfinite(p[i])) throw std::runtime_error("An effect produced invalid audio.");
                    if (tail>0 && done+int64_t(i)>=total-std::llround(tail*rate)) {
                        hasDecay |= std::abs(p[i])>1.e-6f;
                        if (done+int64_t(i)>total-rate*.01) atEnd=std::max(atEnd,std::abs(double(p[i])));
                    }
                }
            }
            wet->Append(data,floatSample,n,1,floatSample);
            done+=n;
        }
        if (done<total) return static_cast<double>(done)/total;
        wet->Flush();
        if (done!=total || wet->GetVisibleSampleCount().as_long_long()!=total) {
            st.setError("Freeze was incomplete. The original track is intact.");
            return -1.;
        }
        if (atEnd>.001) {
            st.setError("The effect is still audible at the end. Increase the tail and freeze again.");
            return -1.;
        }
        finished=true;
        return applyTrackEdit(st,[&] {
            // Retain the audible decay when returning to live playback,
            // without extending dry clips by the default silent padding.
            t->SetStudioTail(hasDecay ? tail : 0.);
            t->SetStudioRender(wet);
            st.pushUndo("Froze Track","Freeze");
        }) ? 1. : -1.;
    } AU_CATCH_ALL_RET(-1.)
}

void au_freeze_dispose(AUFreezeJob* job) {
    delete job;
}

bool au_track_set_tail(int64_t id, double seconds) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* t=st.findWaveTrack(id);
        if (!t || st.recordingTake || t->StudioRender() || !std::isfinite(seconds) ||
            seconds<0 || seconds>120 || (seconds>0 && t->GetEndTime()+seconds>86400)) {
            st.setError("Choose an unfrozen track and 0 to 120 seconds within the session.");
            return false;
        }
        if (t->StudioTail()==seconds) return true;
        stopStreamAndReset(st);
        return applyTrackEdit(st,[&] {
            t->SetStudioTail(seconds);
            st.pushUndo("Set Effect Tail","Effect Tail");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_track_freeze(int64_t id, double tail) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* t=st.findWaveTrack(id);
        if (!t || st.recordingTake || !std::isfinite(tail) || tail>120) return false;
        if ((tail<0)==!t->StudioRender()) return true;
        if (tail<0) {
            stopStreamAndReset(st);
            return applyTrackEdit(st,[&] {
                t->SetStudioRender({});
                st.pushUndo("Unfroze Track","Unfreeze");
            });
        }
        std::unique_ptr<AUFreezeJob> job{au_freeze_begin(id,tail)};
        if (!job) return false;
        double result;
        do { result=au_freeze_step(job.get()); } while (result>=0 && result<1.);
        return result==1.;
    } AU_CATCH_ALL_RET(false)
}

char* au_track_duck_points_json(int64_t track) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* wt = st.findWaveTrack(track);
        if (!wt) return nullptr;
        QJsonArray points;
        for (const auto& [time, value] : wt->GetDuck().points)
            points.append(QJsonArray{time, value});
        return dupCString(QJsonDocument(points).toJson(QJsonDocument::Compact).toStdString());
    } AU_CATCH_ALL_RET(nullptr)
}

bool au_track_duck(int64_t track, const AUGainPoint* points, int count, const char* settings, double from, double until) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* wt = st.findWaveTrack(track);
        if (!wt || count < 0 || count > 100000 || (count && !points) || !settings ||
            !std::isfinite(from) || !std::isfinite(until) || from < 0 || until < from) return false;
        WaveTrack::GainLane lane;
        if (count) lane.settings = utf8ToWx(settings);
        for (int i = 0; i < count; ++i) {
            const auto [x,y] = points[i];
            if (!std::isfinite(x) || !std::isfinite(y) || x < 0 || x > 86400 || y < 0 || y > 1 ||
                (i && x <= points[i-1].time)) {
                st.setError("Review duck times and levels. Dips must be in order.");
                return false;
            }
            lane.points.emplace_back(x,y);
        }
        if (until > from) return previewTrackChanges(from, until, [&](int64_t id, WaveTrack& target) {
            if (id == track) target.SetDuck(lane);
        });
        // Resolve the scan's temporary track IDs once, on Apply. Auditions
        // and rejected scans must leave the contributing tracks untouched.
        std::vector<std::pair<WaveTrack*,wxString>> assigned;
        auto description = QJsonDocument::fromJson(settings).object();
        if (count && description.contains("sourceIds")) {
            const auto sources = description.take("sourceIds").toArray();
            QJsonArray keys;
            for (const auto& value : sources) {
                auto* voice = st.findWaveTrack(value.toInteger(-1));
                if (!voice || voice == wt) {
                    st.setError("A speech track changed. Choose the tracks and find dips again.");
                    return false;
                }
                auto key = voice->StudioVoiceKey();
                if (key.empty()) {
                    key = QUuid::createUuid().toString(QUuid::WithoutBraces).toStdWString();
                    assigned.emplace_back(voice, key);
                }
                keys.append(QString::fromStdString(wxToUtf8(key)));
            }
            if (keys.empty()) return false;
            description["voiceKeys"] = keys;
            lane.settings = utf8ToWx(QJsonDocument(description).toJson(QJsonDocument::Compact).toStdString());
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            for (auto& [voice, key] : assigned) voice->SetStudioVoiceKey(std::move(key));
            wt->SetDuck(std::move(lane));
            st.pushUndo(count ? "Ducked Music" : "Removed Ducking", "Music Ducking");
        });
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
        wt->SyncStudioFader();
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
        wt->SyncStudioFader();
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
        wt->SyncStudioFader();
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
        wt->SyncStudioFader();
        st.pushUndo("Changed Track Solo", "Solo");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_track_set_solos(const int64_t* track_ids, int count) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || count < 0 || (count && !track_ids)) return false;
        auto& list = TrackList::Get(*st.project);
        std::vector<WaveTrack*> desired;
        for (int i = 0; i < count; ++i) {
            auto* t = st.findWaveTrack(track_ids[i]);
            if (!t) return false;
            desired.push_back(t);
        }
        bool changed = false;
        for (auto* t : list.Any<WaveTrack>()) {
            const bool solo = std::find(desired.begin(), desired.end(), t) != desired.end();
            if (t->GetSolo() == solo) continue;
            t->SetSolo(solo);
            t->SyncStudioFader();
            changed = true;
        }
        if (changed) st.pushUndo(count ? "Set Solo Tracks" : "Clear All Solos", "Solo");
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
    return au_track_pair_stereo(left_track_id, right_track_id, false) >= 0;
}

int64_t au_track_pair_stereo(int64_t left_track_id, int64_t right_track_id, bool keep_originals) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* left = st.findWaveTrack(left_track_id);
        WaveTrack* right = st.findWaveTrack(right_track_id);
        if (!left || !right || left == right || left->NChannels() != 1 || right->NChannels() != 1) return -1;
        if (!keep_originals && (!canRemoveTrack(st, *left) || !canRemoveTrack(st, *right))) return -1;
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
            return -1;
        }
        stereo->SetSelected(left->GetSelected() || right->GetSelected());
        stereo->SetMute(left->GetMute() && right->GetMute());
        stereo->SetSolo(left->GetSolo() || right->GetSolo());
        list.Insert(left, stereo, true);
        if (keep_originals) {
            for (auto* channel : {left, right}) {
                channel->SetMute(true);
                channel->SetSolo(false);
                channel->SetSelected(false);
            }
        } else {
            list.Remove(*left);
            list.Remove(*right);
        }
        st.pushUndo("Combined Tracks to Stereo", "Make Stereo");
        return static_cast<int64_t>(stereo->GetId());
    } AU_CATCH_ALL_RET(-1)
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
                if (replace_originals && !canRemoveTrack(st, *track)) return -1;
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

bool au_preview_clip_position(int64_t track, int64_t clip, double position, double from, double until,
                              int64_t reference_track, int64_t reference_clip) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto target = st.findClip(st.findWaveTrack(track), clip);
        auto reference = st.findClip(st.findWaveTrack(reference_track), reference_clip);
        if (!target || !reference || reference_track == track || !std::isfinite(position) || position < 0 ||
            !std::isfinite(from) || from < 0 || !std::isfinite(until) || until <= from ||
            !requireMovable(st, *target)) return false;
        return previewTrackChanges(from, until, [&](int64_t trackId, WaveTrack& t) {
            const bool heard = trackId == track || trackId == reference_track;
            t.SetSolo(false);
            t.SetMute(!heard);
            if (!heard) return;
            // The backup has new clip IDs. Locate the two selected clips
            // by their original timeline starts before shifting either one.
            const auto original = trackId == track ? target : reference;
            t.SetStudioRender({});
            bool found = false;
            for (const auto& part : t.Intervals()) {
                const bool selected = part->GetPlayStartTime() == original->GetPlayStartTime();
                part->SetClipMuted(!selected);
                if (!selected) continue;
                found = true;
                if (trackId == track) part->ShiftBy(position-part->GetPlayStartTime());
            }
            if (!found) throw std::runtime_error("Could not match the preview clip.");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_move(int64_t track_id, int64_t clip_id, double new_play_start, int64_t dest_track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* srcTrack = st.findWaveTrack(track_id);
        auto clip = st.findClip(srcTrack, clip_id);
        if (!srcTrack || !clip || !std::isfinite(new_play_start)) return false;
        if (!requireMovable(st, *clip)) return false;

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
        if (!requireMovable(st, *clip)) return false;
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
        if (!requireMovable(st, *clip)) return false;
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
        if (!requireMovable(st, *clip)) return false;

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

static bool canSplit(EngineState& st, const WaveTrack& lane, double time) {
    for (const auto& clip : lane.Intervals())
        if (clip->SplitsPlayRegion(lane.SnapToSample(time)) && !requireMovable(st, *clip)) return false;
    return true;
}

bool au_clip_split_at(int64_t track_id, double time_sec) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(time_sec) || !canSplit(st, *wt, time_sec)) return false;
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
        for (const auto* wt : TrackList::Get(*st.project).Any<WaveTrack>())
            if (!canSplit(st, *wt, time_sec)) return false;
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
        if (!wt || !std::isfinite(t0) || !std::isfinite(t1)) return false;
        if (t1 <= t0) {
            t0 = wt->GetStartTime();
            t1 = wt->GetEndTime();
        }
        if (t1 <= t0) return false;
        CueRebinding cues;
        const WaveClip* first = nullptr;
        for (const auto& c : wt->Intervals()) {
            if (!c->IntersectsPlayRegion(t0, t1)) continue;
            if (!requireMovable(st, *c)) return false;
            cues.remember(*wt, *c);
            if (!first) first = c.get();
            if (c->GetStudioRack() != first->GetStudioRack() || c->IsClipMuted() != first->IsClipMuted() ||
                c->GetColorIndex() != first->GetColorIndex() || c->GetGroupId() != first->GetGroupId() ||
                c->IsLoopCell()) {
                st.setError("Match the clips’ mute, effects and color settings, ungroup them and convert loops before joining.");
                return false;
            }
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            const int before = wt->GetNumClips();
            const double sample = first ? first->GetPlayStartTime() : t0;
            wt->Join(t0, t1, [](double) {}, true);
            if (wt->GetNumClips() != before) {
                const auto joined = wt->GetIntervalAtTime(sample);
                if (!joined) throw std::runtime_error("Could not locate the joined clip.");
                cues.apply(st, joined.get());
                st.pushUndo("Joined Clips", "Join Clips");
            }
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
        if (!canClear(st, *wt, t0, t1, ripple)) return false;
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
        if (!st.project || st.recordingTake || !edits || count < 1 || count > 512 || !title || !*title)
            return false;
        for (int i = 0; i < count; ++i) {
            const auto& edit = edits[i];
            auto* track = st.findWaveTrack(edit.track_id);
            auto clip = track ? st.findClip(track, edit.clip_id) : nullptr;
            if (!clip || clip->GetVersion() != edit.version || clip->NChannels() > 2
                || edit.frames <= 0 || edit.offset < 0
                || clip->GetPlayEndSample() - clip->GetPlayStartSample() - edit.offset < edit.frames)
                return false;
            for (int j = 0; j < i; ++j) {
                if (edits[j].track_id != edit.track_id || edits[j].clip_id != edit.clip_id) continue;
                // A stretched edit replaces the underlying interval. Submit
                // one contiguous region in that case, even for sparse repairs.
                if (clip->HasPitchOrSpeed() ||
                    (edits[j].offset < int64_t(edit.offset) + edit.frames &&
                     edit.offset < int64_t(edits[j].offset) + edits[j].frames)) return false;
            }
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
        copy->SetCueSource({});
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

bool au_clip_set_flags(int64_t track_id, int64_t clip_id, bool muted, bool time_locked) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto clip = st.findClip(st.findWaveTrack(track_id), clip_id);
        if (!clip) return false;
        if (clip->IsClipMuted() == muted && clip->IsTimeLocked() == time_locked) return true;
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            clip->SetClipMuted(muted);
            clip->SetTimeLocked(time_locked);
            st.pushUndo("Changed Clip Mute or Time Lock", "Clip Settings");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_clip_set_color(int64_t track_id, int64_t clip_id, int color_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto clip = st.findClip(st.findWaveTrack(track_id), clip_id);
        if (!clip) return false;
        const auto next = color_index == -1 ? 0 : ((color_index % 10) + 10) % 10 + 1;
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
        if (!requireMovable(st, *clip)) return false;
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
    return au_transition(track_id, -1, -1, -1, t0, t1, equal_power, equal_power, nullptr);
}

bool au_transition(int64_t track_id, int64_t left, int64_t right, int64_t replacing,
                   double t0, double t1, int fadeOut, int fadeIn, const char* preview) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        WaveTrack* wt = st.findWaveTrack(track_id);
        if (!wt || !std::isfinite(t0) || !std::isfinite(t1) || t1 <= t0) return false;
        stopStreamAndReset(st);

        if (fadeOut < 0 || fadeOut > 3 || fadeIn < 0 || fadeIn > 3) return false;
        const bool paired = left >= 0 && right >= 0;
        const auto old = replacing >= 0 ? st.findClip(wt, replacing) : nullptr;
        if (replacing >= 0 && (!paired || !old || old->TransitionShape() < 0)) return false;
        // Collect clips intersecting [t0, t1] sorted by start time
        std::vector<std::shared_ptr<WaveClip>> clips;
        for (auto c : wt->Intervals()) {
            if (!c || c == old) continue;
            if (paired ? (c->GetId() == left || c->GetId() == right) : c->IntersectsPlayRegion(t0, t1)) clips.push_back(c);
            else if (paired && c->IntersectsPlayRegion(t0,t1)) {
                st.setError("Move the other clips out of this transition."); return false;
            }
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
        if (paired) {
            if (!requireMovable(st,*clipA) || !requireMovable(st,*clipB) || (old && !requireMovable(st,*old))) return false;
            const auto sameBoundary = [=](double a, double b) { return std::abs(a-b) <= .51/rate; };
            const bool linked = old
                ? sameBoundary(clipA->GetPlayEndTime(), old->GetPlayStartTime()) &&
                  sameBoundary(clipB->GetPlayStartTime(), old->GetPlayEndTime())
                : sameBoundary(clipA->GetPlayEndTime(), clipB->GetPlayStartTime());
            if (!linked || t0 <= clipA->GetPlayStartTime()+.5/rate || t1 >= clipB->GetPlayEndTime()-.5/rate ||
                t0 > clipA->GetSequenceEndTime() || t1 < clipB->GetSequenceStartTime() ||
                clipA->TransitionShape() >= 0 || clipB->TransitionShape() >= 0) {
                st.setError("Choose a shorter transition across two touching clips with their original handles.");
                return false;
            }
        }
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
        const double aFadeEnd = hasHandleOverlap ? aSeqEnd : std::clamp(old ? aSeqEnd : clipA->GetPlayEndTime(), t0 + 1.0 / rate, t1);
        const double bFadeStart = hasHandleOverlap ? bSeqStart : std::clamp(old ? bSeqStart : clipB->GetPlayStartTime(), t0, t1 - 1.0 / rate);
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
                const auto shape = [](int law, double x) {
                    return law == 1 ? std::sin(0.5*M_PI*x) : law == 2 ? x*x :
                           law == 3 ? 1.0 - (1.0-x)*(1.0-x) : x;
                };
                const auto gainA = clipA->IsClipMuted() ? 0.0 : envA[i] * shape(fadeOut,1.0-uA);
                const auto gainB = clipB->IsClipMuted() ? 0.0 : envB[i] * shape(fadeIn,uB);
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
        if (paired) {
            rendered->SetTransitionShape(fadeOut + 4*fadeIn);
            const auto install = [&](WaveTrack& dest) {
                auto a = st.findClip(&dest,left), b = st.findClip(&dest,right);
                if (!a || !b) throw std::runtime_error("Transition sources changed.");
                if (old) {
                    auto prev = st.findClip(&dest,replacing);
                    if (!prev) throw std::runtime_error("Transition no longer available.");
                    dest.RemoveInterval(prev);
                }
                a->TrimRightTo(t0);
                b->TrimLeftTo(t1);
                dest.InsertInterval(rendered, true);
            };
            if (preview) {
                auto audition = std::static_pointer_cast<WaveTrack>(wt->Duplicate(Track::DuplicateOptions{}.Backup()));
                install(*audition);
                auto& list = TrackList::Get(*st.project);
                list.Add(audition);
                auto remove = finally([&] { list.Remove(*audition); });
                return au_export_track(static_cast<int64_t>(audition->GetId()), preview, "WAV", rate, 2, true,
                         std::max(0.,t0-.4), std::min(wt->GetEndTime(),t1+.4), R"({"bitDepth":32})");
            }
            return applyTrackEdit(st,[&] {
                install(*wt);
                st.collapseSelectionAt(t0);
                st.pushUndo(old ? "Changed Crossfade" : "Crossfaded Clips", "Crossfade");
            });
        }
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
    if (cut) {
        for (auto* wt : targets) if (!canClear(st, *wt, t0, t1, !split)) return false;
        history.ModifyState(false);
    }
    std::vector<Track::Holder> copied;
    try {
        for (auto* wt : targets) {
            if (cut && !split) protectCueOffsets(*wt, t0, t1);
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
    for (const auto& track : copied) if (auto* wave = dynamic_cast<WaveTrack*>(track.get()))
        for (auto c : wave->Intervals()) c->SetCueSource({});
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

bool au_clipboard_info(AUClipboardInfo* out) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!out || st.clipboardTracks.empty()) return false;
        auto* wt = dynamic_cast<WaveTrack*>(st.clipboardTracks.front().get());
        if (!wt) return false;
        *out = { static_cast<int>(st.clipboardTracks.size()), static_cast<int>(wt->NChannels()),
                 wt->GetRate(), wt->GetEndTime() };
        return out->duration > 0;
    } AU_CATCH_ALL_RET(false)
}

bool au_paste_special(int64_t id, double at, int mode, double sourceGain, double bedGain, bool convert) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        AUClipboardInfo info{};
        if (!st.project || !au_clipboard_info(&info) || info.tracks != 1 || mode < 0 || mode > 2
            || !std::isfinite(at) || at < 0 || at + info.duration > 604800 || !std::isfinite(sourceGain)
            || !std::isfinite(bedGain) || sourceGain < 0 || sourceGain > 16 || bedGain < 0 || bedGain > 16) {
            st.setError("Copy a single audio track and choose valid paste levels.");
            return false;
        }
        auto* target = st.findWaveTrack(id);
        if (!target) { st.setError("Choose a destination track."); return false; }
        const auto rate = target->GetRate();
        const auto channels = target->NChannels();
        if ((rate != info.rate || channels != info.channels) && !convert) {
            st.setError("Enable sample rate and channel conversion before pasting.");
            return false;
        }
        if (channels > 2) return false;
        const auto first = target->TimeToLongSamples(at);
        const double begin = target->LongSamplesToTime(first);
        const auto length = target->TimeToLongSamples(info.duration);
        const double end = target->LongSamplesToTime(first + length);
        if (length <= 0 || !canClear(st, *target, begin, end, mode == 0)) return false;
        stopStreamAndReset(st);
        const auto& raw = static_cast<const WaveTrack&>(*st.clipboardTracks.front());
        auto source = channels != raw.NChannels() ? adaptTrackChannels(raw, channels) :
                      std::static_pointer_cast<WaveTrack>(raw.Duplicate());
        if (source->GetRate() != rate) source->Resample(static_cast<int>(rate));
        // Render only the overlaid interval. The original handles, automation
        // and all clips before/after it remain in their original positions.
        if (mode == 2 || sourceGain != 1.0) {
            auto mixed = WaveTrackFactory::Get(*st.project).Create(channels, floatSample, rate);
            auto src = StretchingSequence::Create(*source, source->GetClipInterfaces());
            auto dst = StretchingSequence::Create(*target, target->GetClipInterfaces());
            constexpr size_t block = 16384;
            std::vector<float> work(block*4);
            std::vector<double> a(block), b(block);
            float* left[] = { work.data(), work.data()+block };
            float* right[] = { work.data()+block*2, work.data()+block*3 };
            for (sampleCount pos{0}; pos < length;) {
                const auto n = limitSampleBufferSize(block, length - pos);
                if (!src->GetFloats(left, pos, n, false)) throw std::runtime_error("Cannot read clipboard audio.");
                source->GetEnvelopeValues(a.data(), n, pos.as_double()/rate, false);
                if (mode == 2) {
                    if (!dst->GetFloats(right, first+pos, n, false)) throw std::runtime_error("Cannot read the destination audio.");
                    target->GetEnvelopeValues(b.data(), n, (first+pos).as_double()/rate, false);
                }
                for (size_t ch = 0; ch < channels; ++ch) {
                    for (size_t i = 0; i < n; ++i)
                        left[ch][i] = static_cast<float>(left[ch][i]*a[i]*sourceGain +
                                      (mode == 2 ? right[ch][i]*b[i]*bedGain : 0.0));
                    mixed->Append(ch,reinterpret_cast<constSamplePtr>(left[ch]),floatSample,n);
                }
                pos += static_cast<long long>(n);
            }
            mixed->Flush();
            source = mixed;
        }
        return applyTrackEdit(st, [&] {
            if (mode == 0) {
                target->PasteWaveTrack(begin, *source, true);
            } else {
                target->SplitDelete(begin,end);
                // A clipboard may contain several clips and leading silence.
                // Insert intervals without rippling the rest of the track.
                for (const auto& c : source->Intervals()) {
                    auto inserted = WaveClip::NewSharedFrom(*c, target->GetSampleBlockFactory(), false, true);
                    inserted->ShiftBy(begin);
                    target->InsertInterval(inserted,true);
                }
            }
            st.collapseSelectionAt(end);
            st.pushUndo(mode == 0 ? "Insert Paste" : mode == 1 ? "Overwrite Paste" : "Mix Paste", "Paste");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_ranges_gain(int64_t id, const AUTimeRange* ranges, int count, int channel, double gain) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !ranges || count < 1 || count > 100000 || !std::isfinite(gain) || gain < 0 || gain > 64)
            return false;
        auto* target = st.findWaveTrack(id);
        if (!target || channel < -1 || channel >= static_cast<int>(target->NChannels())) return false;
        double previous = 0;
        for (int i=0;i<count;++i) {
            const auto r = ranges[i];
            if (!std::isfinite(r.start) || !std::isfinite(r.end) || r.start < previous ||
                r.end <= r.start || r.end > 604800) { st.setError("Select ordered, non-overlapping ranges."); return false; }
            previous = r.end;
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            bool edited = false;
            std::vector<float> samples(16384);
            for (auto c : target->Intervals()) {
                for (int i=0;i<count;++i) {
                    auto cursor = std::max(c->GetPlayStartSample(),target->TimeToLongSamples(ranges[i].start));
                    const auto limit = std::min(c->GetPlayEndSample(),target->TimeToLongSamples(ranges[i].end));
                    if (cursor >= limit) continue;
                    if (c->HasPitchOrSpeed()) throw std::runtime_error("Render pitch and speed before editing selected samples.");
                    while (cursor < limit) {
                        const auto n = limitSampleBufferSize(samples.size(), limit - cursor);
                        for (size_t ch = 0; ch < target->NChannels(); ++ch) {
                            if (channel >= 0 && ch != static_cast<size_t>(channel)) continue;
                            if (!target->GetChannel(ch)->GetFloats(samples.data(), cursor, n))
                                throw std::runtime_error("Could not read selected samples.");
                            for (size_t s=0;s<n;++s) samples[s] = static_cast<float>(samples[s]*gain);
                            c->SetSamples(ch,reinterpret_cast<constSamplePtr>(samples.data()), floatSample,
                                          cursor-c->GetPlayStartSample(),n,floatSample);
                        }
                        cursor += static_cast<long long>(n);
                        edited = true;
                    }
                }
            }
            if (!edited) throw std::runtime_error("No samples in the selected ranges.");
            st.pushUndo(gain == 0 ? "Silence Ranges" : "Adjust Range Gain", "Edit Ranges");
        });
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
        const auto destinations = st.clipboardTracks.size() == 1 ? targets.size()
            : std::min(targets.size(), st.clipboardTracks.size());
        for (size_t i = 0; i < destinations; ++i)
            if (!canClear(st, *targets[i], pasteStart, pasteEnd, true)) return false;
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
                if (pasteEnd > pasteStart) {
                    protectCueOffsets(target, pasteStart, pasteEnd);
                    target.Clear(pasteStart, pasteEnd, true);
                }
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
        for (auto* wt : selectedWaveTracks(st)) if (!canClear(st, *wt, t0, t1, ripple)) return false;
        return applyRangeEdit(st, t0, t1, [&](const auto& targets) {
            for (WaveTrack* wt : targets) {
                if (ripple) {
                    protectCueOffsets(*wt, t0, t1);
                    wt->Clear(t0, t1, true);
                }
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
        for (const auto* wt : selectedWaveTracks(st)) {
            const auto left = wt->SnapToSample(t0), right = wt->SnapToSample(t1);
            for (const auto& c : wt->Intervals())
                if ((c->GetPlayStartTime() < left || c->GetPlayEndTime() > right) &&
                    !requireMovable(st, *c)) return false;
        }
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
        for (const auto* wt : selectedWaveTracks(st))
            if (!canClear(st, *wt, wt->SnapToSample(t0), 0, true)) return false;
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

static bool bindCue(LabelStruct& item, WaveClip* clip) {
    if (!clip || item.getT0() < clip->GetPlayStartTime() || item.getT0() >= clip->GetPlayEndTime()
            || item.getT1() > clip->GetPlayEndTime()) return false;
    if (clip->CueSource().empty()) clip->SetCueSource(utf8ToWx(QUuid::createUuid().toString().toStdString()));
    item.cue.source = clip->CueSource();
    item.cue.pinned = false;
    item.cue.offset = (item.getT0() - clip->GetSequenceStartTime()) / clip->GetStretchRatio();
    item.cue.duration = item.getDuration() / clip->GetStretchRatio();
    return true;
}

void CueRebinding::remember(const WaveTrack& track, const WaveClip& clip) {
    if (!clip.CueSource().empty())
        spans[clip.CueSource()].push_back({int64_t(track.GetId()), clip.GetPlayStartTime(), clip.GetPlayEndTime()});
}

void CueRebinding::apply(EngineState& st, WaveClip* joined) const {
    if (spans.empty()) return;
    // Effects may replace the track and split at selection edges. Give
    // newly baked intervals their own source so sibling clips cannot
    // claim markers that now use the rendered source's coordinates.
    struct Target { double start, end; WaveClip* clip; };
    std::map<wxString, std::vector<Target>> targets;
    auto& tracks = TrackList::Get(*st.project);
    if (joined) {
        for (const auto& [key, regions] : spans)
            for (const auto& region : regions)
                targets[key].push_back({region.start, region.end, joined});
    } else {
        // Scan the output once, even for a session with many marked clips.
        for (auto* track : tracks.Any<WaveTrack>()) {
            for (const auto& clip : track->Intervals()) {
                if (clip->CueSource().empty() || clip->HasPitchOrSpeed()) continue;
                const auto found = spans.find(clip->CueSource());
                if (found == spans.end()) continue;
                const auto& regions = found->second;
                if (std::none_of(regions.begin(), regions.end(), [&](const Span& region) {
                    return region.track == int64_t(track->GetId()) &&
                        clip->IntersectsPlayRegion(region.start, region.end);
                })) continue;
                targets[found->first].push_back({clip->GetPlayStartTime(), clip->GetPlayEndTime(), clip.get()});
                clip->SetCueSource({});
            }
        }
    }
    if (targets.empty()) return;
    for (auto* lane : tracks.Any<LabelTrack>()) {
        for (int i = 0; i < lane->GetNumLabels(); ++i) {
            const auto& current = *lane->GetLabel(i);
            if (current.cue.source.empty()) continue;
            const auto found = targets.find(current.cue.source);
            if (found == targets.end()) continue;
            for (const auto& dest : found->second) {
                if (current.getT0() < dest.start || current.getT0() >= dest.end) continue;
                auto item = current;
                item.selectedRegion.setT1(std::min(item.getT1(), dest.clip->GetPlayEndTime()));
                if (bindCue(item, dest.clip)) lane->SetLabel(i, item);
                break;
            }
        }
    }
}

bool au_label_add_set(const char* name, const AUCue* cues, int count) {
    return au_label_add_set_bound(name, cues, nullptr, count);
}

bool au_label_add_set_bound(const char* name, const AUCue* cues, const AUCueBinding* bindings, int count) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !cues || count < 1 || count > 100000) return false;
        for (int i = 0; i < count; ++i) {
            const auto& cue = cues[i];
            if (!std::isfinite(cue.t0) || !std::isfinite(cue.t1) || cue.t0 < 0 ||
                cue.t1 < cue.t0 || !cue.title || cue.kind < 0 || cue.kind > 4) return false;
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            auto* track = LabelTrack::Create(TrackList::Get(*st.project), utf8ToWx(name ? name : "Markers"));
            setTrackColor(*track, 8);
            for (int i = 0; i < count; ++i) {
                const auto& cue = cues[i];
                const auto id = track->AddLabel(SelectedRegion(cue.t0, cue.t1), utf8ToWx(cue.title));
                const auto last = track->GetNumLabels() - 1;
                const auto idx = last >= 0 && track->GetLabel(last)->GetId() == id ? last : track->GetLabelIndex(id);
                if (idx < 0) throw std::runtime_error("Could not create this marker.");
                auto label = *track->GetLabel(idx);
                label.cue.kind = cue.kind;
                if (bindings) {
                    const auto& binding = bindings[i];
                    label.cue.pinned = binding.pinned;
                    if (binding.track >= 0) {
                        auto* lane = st.findWaveTrack(binding.track);
                        const auto clip = lane ? lane->GetIntervalAtTime(cue.t0) : nullptr;
                        if (!bindCue(label, clip.get())) label.cue.pinned = true;
                    }
                }
                track->SetLabel(idx, label);
            }
            st.pushUndo("Imported Markers", "Markers");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_label_properties(int64_t lane, int64_t id, int kind, int mode, int64_t track, int64_t clip) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* lt = st.findLabelTrack(lane);
        auto idx = lt ? lt->GetLabelIndex(id) : -1;
        if (idx < 0 || mode < -1 || mode > 2 || kind < 0 || kind > 4) return false;
        auto item = *lt->GetLabel(idx);
        auto& cue = item.cue;
        cue.kind = kind;
        if (mode == 2) {
            auto c = st.findClip(st.findWaveTrack(track), clip);
            if (!bindCue(item, c.get())) {
                st.setError("Choose a clip containing the entire marker.");
                return false;
            }
        } else if (mode >= 0) {
            cue.source.clear();
            cue.pinned = mode == 1;
        }
        lt->SetLabel(idx, item);
        st.pushUndo("Updated Marker Properties", "Marker");
        return true;
    } AU_CATCH_ALL_RET(false)
}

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
        if ((updated.getT0() != existing->getT0() || updated.getT1() != existing->getT1()) &&
            !updated.cue.source.empty()) {
            updated.cue.source.clear();
            updated.cue.pinned = true;
        }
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
