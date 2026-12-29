#include "engine_edit.h"
#include "au3-mixer/AudioIOSequences.h"
#include "au3-mixer/MixerSource.h"
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QScopeGuard>
#include <algorithm>
#include <cmath>

using namespace au_studio;

namespace {
// Same biquad and trim definitions as Desktop's rack.js. The project stores
// the parameters so the coefficients always use the current source rate.
struct Section {
    double b0, b1, b2, a1, a2;
    struct State { double a{}, b{}; };
    State z[2]{};

    float sample(size_t ch, float in) {
        auto& [a,b] = z[ch];
        const double y = b0*in+a;
        a = b1*in-a1*y+b;
        b = b2*in-a2*y;
        if (!std::isfinite(y)) { a = b = 0; return 0; }
        return static_cast<float>(y);
    }
};
using Chain = std::vector<Section>;

bool compile(const std::string& json, double rate, Chain& out) {
    if (json.empty()) return true;
    const auto obj = QJsonDocument::fromJson(QByteArray::fromStdString(json)).object();
    const auto list = obj["slots"].toArray();
    if (!obj["bypass"].isBool() || !obj["slots"].isArray() || list.size()>16 || rate<2) return false;
    for (const auto& item : list) {
        const auto slot = item.toObject();
        const auto type = slot["type"].toString();
        const double hz = slot["hz"].toDouble(-1);
        const double db = slot["db"].toDouble(-100);
        const double q = slot["q"].toDouble(-1);
        if (!slot["bypass"].isBool() || (type!="gain" && type!="highpass" && type!="lowpass" && type!="notch" && type!="peak")
            || hz<(type=="gain"?0:10) || hz>22000 || db< -36 || db>18 || q<.1 || q>30) return false;
        if (slot["bypass"].toBool() || obj["bypass"].toBool()) continue;
        if (type=="gain") { out.push_back({std::pow(10.,db/20),0,0,0,0}); continue; }
        const double w = 2*3.141592653589793*std::min(hz,rate*.5-1)/rate;
        const double c = std::cos(w), a = std::sin(w)/(2*q), v = std::pow(10.,db/40);
        const double k = type=="peak" ? a/v : a;
        Section s = {0,0,0,-2*c/(1+k),(1-k)/(1+k)};
        if (type=="highpass") { s.b0=s.b2=(1+c)/2; s.b1=-1-c; }
        if (type=="lowpass") { s.b0=s.b2=(1-c)/2; s.b1=1-c; }
        if (type=="notch") { s.b0=s.b2=1; s.b1=-2*c; }
        if (type=="peak") { s.b0=1+a*v; s.b1=-2*c; s.b2=1-a*v; }
        s.b0/=1+k; s.b1/=1+k; s.b2/=1+k;
        out.push_back(s);
    }
    return true;
}

struct ClipInserts final : SourceInsert {
    struct Region { int64_t first, end; Chain chain; };
    std::vector<Region> regions;
    int64_t next = -1;
    bool reverse{};

    void Reset() override {
        for (auto& r:regions)
            for (auto& s:r.chain) s.z[0]=s.z[1]={};
        next=-1;
    }
    void Process(float* const* data, size_t channels, sampleCount position, size_t frames, bool backwards) override {
        if (frames==0) return;
        const int64_t pos=position.as_long_long(), length=static_cast<int64_t>(frames);
        if (next!=pos || reverse!=backwards) Reset();
        reverse=backwards;
        next=pos+(reverse?-length:length);
        const auto from=std::min(pos,next), to=std::max(pos,next);
        auto i=std::lower_bound(regions.begin(),regions.end(),from,[](const auto& r,int64_t t){return r.end<=t;});
        for (;i!=regions.end() && i->first<to;++i) {
            const auto a=std::max(from,i->first), b=std::min(to,i->end);
            const auto start=backwards ? to-b : a-from;
            for (size_t ch=0;ch<std::min<size_t>(channels,2);++ch) {
                float* samples=data[ch]+start;
                for (auto& s:i->chain)
                    for (int64_t j=0;j<b-a;++j) samples[j]=s.sample(ch,samples[j]);
            }
        }
    }
};

std::unique_ptr<SourceInsert> makeInserts(const WideSampleSequence& seq) {
    const auto* playable=dynamic_cast<const PlayableSequence*>(&seq);
    const auto* track=playable ? dynamic_cast<const WaveTrack*>(playable->FindChannelGroup()) : nullptr;
    if (!track) return {};
    std::unique_ptr<ClipInserts> inserts;
    std::vector<const WaveClip*> ordered;
    for (const auto& clip:track->Intervals())
        if (!clip->GetStudioRack().empty() && !clip->IsClipMuted()) ordered.push_back(clip.get());
    std::sort(ordered.begin(),ordered.end(),[](const auto* a,const auto* b){
        return a->GetPlayStartSample()<b->GetPlayStartSample();
    });
    const WaveClip* previous=nullptr;
    for (const auto* clip:ordered) {
        const auto start=clip->GetPlayStartSample().as_long_long();
        const auto end=clip->GetPlayEndSample().as_long_long();
        // Preserve filter state at a razor cut or fitted join. A gap or a
        // different chain starts a fresh processor, as does an explicit seek.
        if (previous && previous->GetStudioRack()==clip->GetStudioRack() &&
            inserts->regions.back().end==start) {
            inserts->regions.back().end=end;
            continue;
        }
        Chain chain;
        if (!compile(wxToUtf8(clip->GetStudioRack()),seq.GetRate(),chain) || chain.empty()) continue;
        if (!inserts) inserts=std::make_unique<ClipInserts>();
        inserts->regions.push_back({start,end,std::move(chain)});
        previous=clip;
    }
    return inserts;
}
}

bool au_studio::validStudioInserts(const std::string& json,double rate) {
    Chain chain;
    return json.size()<=32768 && compile(json,rate,chain);
}

bool au_export_editable_track(int64_t id,const char* path,double end,const char* options,bool separateDuck) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* lane=st.findWaveTrack(id);
        if (!lane || !path || !lane->GetSelected() || st.recordingTake || lane->StudioRender()) return false;
        struct Control { std::shared_ptr<WaveClip> clip; bool muted; wxString rack; };
        std::vector<Control> controls;
        for (const auto& clip:lane->Intervals()) {
            if (!clip->IsClipMuted() && clip->GetStudioRack().empty()) continue;
            if (!validStudioInserts(wxToUtf8(clip->GetStudioRack()),lane->GetRate())) {
                st.setError("Unsupported clip effects. Open a master mix instead.");
                return false;
            }
            controls.push_back({clip,clip->IsClipMuted(),clip->GetStudioRack()});
        }
        // A temporary override is one pass across the clips. Per-clip edits
        // would build hundreds of undo states for an interview project.
        auto duck=separateDuck?lane->GetDuck():WaveTrack::GainLane{};
        auto restore=qScopeGuard([&] {
            if (separateDuck) lane->SetDuck(std::move(duck));
            for (auto& control:controls) {
                control.clip->SetClipMuted(control.muted);
                control.clip->SetStudioRack(std::move(control.rack));
            }
        });
        if (separateDuck) lane->SetDuck({});
        for (auto& control:controls) {
            control.clip->SetClipMuted(false);
            control.clip->SetStudioRack({});
        }
        return au_export_audio_ex(path,"WAV",48000,static_cast<int>(lane->NChannels()),true,true,0,end,options);
    } AU_CATCH_ALL_RET(false)
}

void au_studio::installStudioInserts() {
    SourceInsert::Register(&makeInserts);
}

bool au_clip_rack(int64_t track_id,int64_t clip_id,const char* settings,bool preview) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        const auto* track=st.findWaveTrack(track_id);
        auto clip=st.findClip(st.findWaveTrack(track_id),clip_id);
        if (!track || !clip || !settings || st.recordingTake || std::strlen(settings)>32768) return false;
        Chain check;
        if (!compile(settings,track->GetRate(),check)) {
            st.setError("Check the clip effect parameters.");
            return false;
        }
        auto value=utf8ToWx(settings);
        if (preview) {
            const auto start=clip->GetPlayStartTime(),end=clip->GetPlayEndTime();
            const auto at=st.selT0>=start && st.selT0<end ? st.selT0 : start;
            return previewTrackChanges(at,std::min(end,at+12.),[&](int64_t id,WaveTrack& lane) {
                lane.SetSolo(false);
                lane.SetMute(id!=track_id);
                if (id==track_id) for (const auto& c:lane.Intervals()) {
                    if (c->GetPlayStartTime()==start) { c->SetStudioRack(value); c->SetClipMuted(false); }
                }
            });
        }
        if (clip->GetStudioRack()==value) return true;
        stopStreamAndReset(st);
        return applyTrackEdit(st,[&] {
            clip->SetStudioRack(value);
            st.pushUndo("Edited Clip Effects","Clip FX");
        });
    } AU_CATCH_ALL_RET(false)
}
