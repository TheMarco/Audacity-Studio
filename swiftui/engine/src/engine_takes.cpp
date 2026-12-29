#include "engine_edit.h"
#include "recording_writer.h"
#include "au3-project-rate/ProjectRate.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <algorithm>
#include <array>
#include <cmath>
#include <stdexcept>

using namespace au_studio;

namespace {
constexpr size_t kChunk = 65536;
constexpr int kMaxCuts = 1024;
using Frame = int64_t;
using Cuts = std::vector<std::pair<Frame, int>>;

void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

Frame whole(QJsonValue value) {
    const double n = value.toDouble(-1.);
    check(n >= 0 && n <= 1e12 && std::floor(n) == n, "Invalid take position.");
    return static_cast<Frame>(n);
}

Cuts parseCuts(const QJsonArray& entries, Frame length, int passes) {
    check(!entries.isEmpty() && entries.size() <= kMaxCuts, "Choose between 1 and 1024 phrases.");
    Cuts cuts;
    Frame previous = -1;
    for (const auto& v : entries) {
        const auto a = v.toArray();
        check(a.size() == 2, "Invalid take choice.");
        const auto frame = whole(a[0]), source = whole(a[1]);
        check(source <= passes && frame < length && (previous < 0 ? frame == 0 : frame > previous),
              "The take or phrase is outside the recording.");
        previous = frame;
        if (cuts.empty() || cuts.back().second != source) cuts.emplace_back(frame, static_cast<int>(source));
    }
    return cuts;
}

struct Folder {
    int passes{}, rate{};
    Frame offset{}, frames{}, lead{}, tail{};
    Cuts cuts{{0,0}};
    double join = 5;
    bool detached = false;
    Frame start(int source) const {
        return source ? lead + (source - 1) * frames : lead + passes * frames + tail;
    }
    QJsonObject json() const {
        QJsonArray list;
        for (auto [at, source] : cuts) list.append(QJsonArray{double(at), source});
        return {{"passes",passes}, {"rate",rate}, {"offset",double(offset)}, {"frames",double(frames)},
                {"lead",double(lead)}, {"tail",double(tail)}, {"cuts",list}, {"join",join}};
    }
    wxString encode() const {
        return utf8ToWx(QJsonDocument(json()).toJson(QJsonDocument::Compact).toStdString());
    }
    explicit Folder(const EngineState::Punch& plan)
        : passes(plan.spec.passes), rate(plan.rate), offset(plan.offset), frames(plan.frames),
          lead(plan.lead), tail(plan.tail) {}
    explicit Folder(const WaveClip& archive) {
        const auto meta = QJsonDocument::fromJson(QByteArray::fromStdString(wxToUtf8(archive.StudioComp()))).object();
        passes = meta["passes"].toInt();
        rate = meta["rate"].toInt();
        const auto anchor = archive.StudioAnchor();
        frames = whole(meta["frames"]);
        offset = anchor.start >= 0 ? anchor.start : whole(meta["offset"]);
        detached = anchor.detached || (anchor.start >= 0 && anchor.frames != frames);
        lead = whole(meta["lead"]);
        tail = whole(meta["tail"]);
        join = meta["join"].toDouble(-1.);
        check(rate >= 1 && rate <= 1000000 && passes >= 1 && passes <= 16 && frames > 0 && join >= 0 &&
              join <= 50 && start(0) + frames == archive.GetVisibleSampleCount().as_long_long(),
              "This take folder is incomplete.");
        cuts = parseCuts(meta["cuts"].toArray(), frames, passes);
    }
};

// The offset is relative to the untrimmed source. Moving a clip keeps its
// takes attached. Trimming through a punch disables replacement until restored.
Frame offsetIn(const WaveClip& clip, const Folder& plan) {
    return plan.offset - std::llround(clip.GetTrimLeft() * clip.GetRate());
}

bool fits(const WaveClip& clip, const Folder& f) {
    const auto offset = offsetIn(clip, f);
    return !f.detached && clip.GetRate() == f.rate && clip.GetStretchRatio() == 1. && !clip.GetCentShift()
        && offset >= 0 && offset + f.frames <= clip.GetVisibleSampleCount().as_long_long();
}

void copyFrames(WaveClip& dst, const WaveClip& src, Frame first, Frame frames) {
    check(dst.NChannels() == src.NChannels() && first >= 0 && frames > 0 &&
          first + frames <= src.GetVisibleSampleCount().as_long_long(), "Incomplete take audio.");
    std::vector<float> data(kChunk * src.NChannels());
    constSamplePtr buffers[2]{};
    for (Frame pos = 0; pos < frames;) {
        const size_t n = std::min<Frame>(frames - pos, kChunk);
        for (size_t ch = 0; ch < src.NChannels(); ++ch) {
            auto* buffer = reinterpret_cast<samplePtr>(data.data() + ch * kChunk);
            check(src.GetSamples(ch, buffer, floatSample, first + pos, n), "Could not read the take.");
            buffers[ch] = buffer;
        }
        dst.Append(buffers, floatSample, n, 1, floatSample);
        pos += static_cast<Frame>(n);
    }
    dst.Flush();
}

struct Target {
    WaveTrack* track;
    WaveClipHolder clip;

    Target(EngineState& st, int64_t trackId, int64_t clipId)
        : track(st.findWaveTrack(trackId)), clip(track ? st.findClip(track,clipId) : nullptr) {
        check(clip && clip->NChannels() >= 1 && clip->NChannels() <= 2, "Select a recorded clip.");
    }
    WaveClip& archive(int index) const {
        check(index >= 0 && size_t(index) < clip->StudioTakes().size(), "Choose a take folder.");
        auto& audio = *clip->StudioTakes()[index];
        check(audio.NChannels() == clip->NChannels(), "The take channels no longer match this clip.");
        return audio;
    }
    void editable() const {
        check(!clip->IsTimeLocked() && !track->StudioRender(), "Unlock the clip and unfreeze its track first.");
        check(clip->GetStretchRatio() == 1. && !clip->GetCentShift(), "Render pitch and speed before recording into this clip.");
    }
};

// A join is always inside the selected range. Within the punch, use the
// same local time on both passes. Short phrases cap both half-crossfades.
void renderComp(WaveClip& clip, const WaveClip& archive, const Folder& f) {
    check(fits(clip, f), "Restore the original clip length and rate to edit these takes.");
    const auto offset = offsetIn(clip, f);
    const Frame fade = std::llround(f.join * f.rate / 1000.);
    std::vector<float> data(kChunk), scratch(kChunk);
    const auto& cuts = f.cuts;
    const auto at = [&](size_t i) { return i < cuts.size() ? cuts[i].first : f.frames; };
    const auto length = [&](size_t i) { return at(i+1) - at(i); };
    const auto half = [&](size_t i) { return std::min({fade / 2, length(i-1)/2, length(i)/2}); };
    for (size_t ch = 0; ch < clip.NChannels(); ++ch) {
        size_t segment = 0;
        for (Frame base = 0; base < f.frames; base += kChunk) {
            const Frame stop = std::min<Frame>(f.frames, base + kChunk);
            auto read = [&](int source, Frame from, Frame until, float* buffer) {
                check(archive.GetSamples(ch, reinterpret_cast<samplePtr>(buffer), floatSample,
                      f.start(source) + from, size_t(until - from)), "Could not read the requested phrase.");
            };
            auto blend = [&](Frame from, Frame until, Frame begin, Frame end, int source, bool reverse) {
                const auto a = std::max(from, begin), b = std::min(until, end);
                if (a >= b) return;
                read(source, a, b, scratch.data());
                for (Frame i = a; i < b; ++i) {
                    const double t = double(i - begin) / std::max<Frame>(1, end - begin - 1);
                    const double x = reverse ? 1. - t : t;
                    const double w = x * x * (3. - 2. * x);
                    auto& sample = data[i - base];
                    sample = static_cast<float>(sample * (1. - w) + scratch[i - a] * w);
                }
            };
            for (Frame pos = base; pos < stop;) {
                while (at(segment+1) <= pos) ++segment;
                const auto from = at(segment), end = at(segment+1), next = std::min(stop, end);
                const auto source = cuts[segment].second;
                read(source, pos, next, data.data() + pos - base);
                if (segment) {
                    const auto n = half(segment);
                    blend(pos,next,from-n,from+n,cuts[segment-1].second,true);
                } else if (source) blend(pos,next,0,std::min(fade,end/2),0,true);
                if (segment+1 < cuts.size()) {
                    const auto n = half(segment+1);
                    blend(pos,next,end-n,end+n,cuts[segment+1].second,false);
                } else if (source) blend(pos,next,end-std::min(fade,(end-from)/2),end,0,false);
                pos = next;
            }
            clip.SetSamples(ch, reinterpret_cast<constSamplePtr>(data.data()), floatSample,
                            offset + base, size_t(stop - base), floatSample);
        }
    }
}
} // namespace

void EngineState::preparePunch(AUPunchSpec spec, std::vector<size_t>& sources) {
    check(project && !recordingTake, "Stop recording before setting punch points.");
    const Target target(*this, spec.track_id, spec.clip_id);
    target.editable();
    const auto& clip = *target.clip;
    const auto rate = clip.GetRate();
    check(spec.from >= 0 && spec.from < spec.until && spec.until <= 86400 &&
          spec.lead >= 0 && spec.lead <= 30 && spec.tail >= 0 && spec.tail <= 30 &&
          spec.passes >= 1 && spec.passes <= 16 && spec.channels >= 1 &&
          size_t(spec.channels) <= clip.NChannels() && spec.first_channel >= 0 &&
          spec.first_channel <= 32 - spec.channels, "Check the input, punch range, passes and handles.");
    const Frame start = std::llround(spec.from * rate);
    const Frame frames = std::llround(spec.until * rate) - start;
    const Frame visible = start - clip.GetPlayStartSample().as_long_long();
    check(frames >= 1 && visible >= 0 && visible + frames <= clip.GetVisibleSampleCount().as_long_long(),
          "Select a range inside one clip.");
    spec.from = double(start) / rate;
    spec.until = double(start + frames) / rate;
    Punch plan{spec, rate, std::min<Frame>(start, std::llround(spec.lead * rate)), frames,
               std::llround(spec.tail * rate), visible + std::llround(clip.GetTrimLeft() * rate)};
    check(plan.end() <= 86400, "The passes and handles must fit the 24-hour timeline.");
    for (int i = 0; i < spec.channels; ++i) sources.push_back(size_t(spec.first_channel+i));
    // This track remains usable, muted and independent if the input ends
    // early. Never clear, move or write into the target during capture.
    auto raw = WaveTrackFactory::Get(*project).Create(spec.channels, floatSample, rate);
    raw->SetName(target.track->GetName() + wxT(" · Punch recording"));
    raw->SetMute(true);
    auto input = raw->CreateClip(plan.start(),raw->GetName());
    raw->InsertInterval(input, true, true);
    TrackList::Get(*project).Add(raw);
    recordingTake = RecordingTake{RecordingTarget{std::move(raw), std::move(input), true}};
    recordingTake->punch = plan;
    punchComplete = false;
}

std::shared_ptr<const WaveTrack> EngineState::punchGuide(const WaveTrack& source) const {
    const auto& plan = *recordingTake->punch;
    const auto& spec = plan.spec;
    const auto& playback = source.ForStudioPlayback();
    auto guide = std::static_pointer_cast<WaveTrack>(playback.Duplicate(Track::DuplicateOptions{}.Backup()));
    auto old = guide->SortedIntervalArray();
    for (const auto& clip : old) guide->RemoveInterval(clip);
    auto copyRange = [&](double from, double until, double shift, bool punched) {
        if (until <= from) return;
        for (const auto& clip : old) {
            if (punched && int64_t(source.GetId()) == spec.track_id && clip->GetId() == spec.clip_id) continue;
            const double a = std::max(from,clip->GetPlayStartTime());
            const double b = std::min(until,clip->GetPlayEndTime());
            if (a >= b || clip->CountSamples(a,b) <= 0) continue;
            auto part = WaveClip::NewSharedFromRange(*clip,guide->GetSampleBlockFactory(),false,false,a,b);
            part->SetPlayStartTime(part->GetPlayStartTime() + shift);
            guide->InsertInterval(part,true);
        }
    };
    copyRange(plan.start(),spec.from,0.,false);
    const auto duration = double(plan.frames) / plan.rate;
    guide->guideClock = {spec.from, duration, static_cast<unsigned>(spec.passes)};
    for (int i = 0; i < spec.passes; ++i)
        copyRange(spec.from,spec.until,i * duration,true);
    copyRange(spec.until,spec.until + double(plan.tail) / plan.rate,(spec.passes-1)*duration,false);
    return guide;
}

void EngineState::archivePunch() {
    auto& raw = *recordingTake;
    auto& plan = *raw.punch;
    if (plan.archived) return; // Retrying a failed project autosave.
    if (raw.clip->GetVisibleSampleCount().as_long_long() != plan.length() ||
        (raw.writer && raw.writer->firstDropout() >= 0)) {
        raw.track->SetName(wxT("Incomplete punch · Recovered audio"));
        raw.track->SetMute(true);
        return;
    }
    Target target(*this,plan.spec.track_id,plan.spec.clip_id);
    const Folder meta(plan);
    check(fits(*target.clip,meta), "The original clip changed during recording.");
    // Share complete blocks with the recorded source. Appending the original
    // to a private copy makes failed disk writes safely retryable.
    auto folder = WaveClip::NewSharedFrom(*raw.clip,raw.track->GetSampleBlockFactory(),false,true);
    if (target.clip->NChannels() == 2 && folder->NChannels() == 1) folder->MakeStereo();
    folder->SetPlayStartTime(0.);
    copyFrames(*folder,*target.clip,offsetIn(*target.clip,meta),meta.frames);
    folder->SetStudioComp(meta.encode());
    folder->SetStudioAnchor({meta.offset,meta.frames,false});
    target.clip->StudioTakes().push_back(folder);
    TrackList::Get(*project).Remove(*raw.track);
    plan.archived = true;
}

char* au_take_folders_json(int64_t trackId, int64_t clipId) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Target t(st,trackId,clipId);
        QJsonArray list;
        for (const auto& folder : t.clip->StudioTakes()) {
            Folder f(*folder);
            auto item = f.json();
            item["fits"] = fits(*t.clip,f) && !t.clip->IsTimeLocked() && !t.track->StudioRender();
            item["detached"] = f.detached;
            item["time"] = t.clip->GetSequenceStartTime() + t.clip->SamplesToTime(f.offset);
            list.append(item);
        }
        return dupCString(QJsonDocument(list).toJson(QJsonDocument::Compact).toStdString());
    } AU_CATCH_ALL_RET(nullptr)
}

bool au_take_peaks(int64_t trackId, int64_t clipId, int folder, int source, float* peaks, int width) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        Target t(st,trackId,clipId);
        const auto& archive = t.archive(folder);
        const Folder f(archive);
        check(peaks && source >= 0 && source <= f.passes && width > 0 && width <= 16384, "Invalid take preview.");
        std::fill_n(peaks,width,0.f);
        std::vector<float> data(kChunk);
        for (size_t ch = 0; ch < archive.NChannels(); ++ch) {
            for (Frame pos = 0; pos < f.frames; pos += kChunk) {
                const Frame n = std::min<Frame>(f.frames-pos,kChunk);
                check(archive.GetSamples(ch,reinterpret_cast<samplePtr>(data.data()),floatSample,f.start(source)+pos,n),
                      "Could not read the requested take.");
                for (Frame i = 0; i < n; ++i) {
                    auto& bin = peaks[(pos+i)*width/f.frames];
                    bin = std::max(bin,std::abs(data[i]));
                }
            }
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_take_comp(int64_t trackId, int64_t clipId, int folder, const char* cutsJson, double joinMs, bool preview) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        requireStoppedRecording(st);
        Target t(st,trackId,clipId);
        t.editable();
        auto& archive = t.archive(folder);
        Folder f(archive);
        check(fits(*t.clip,f), f.detached ? "An edit changed this punch. Copy the take to a muted track instead."
                                          : "Restore the original clip length and rate to edit these takes.");
        check(cutsJson && std::strlen(cutsJson) <= 65536 && joinMs >= 0 && joinMs <= 50,
              "Choose a join between 0 and 50 ms.");
        f.cuts = parseCuts(QJsonDocument::fromJson(cutsJson).array(),f.frames,f.passes);
        f.join = joinMs;
        if (preview) {
            const double start = t.clip->GetSequenceStartTime() + t.clip->SamplesToTime(f.offset);
            bool solo = false;
            for (auto* other : TrackList::Get(*st.project).Any<WaveTrack>()) solo |= other->GetSolo();
            return previewTrackChanges(std::max(0.,start-.6),start+double(f.frames)/f.rate+.6,
                [&](int64_t id, WaveTrack& lane) {
                    if (id != trackId) return;
                    lane.SetMute(false);
                    if (solo) lane.SetSolo(true);
                    for (const auto& c : lane.Intervals()) {
                        if (c->GetId() == clipId) {
                            c->SetClipMuted(false);
                            renderComp(*c,archive,f);
                        }
                    }
                });
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st,[&] {
            renderComp(*t.clip,archive,f);
            archive.SetStudioComp(f.encode());
            st.pushUndo("Chose Recorded Takes","Comp");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_take_extract(int64_t trackId, int64_t clipId, int folder, int source, bool handles) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        stopStreamAndReset(st);
        Target t(st,trackId,clipId);
        const auto& archive = t.archive(folder);
        Folder f(archive);
        check(source >= 0 && source <= f.passes, "Choose an existing take.");
        const double time = std::max(0.,t.clip->GetSequenceStartTime()+t.clip->SamplesToTime(f.offset));
        const Frame before = handles && source == 1 ? std::min<Frame>(f.lead,std::llround(time*f.rate)) : 0;
        const Frame after = handles && source == f.passes ? f.tail : 0;
        auto track = WaveTrackFactory::Get(*st.project).Create(archive.NChannels(),floatSample,f.rate);
        track->SetName(t.track->GetName() + (source ? wxString::Format(wxT(" · Take %d"),source) : wxString(wxT(" · Original"))));
        track->SetMute(true);
        auto clip = track->CreateClip(time - double(before)/f.rate,track->GetName());
        copyFrames(*clip,archive,f.start(source)-before,before+f.frames+after);
        track->InsertInterval(clip,true);
        return applyTrackEdit(st,[&] {
            TrackList::Get(*st.project).Add(track);
            st.pushUndo("Copied Take to Muted Track","Copy Take");
        });
    } AU_CATCH_ALL_RET(false)
}
