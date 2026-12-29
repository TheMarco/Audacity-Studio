#include "engine_edit.h"
#include "au3-audio-io/ProjectAudioIO.h"
#include "au3-audio-io/AudioIO.h"
#include "au3-mixer/AudioIOSequences.h"
#include "au3-mixer/DownmixStage.h"
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <map>

using namespace au_studio;
namespace {
constexpr int limit = 32;
constexpr double freeControl = -1000.;
using Pair = std::array<float, 2>;
using Buffer = std::vector<Pair>;
float gain(double db) { return static_cast<float>(std::pow(10., db * .05)); }
bool in(double v, double lo, double hi) { return v >= lo && v <= hi; }
bool number(QJsonValue v, double lo, double hi) { return v.isDouble() && in(v.toDouble(), lo, hi); }
std::string json(const QJsonDocument& d) { return d.toJson(QJsonDocument::Compact).toStdString(); }
QJsonDocument read(const std::string& s) { return QJsonDocument::fromJson(QByteArray::fromStdString(s)); }

// Render using immutable connections. Live control values are exchanged only
// once per producer block. No UI locks or calls back into the engine from DSP.
struct Fader {
    std::atomic<float> volume{1}, peak{0};
    std::atomic<bool> mute{}, solo{};
};
struct WriteHead {
    std::atomic<double> value{freeControl};
    // The following fields are accessed only by the mix producer.
    double last{}, remaining{};
    double read(double control, double target, double rate) {
        if (control != freeControl) {
            last = control;
            remaining = 1.;
            return last;
        }
        if (remaining <= 0) return target;
        remaining = std::max(0., remaining - 1. / (.08 * rate));
        return target + (last - target) * remaining;
    }
};
struct Live {
    std::array<Fader, limit + 1> faders;
    std::map<int64_t, std::array<WriteHead, 3>> write;
    std::array<bool, limit + 1> present{};
};
std::weak_ptr<Live> live;
std::mutex liveMutex;
std::shared_ptr<Live> active() {
    std::lock_guard<std::mutex> lock(liveMutex);
    return live.lock();
}

// Eight parallel damped delays. Match Desktop's native and web renders.
struct Room {
    struct Tap {
        Buffer ring;
        Pair damp{};
        size_t pos{};
        float feedback{};
    };
    std::vector<Tap> taps;
    void init(double rate, double decay) {
        for (const int frames : {1117,1277,1429,1601,1747,1867,2003,2137}) {
            Tap tap;
            tap.ring.resize(std::max(1L, std::lround(rate * frames / 48000.)));
            tap.feedback = static_cast<float>(std::pow(10., -3. * frames / (48000. * decay)));
            taps.push_back(std::move(tap));
        }
    }
    void reset() {
        for (auto& t : taps) {
            std::fill(t.ring.begin(), t.ring.end(), Pair{});
            t.damp = {};
            t.pos = 0;
        }
    }
    Pair process(Pair input, float wet) {
        Pair sum{};
        for (auto& t : taps) {
            auto& row = t.ring[t.pos];
            for (size_t c = 0; c < 2; ++c) {
                sum[c] += row[c];
                t.damp[c] = .65f * row[c] + .35f * t.damp[c];
                row[c] = input[c] + t.feedback * t.damp[c];
            }
            if (++t.pos == t.ring.size()) t.pos = 0;
        }
        for (size_t c = 0; c < 2; ++c)
            input[c] = input[c] * (1 - wet) + sum[c] * (.25f * wet);
        return input;
    }
};

struct Curve {
    struct Point { double time, value; };
    std::vector<Point> points;
    size_t cursor{};
    bool parse(QJsonValue v, double lo, double hi) {
        if (v.isUndefined()) return true;
        if (!v.isArray() || v.toArray().size() > 50000) return false;
        for (auto p : v.toArray()) {
            const auto pair = p.toArray();
            if (pair.size() != 2 || !number(pair[0], 0, 604800) || !number(pair[1], lo, hi)
                || (!points.empty() && pair[0].toDouble() <= points.back().time)) return false;
            points.push_back({pair[0].toDouble(), pair[1].toDouble()});
        }
        return true;
    }
    double at(double time, double fallback) {
        if (points.empty()) return fallback;
        if (cursor && points[cursor].time > time) {
            if (points[cursor-1].time > time) {
                const auto after = std::upper_bound(points.begin(), points.end(), time,
                    [](double t, const Point& p) { return t < p.time; });
                cursor = after == points.begin() ? 0 : size_t(after - points.begin() - 1);
            } else --cursor;
        }
        while (cursor + 1 < points.size() && points[cursor + 1].time <= time) ++cursor;
        const auto a = points[cursor];
        if (cursor + 1 == points.size() || time <= a.time) return a.value;
        const auto b = points[cursor + 1];
        return a.value + (b.value - a.value) * ((time - a.time) / (b.time - a.time));
    }
};
struct Send { int bus; bool pre; float level; };
struct Route {
    int output{};
    std::vector<Send> sends;
    Curve pan, trim, space;
    bool parse(const QJsonObject& obj, const Live& state) {
        output = obj["output"].toInt(-1);
        if (!in(output, 0, limit) || !state.present[output] || !obj["sends"].isArray()) return false;
        std::array<bool, limit + 1> used{};
        for (auto item : obj["sends"].toArray()) {
            const auto s = item.toObject();
            const auto bus = s["bus"].toInt(-1);
            if (!in(bus, 1, limit) || !state.present[bus] || used[bus] || bus == output
                || !s["pre"].isBool() || !number(s["gain"], -60, 12)) return false;
            used[bus] = true;
            sends.push_back({bus, s["pre"].toBool(), gain(s["gain"].toDouble())});
        }
        return pan.parse(obj["pan"], -1, 1) && trim.parse(obj["trim"], -36, 12)
            && space.parse(obj["space"], 0, 1);
    }
};
struct Bus {
    Buffer samples;
    int output{};
    Room room;
    float wet{};
    double decay{};
    bool accepts{};
};
struct Voice {
    int64_t trackId{-1};
    const WideSampleSequence* sequence{};
    Route route;
    Room room;
    std::array<WriteHead, 3>* control{};
    bool silent{};
    const PlayableSequence* playable{};
};
struct Graph final : StudioBusMixer {
    std::shared_ptr<Live> state{std::make_shared<Live>()};
    std::array<Bus, limit + 1> buses;
    std::vector<int> order;
    std::vector<Voice> voices;
    const ProjectAudioIO* clock{};
    const std::atomic<int64_t>* isolation{};
    WaveTrack::PassClock guideClock;
    double rate{}, time{}, direction{}, step{}, loopStart{}, loopEnd{};
    bool loop{};

    bool parseBuses(const QJsonArray& list) {
        state->present[0] = true;
        if (list.size() > limit) return false;
        for (auto v : list) {
            const auto obj = v.toObject();
            const int id = obj["id"].toInt(-1), out = obj["output"].toInt(-1);
            if (!in(id, 1, limit) || state->present[id] || !in(out, 0, limit) ||
                obj["name"].toString().trimmed().isEmpty() || obj["name"].toString().size() > 80 ||
                !obj["mute"].isBool() || !obj["solo"].isBool() || !number(obj["gain"], -60, 12))
                return false;
            auto& f = state->faders[id];
            f.volume = gain(obj["gain"].toDouble());
            f.mute = obj["mute"].toBool();
            f.solo = obj["solo"].toBool();
            auto& b = buses[id];
            b.output = out;
            if (obj.contains("room")) {
                const auto room = obj["room"].toObject();
                if (!number(room["mix"], 0, 1) || !number(room["decay"], .1, 20)) return false;
                b.wet = room["mix"].toDouble();
                b.decay = room["decay"].toDouble();
                if (b.wet > 0 && rate > 0) b.room.init(rate, b.decay);
            }
            state->present[id] = true;
            order.push_back(id);
        }
        std::array<int, limit + 1> depth{};
        for (int id : order)
            for (int i = id; i; i = buses[i].output)
                if (!state->present[i] || ++depth[id] > limit) return false;
        std::stable_sort(order.begin(), order.end(), [&](int a, int b) {return depth[a] > depth[b];});
        return true;
    }

    void Loop(double start, double end) override {
        loop = end > start;
        loopStart = start;
        loopEnd = end;
    }
    void Seek(double t) override {
        time = t;
        for (auto& voice : voices) voice.room.reset();
        for (int id : order) buses[id].room.reset();
    }
    void prepareBuses(size_t n, bool listening = false) {
        const auto& f = state->faders;
        const bool any = !listening && std::any_of(order.begin(), order.end(), [&](int id) {return f[id].solo.load();});
        buses[0].samples.assign(n, {});
        buses[0].accepts = !any;
        // A solo admits sources entering that bus or any of its children.
        // Parent buses still pass the selected branch on to the master.
        for (auto it = order.rbegin(); it != order.rend(); ++it) {
            auto& b = buses[*it];
            b.samples.assign(n, {});
            b.accepts = f[*it].solo || buses[b.output].accepts;
        }
    }
    void Begin(size_t n) override {
        // AudioIO isolates the held track before routing. Do not silence
        // it a second time because of the saved track or bus solo state.
        const auto held = isolation ? isolation->load(std::memory_order_relaxed) : -1;
        prepareBuses(n, held >= 0);
        step = direction * (clock && !guideClock.passes ? clock->GetPlaySpeed() : 1.) / rate;
        if (clock) {
            const bool solo = std::any_of(voices.begin(), voices.end(), [](const auto& v) {
                return v.playable && v.playable->GetSolo();
            });
            for (auto& v : voices)
                v.silent = held >= 0 ? v.trackId != held :
                    v.playable && (solo ? !v.playable->GetSolo() : v.playable->GetMute());
        }
    }
    double timeline(size_t offset) const {
        const auto next = time + step * offset;
        return loop && next >= loopEnd ? loopStart + std::fmod(next - loopStart, loopEnd - loopStart) : next;
    }
    void Add(size_t index, const float* left, const float* right, size_t n,
             float* meterL, float* meterR) override {
        auto& v = voices[index];
        auto& r = v.route;
        auto& out = buses[r.output];
        const float vol = v.sequence->GetVolume();
        const float l = v.sequence->GetChannelVolume(0), h = v.sequence->GetChannelVolume(1);
        const auto pan = (*v.control)[0].value.load(), trim = (*v.control)[1].value.load(),
                   wet = (*v.control)[2].value.load();
        const bool hasPan = pan != freeControl || !r.pan.points.empty();
        const bool hasTrim = trim != freeControl || !r.trim.points.empty();
        const bool hasRoom = !v.room.taps.empty();
        for (size_t j = 0; j < n; ++j) {
            const double t = guideClock.Position(timeline(j));
            Pair input{left[j], right ? right[j] : left[j]};
            if (hasRoom) input = v.room.process(input, (*v.control)[2].read(wet, r.space.at(t, 0), rate));
            if (v.silent) input = {};
            const float scale = hasTrim ? gain((*v.control)[1].read(trim, r.trim.at(t, 0), rate)) : 1;
            const float p = (*v.control)[0].read(pan, r.pan.at(t, 0), rate);
            const float a = hasPan ? vol * (1 - std::max(0.f, p)) : l;
            const float b = hasPan ? vol * (1 + std::min(0.f, p)) : h;
            Pair post{input[0] * scale * a, input[1] * scale * b};
            if (out.accepts) {
                out.samples[j][0] += post[0];
                out.samples[j][1] += post[1];
            }
            for (const auto& s : r.sends) {
                auto& target = buses[s.bus];
                if (!target.accepts) continue;
                for (int ch = 0; ch < 2; ++ch)
                    target.samples[j][ch] += s.level * (s.pre ? input[ch] * scale : post[ch]);
            }
            if (meterL) meterL[j] = meterR || std::abs(post[0]) >= std::abs(post[1]) ? post[0] : post[1];
            if (meterR) meterR[j] = post[1];
        }
    }
    void Finish(float* left, float* right, size_t n) override {
        for (int id : order) {
            auto& b = buses[id];
            auto& dest = buses[b.output].samples;
            auto& f = state->faders[id];
            const float scale = f.mute ? 0.f : f.volume.load();
            float peak = 0;
            for (size_t j = 0; j < n; ++j) {
                auto pair = b.samples[j];
                if (b.wet > 0) pair = b.room.process(pair, b.wet);
                for (int ch = 0; ch < 2; ++ch) {
                    const auto v = pair[ch] * scale;
                    peak = std::max(peak, std::abs(v));
                    dest[j][ch] += v;
                }
            }
            auto prior = f.peak.load();
            while (prior < peak && !f.peak.compare_exchange_weak(prior, peak)) {}
        }
        for (size_t j = 0; j < n; ++j) {
            const auto& pair = buses[0].samples[j];
            left[j] = right ? pair[0] : .5f * (pair[0] + pair[1]);
            if (right) right[j] = pair[1];
        }
        time = timeline(n);
    }
};


// Preview overrides exist only while StartStream snapshots the plan. Neither
// the AUP3 settings nor the editable tracks change, even on device failure.
struct Preview {
    std::string buses;
    std::map<int64_t, std::string> tracks;
};
thread_local const Preview* previewPlan = nullptr;
std::unique_ptr<StudioBusMixer> makeGraph(const AudacityProject& project, const StudioBusMixer::Inputs& inputs,
                                          double rate, double start, double end, bool playback) {
    if (inputs.empty() || !(rate > 0)) return {};
    const auto* plan = playback ? previewPlan : nullptr;
    const auto config = plan ? plan->buses : projectBuses(project);
    auto g = std::make_unique<Graph>();
    g->rate = rate;
    g->time = start;
    g->direction = end < start ? -1 : 1;
    if (playback) {
        g->clock = &ProjectAudioIO::Get(project);
        if (auto* io = AudioIO::Get()) g->isolation = &io->deviceMonitor.isolatedTrack;
    }
    if (!g->parseBuses(read(config).array())) return {};
    bool needed = !g->order.empty() || plan;
    for (auto seq : inputs) {
        Voice v;
        v.sequence = seq;
        v.playable = dynamic_cast<const PlayableSequence*>(seq);
        const auto* track = v.playable ? dynamic_cast<const WaveTrack*>(v.playable->FindChannelGroup()) : nullptr;
        if (track && track->guideClock.passes) g->guideClock = track->guideClock;
        int64_t id = track ? static_cast<int64_t>(track->GetId()) : -1;
        if (track && plan && !plan->tracks.count(id)) {
            for (auto src : TrackList::Get(project).Any<const WaveTrack>()) {
                if (src->StudioRender() && &src->ForStudioPlayback() == track) {
                    id = static_cast<int64_t>(src->GetId());
                    break;
                }
            }
        }
        const auto route = plan && plan->tracks.count(id) ? plan->tracks.at(id)
            : track ? wxToUtf8(track->StudioRoute()) : std::string{};
        if (!route.empty() && v.route.parse(read(route).object(), *g->state)) needed = true;
        else v.route = {};
        v.trackId = id;
        v.control = &g->state->write[id];
        if (!v.route.space.points.empty()) v.room.init(rate, 1.5);
        g->voices.push_back(std::move(v));
    }
    if (!needed) return {};
    if (playback) {
        std::lock_guard<std::mutex> lock(liveMutex);
        live = g->state;
    }
    return g;
}
} // namespace

// Determine how long each strip can contribute to the main mix. Serial
// rooms add their decays. Parallel sends share time, so only the longest
// audible path matters. No audio buffers are allocated to estimate tails.
OutputEnds au_studio::routedOutputEnds(const TrackList& tracks) {
    OutputEnds result;
    const auto project=tracks.GetOwner();
    if (!project) return result;
    const auto config=projectBuses(*project);
    if (config.empty()) {
        bool any=false;
        for (auto* lane:tracks.Any<const WaveTrack>())
            if (!lane->StudioRoute().empty()) { any=true; break; }
        if (!any) return result;
    }
    Graph graph;
    if (!graph.parseBuses(read(config).array())) return result;
    // Use the same solo admission rules as the actual graph.
    graph.prepareBuses(0);
    std::array<double,limit+1> tails{};
    for (auto i=graph.order.rbegin(); i!=graph.order.rend(); ++i) {
        const auto& b=graph.buses[*i];
        const auto next=tails[b.output];
        tails[*i]=graph.state->faders[*i].mute || next<0 ? -1 :
            next+(b.wet>0 ? b.decay*1.6+.05 : 0.);
    }
    auto path=[&](int id) { return graph.buses[id].accepts?tails[id]:-1.; };
    for (auto* lane:tracks.Any<const WaveTrack>()) {
        const auto id=static_cast<int64_t>(lane->GetId());
        if (lane->StudioRoute().empty()) {
            if (path(0)<0) result.emplace(id,0.);
            continue;
        }
        auto obj=read(wxToUtf8(lane->StudioRoute())).object();
        obj.remove("pan");
        obj.remove("trim");
        Route r;
        if (!r.parse(obj,*graph.state)) continue;
        double tail=path(r.output);
        for (const auto& send:r.sends) tail=std::max(tail,path(send.bus));
        const auto end=lane->StudioOutputEnd();
        if (end<=0 || tail<0) { result.emplace(id,0.); continue; }
        constexpr double roomTime=1.5*1.6+.05;
        if (!r.space.points.empty() && (r.space.at(end,0)>0 || r.space.at(end+roomTime,0)>0 ||
            std::any_of(r.space.points.begin(),r.space.points.end(),[=](auto p){
                return p.time>end && p.time<=end+roomTime && p.value>0;
            }))) tail+=roomTime;
        result.emplace(id,lane->SnapToSample(end+tail));
    }
    return result;
}

void au_studio::installStudioRouting() { StudioBusMixer::Register(&makeGraph); }

bool au_bus_control(int bus, double db, bool mute, bool solo) {
    const auto state = active();
    if (!state || !in(bus, 1, limit) || !state->present[bus] || !in(db, -60, 12)) return false;
    auto& f = state->faders[bus];
    f.volume = gain(db);
    f.mute = mute;
    f.solo = solo;
    return true;
}
double au_bus_meter(int bus) {
    const auto state = active();
    return state && in(bus, 1, limit) ? state->faders[bus].peak.exchange(0) : 0;
}
bool au_mix_touch(int64_t track, int parameter, double value, bool held) {
    const auto state = active();
    if (!state || !in(parameter, 0, 2)) return false;
    auto it = state->write.find(track);
    if (it == state->write.end() || (held && !(parameter == 0 ? in(value,-1,1) :
            parameter == 1 ? in(value,-36,12) : in(value,0,1)))) return false;
    it->second[parameter].value = held ? value : freeControl;
    return true;
}

bool au_mix_configure(const char* plan, bool preview, double from, double until) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !plan || (preview && (!in(from,0,604800) ||
            !in(until,0,604800) || until <= from))) return false;
        const auto obj = QJsonDocument::fromJson(QByteArray(plan)).object();
        const auto buses = obj["buses"].toArray();
        Graph checker;
        Preview change;
        if (!obj["buses"].isArray() || !obj["tracks"].isArray() || !checker.parseBuses(buses)) {
            st.setError("Check bus names, outputs and levels. Each bus must reach the main mix without a loop.");
            return false;
        }
        if (!buses.empty()) change.buses = json(QJsonDocument(buses));
        if (change.buses.size() > 65536) return false;
        bool changed = change.buses != projectBuses(*st.project);
        for (auto item : obj["tracks"].toArray()) {
            const auto t = item.toObject();
            const auto id = t["id"].toInteger(-1);
            auto* wt = st.findWaveTrack(id);
            const auto config = t["route"].toObject();
            Route r;
            if (!wt || change.tracks.count(id) || !r.parse(config, *checker.state)) {
                st.setError("Check track outputs, unique sends and automation points.");
                return false;
            }
            auto& text = change.tracks[id];
            if (r.output || !r.sends.empty() || !r.pan.points.empty() || !r.trim.points.empty() || !r.space.points.empty())
                text = json(QJsonDocument(config));
            if (text.size() > 4194304) {
                st.setError("Simplify this track’s automation before saving.");
                return false;
            }
            changed |= text != wxToUtf8(wt->StudioRoute());
        }
        for (auto* wt : TrackList::Get(*st.project).Any<WaveTrack>()) {
            if (change.tracks.count(static_cast<int64_t>(wt->GetId())) || wt->StudioRoute().empty()) continue;
            Route r;
            if (!r.parse(read(wxToUtf8(wt->StudioRoute())).object(), *checker.state)) {
                st.setError("Reassign the tracks using this bus before removing it.");
                return false;
            }
        }
        if (preview) {
            struct Reset { ~Reset() { previewPlan = nullptr; } } reset;
            previewPlan = &change;
            return au_transport_play(from, until, false);
        }
        if (!changed) return true;
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            st.setBuses(change.buses);
            for (const auto& [id, text] : change.tracks) st.findWaveTrack(id)->SetStudioRoute(utf8ToWx(text));
            st.pushUndo("Changed Routing and Automation", "Mixer");
        });
    } AU_CATCH_ALL_RET(false)
}
