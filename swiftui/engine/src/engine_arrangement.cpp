#include "engine_edit.h"
#include "au3-mixer/Envelope.h"
#include "au3-label-track/LabelTrack.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <map>
#include <algorithm>
#include <cmath>
#include <set>
#include <string_view>
#include <unordered_set>

using namespace au_studio;

namespace {
struct Member {
    WaveTrack* track;
    std::shared_ptr<WaveClip> clip;
    double start, end;
};

int64_t freeGroup(TrackList& list, int span = 1) {
    std::unordered_set<int64_t> used;
    for (auto* track : list.Any<WaveTrack>())
        for (const auto& c : track->Intervals()) used.insert(c->GetGroupId());
    int64_t id = 1;
    for (int j=0; j<span; ++j) if (used.count(id+j)) { id += j+1; j=-1; }
    return id;
}

// Each caption is mapped once, in the original project coordinates. A
// long transcript can have many thousands of independent pauses.
void closeMarkerGaps(TrackList& list, const AUTimeRange* ranges, int count) {
    std::vector<double> removed(count + 1);
    for (int i = 0; i < count; ++i)
        removed[i+1] = removed[i] + (ranges[i].end - ranges[i].start);
    auto after = [&](double time) {
        return std::upper_bound(ranges, ranges + count, time,
            [](double t, const AUTimeRange& r) { return t < r.end; }) - ranges;
    };
    auto map = [&](double time) {
        const auto i = after(time);
        if (i < count) time = std::min(time, ranges[i].start);
        return std::max(0., time - removed[i]);
    };
    for (auto* track : list.Any<LabelTrack>()) {
        for (int i = track->GetNumLabels(); i-- > 0;) {
            auto item = *track->GetLabel(i);
            if (item.cue.pinned || !item.cue.source.empty() || item.getT1() <= ranges[0].start) continue;
            const auto j = after(item.getT0());
            if (item.cue.kind == 3 && j < count && item.getT0() >= ranges[j].start && item.getT1() <= ranges[j].end) {
                track->DeleteLabel(i);
                continue;
            }
            item.selectedRegion.setTimes(map(item.getT0()), map(item.getT1()));
            track->SetLabel(static_cast<size_t>(i), item);
        }
        track->SortLabels();
    }
}

// Many nearby cuts in one continuous recording can rewrite the same
// database block hundreds of times. Compact the retained samples in order,
// then remove the one contiguous leftover region. The write cursor always
// trails the read cursor. Leave complex edits to AU3's normal splice path.
bool compactPauses(WaveTrack& lane, const AUTimeRange* ranges, int count) {
    if (count < 4 || lane.GetNumClips() != 1) return false;
    const auto intervals = lane.Intervals();
    const auto clip = *intervals.begin();
    if (clip->GetStretchRatio() != 1. || clip->GetCentShift() != 0 || clip->NumCutLines() ||
        !clip->StudioTakes().empty() || !clip->CueSource().empty() ||
        clip->GetEnvelope().GetNumberOfPoints() || clip->GetRate() != lane.GetRate()) return false;

    const auto frame = [&](double t) {
        return (lane.TimeToLongSamples(t) - clip->GetPlayStartSample()).as_long_long();
    };
    const auto first = frame(ranges[0].start), last = frame(ranges[count-1].end);
    const auto length = (clip->GetPlayEndSample() - clip->GetPlayStartSample()).as_long_long();
    const auto block = static_cast<long long>(clip->GetMaxBlockSize());
    // Sparse edits on a long recording should continue to copy only the
    // touched blocks. Keep any hidden handles intact at either end.
    if (first <= 0 || last >= length || block <= 0 || last - first > block * count) return false;
    const auto formats = clip->GetSampleFormats();
    const auto bytes = SAMPLE_SIZE(formats.Stored());
    std::vector<char> data(block * bytes);
    long long destination = first;
    for (size_t ch = 0; ch < clip->NChannels(); ++ch) {
        destination = first;
        long long buffered = 0;
        const auto flush = [&] {
            if (!buffered) return;
            clip->SetSamples(ch, data.data(), formats.Stored(), destination,
                             static_cast<size_t>(buffered), formats.Effective());
            destination += buffered;
            buffered = 0;
        };
        for (int i = 1; i < count; ++i) {
            auto pos = frame(ranges[i-1].end);
            const auto until = frame(ranges[i].start);
            while (pos < until) {
                const auto n = std::min(block-buffered, until-pos);
                if (!clip->GetSamples(ch, data.data()+buffered*bytes, formats.Stored(), pos, static_cast<size_t>(n)))
                    throw std::runtime_error("Cannot read the audio between pauses.");
                pos += n;
                buffered += n;
                if (buffered == block) flush();
            }
        }
        flush();
    }
    const auto base = clip->GetPlayStartSample();
    clip->Clear(lane.LongSamplesToTime(base + destination), lane.LongSamplesToTime(base + last));
    if (clip->GetPlayEndSample() != base + length - (last - destination))
        throw std::runtime_error("The edit did not land on the requested samples.");
    return true;
}
}

void au_studio::remapCopiedGroups(TrackList& tracks, WaveTrack& copy) {
    std::map<int64_t, int64_t> groups;
    for (const auto& c : copy.Intervals())
        if (c->GetGroupId() >= 0) groups.emplace(c->GetGroupId(), 0);
    if (groups.empty()) return;
    auto next = freeGroup(tracks, static_cast<int>(groups.size()));
    for (auto& entry : groups) entry.second = next++;
    for (const auto& c : copy.Intervals()) {
        if (c->GetGroupId() < 0) continue;
        const bool loop = c->IsLoopCell();
        c->SetGroupId(groups.at(c->GetGroupId()));
        c->SetLoopCell(loop);
    }
}

bool au_arrange_clips(const AUClipRef* clips, int count, const char* operation, double amount) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !clips || count < 1 || !operation || !std::isfinite(amount)
            || std::abs(amount) > 86400. || st.recordingTake) return false;
        const std::string_view op(operation);
        const bool grouping = op == "group" || op == "ungroup";
        const bool copy = op == "duplicate", split = op == "split";
        if (!grouping && !copy && !split && op != "move" && op != "left" && op != "right") return false;
        auto& list = TrackList::Get(*st.project);
        std::vector<Member> members;
        std::unordered_set<const WaveClip*> selected;
        bool changed = grouping;
        for (int i = 0; i < count; ++i) {
            auto* track = st.findWaveTrack(clips[i].track_id);
            auto clip = st.findClip(track, clips[i].clip_id);
            if (!track || !clip || !selected.insert(clip.get()).second) {
                st.setError("The clip selection changed. Select the clips again.");
                return false;
            }
            if (!grouping && !copy && !requireMovable(st, *clip)) return false;
            auto a = clip->GetPlayStartTime(), b = clip->GetPlayEndTime();
            const auto delta = track->SnapToSample(amount);
            if (op == "left" || op == "move" || copy) a += delta;
            if (op == "right" || op == "move" || copy) b += delta;
            if (a < -0.5 / track->GetRate() || b > 86400. || track->TimeToLongSamples(b - a) < 1 ||
                (op == "left" && a < clip->GetSequenceStartTime() - .5 / track->GetRate()) ||
                (op == "right" && b > clip->GetSequenceEndTime() + .5 / track->GetRate())) {
                st.setError("This edit exceeds a source handle or the timeline. No clips moved.");
                return false;
            }
            if (split) {
                const auto at = track->SnapToSample(amount);
                if (at <= a || at >= b) continue;
            }
            changed |= split || delta != 0.;
            members.push_back({track, clip, std::max(0., a), b});
        }
        if (!changed) {
            if (split) st.setError("Place the playhead inside at least one selected clip.");
            return !split;
        }
        // Include untouched neighbors and all proposed regions in one pass.
        // Compare in lane samples, so touching boundaries are legal.
        if (!grouping && !split) {
            std::set<WaveTrack*> lanes;
            for (const auto& m : members) lanes.insert(m.track);
            for (auto* lane : lanes) {
                std::vector<std::pair<double, double>> spans;
                for (const auto& clip : lane->Intervals())
                    if (copy || !selected.count(clip.get()))
                        spans.emplace_back(clip->GetPlayStartTime(), clip->GetPlayEndTime());
                for (const auto& m : members)
                    if (m.track == lane) spans.emplace_back(m.start, m.end);
                std::sort(spans.begin(), spans.end());
                for (size_t i = 1; i < spans.size(); ++i) {
                    if (lane->TimeToLongSamples(spans[i].first) < lane->TimeToLongSamples(spans[i-1].second)) {
                        st.setError("A clip would overlap another clip. No clips moved.");
                        return false;
                    }
                }
            }
        }
        stopStreamAndReset(st);
        auto id = freeGroup(list);
        return applyTrackEdit(st, [&] {
            for (const auto& m : members) {
                if (grouping) m.clip->SetGroupId(op == "group" ? id : -1);
                else if (copy) {
                    auto next = WaveClip::NewSharedFrom(*m.clip, m.track->GetSampleBlockFactory(), false, false);
                    next->ShiftBy(m.start - next->GetPlayStartTime());
                    next->SetTimeLocked(false);
                    next->SetCueSource({});
                    next->SetGroupId(count > 1 ? id : -1);
                    m.track->InsertInterval(next, false);
                } else if (split) {
                    auto parts = m.track->SplitAt(amount);
                    if (parts.second && count > 1) parts.second->SetGroupId(id);
                } else if (op == "left") m.clip->TrimLeftTo(m.start);
                else if (op == "right") m.clip->TrimRightTo(m.end);
                else m.clip->ShiftBy(m.start - m.clip->GetPlayStartTime());
            }
            const char* label = op == "group" ? "Group Clips" : op == "ungroup" ? "Ungroup Clips" :
                copy ? "Duplicate Clips" : split ? "Split Clips" : op == "move" ? "Move Clips" : "Trim Clips";
            st.pushUndo(label, label);
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_arrange_ranges(const int64_t* tracks, int count, const AUTimeRange* ranges, int range_count,
                       int mode, bool move_markers) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !tracks || !ranges || count < 1 || range_count < 1 ||
            mode < 0 || mode > 3) return false;
        const bool ripple = mode == 0 || mode == 2;
        std::set<WaveTrack*> lanes;
        for (int i = 0; i < count; ++i) {
            auto* track = st.findWaveTrack(tracks[i]);
            if (!track || !lanes.insert(track).second) return false;
        }
        for (int j = 0; j < range_count; ++j) {
            const auto [a,b] = ranges[j];
            if (!std::isfinite(a) || !std::isfinite(b) || a < 0 || b > 86400. || b <= a
                || (j && a < ranges[j-1].end)) return false;
            for (auto* track : lanes) {
                if (track->TimeToLongSamples(b) <= track->TimeToLongSamples(a)) {
                    st.setError("Select at least one sample on every affected track.");
                    return false;
                }
                if (!canClear(st, *track, a, b, ripple)) return false;
                if (mode == 2) for (const auto& clip : track->Intervals()) {
                    if (clip->GetPlayStartTime() < b && clip->GetPlayEndTime() > a) {
                        st.setError("This gap contains audio on another affected track. Nothing was removed.");
                        return false;
                    }
                }
            }
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            for (auto* track : lanes) {
                if (mode == 0 && compactPauses(*track, ranges, range_count)) continue;
                for (int j = range_count; j-- > 0;) {
                    const auto [a,b] = ranges[j];
                    if (mode == 1) track->Split(a, b);
                    else if (mode == 3) track->SplitDelete(a, b);
                    else {
                        protectCueOffsets(*track, a, b);
                        track->Clear(a, b, true);
                    }
                }
            }
            if (ripple && move_markers) closeMarkerGaps(TrackList::Get(*st.project), ranges, range_count);
            st.collapseSelectionAt(ranges[0].start);
            const char* label = mode == 0 ? "Ripple Edit" : mode == 1 ? "Split Ranges" :
                                mode == 2 ? "Close Gap" : "Remove Ranges";
            st.pushUndo(label, label);
        });
    } AU_CATCH_ALL_RET(false)
}

// A loop is a grouped sequence of regular clips sharing the source blocks.
// Reuse existing complete repetitions so resizing never rewrites earlier edits.
bool au_clip_loop(int64_t trackId, int64_t clipId, double duration, bool convert) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* lane = st.findWaveTrack(trackId);
        auto selected = st.findClip(lane, clipId);
        if (!lane || !selected || st.recordingTake || !std::isfinite(duration) || duration > 86400.) return false;
        auto& list = TrackList::Get(*st.project);
        if (!selected->IsLoopCell() && selected->GetGroupId() >= 0) {
            st.setError("Ungroup this clip before looping it.");
            return false;
        }
        const auto group = selected->IsLoopCell() ? selected->GetGroupId() : freeGroup(list);
        std::vector<std::shared_ptr<WaveClip>> cells;
        for (const auto& c : lane->Intervals())
            if (c == selected || (c->IsLoopCell() && c->GetGroupId() == group))
                cells.emplace_back(c);
        if (convert) {
            if (!selected->IsLoopCell()) return false;
            stopStreamAndReset(st);
            return applyTrackEdit(st, [&] {
                for (auto& c : cells) c->SetGroupId(-1);
                st.pushUndo("Convert Loop to Clips", "Convert Loop");
            });
        }
        std::sort(cells.begin(), cells.end(), [](auto& a, auto& b) {
            return a->GetPlayStartTime() < b->GetPlayStartTime();
        });
        const auto source = cells.front();
        const auto frames = [lane](double t) { return std::llround(t * lane->GetRate()); };
        const auto time = [lane](long long n) { return double(n) / lane->GetRate(); };
        const auto start = frames(source->GetPlayStartTime());
        const auto period = frames(source->GetPlayEndTime()) - start;
        if (duration <= 0 || period < 1) return false;
        const auto length = frames(duration);
        if (length < period || time(start + length) > 86400. || length > period * 4096) {
            st.setError("Choose a length of one to 4,096 repeats inside the timeline.");
            return false;
        }
        for (size_t i = 0; i < cells.size(); ++i) {
            if (!requireMovable(st, *cells[i])) return false;
            const auto expected = start + static_cast<long long>(i) * period;
            const auto end = frames(cells[i]->GetPlayEndTime());
            if (frames(cells[i]->GetPlayStartTime()) != expected || end > expected + period ||
                (i + 1 < cells.size() && end != expected + period)) {
                st.setError("The repeat seams have changed. Convert this loop to individual clips first.");
                return false;
            }
        }
        if (selected->IsLoopCell() && frames(cells.back()->GetPlayEndTime()) == start + length) return true;
        for (const auto& c : lane->Intervals()) {
            if (c == selected || (c->IsLoopCell() && c->GetGroupId() == group)) continue;
            if (frames(c->GetPlayEndTime()) > start && frames(c->GetPlayStartTime()) < start + length) {
                st.setError("Another clip is in the way. Shorten the loop or move that clip first.");
                return false;
            }
        }
        const auto count = static_cast<size_t>((length + period - 1) / period);
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            for (size_t i = count; i < cells.size(); ++i) lane->RemoveInterval(cells[i]);
            for (size_t i = 0; i < count; ++i) {
                const auto a = start + static_cast<long long>(i) * period;
                const auto b = std::min(a + period, start + length);
                auto c = i < cells.size() ? cells[i] :
                    WaveClip::NewSharedFrom(*source, lane->GetSampleBlockFactory(), false, false);
                if (i >= cells.size()) {
                    c->SetCueSource({});
                    c->ShiftBy(time(a) - c->GetPlayStartTime());
                }
                if (frames(c->GetPlayEndTime()) != b) c->TrimRightTo(time(b));
                if (frames(c->GetPlayEndTime()) != b) throw std::runtime_error("The repeat no longer has enough source audio.");
                c->SetGroupId(group);
                c->SetLoopCell(true);
                if (i >= cells.size()) lane->InsertInterval(c, false);
            }
            st.pushUndo("Loop Clip", "Loop Clip");
        });
    } AU_CATCH_ALL_RET(false)
}

// Keep the head and tail as trimmed source clips. Only the 20 ms transition
// is printed. Matching group IDs link corresponding pieces across the stems.
bool au_fit_bed(const AUClipRef* refs, int count, double duration, double seam, bool preview) {
    try {
        auto& st=EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !refs || count<1 || count>128 ||
            !std::isfinite(duration) || !std::isfinite(seam) || duration<=0. || duration>86400 ||
            seam<0 || seam>=duration) return false;
        auto& list=TrackList::Get(*st.project);
        std::vector<Member> members;
        std::set<WaveTrack*> seen;
        for (int i=0;i<count;++i) {
            auto* t=st.findWaveTrack(refs[i].track_id);
            auto c=st.findClip(t,refs[i].clip_id);
            if (!c || !seen.insert(t).second || !requireMovable(st,*c)) return false;
            const double start=c->GetPlayStartTime(),end=c->GetPlayEndTime(),rate=t->GetRate();
            if (c->IsLoopCell() || start+duration>86400. || std::max(duration,end-start)>double(INT_MAX)/rate ||
                std::abs(end-start-duration)<.5/rate ||
                std::min({seam, end-start-seam, duration-seam, seam+(end-start-duration)}) < .009999 ||
                (i && (std::abs(start-members[0].start)>.51/rate || std::abs(end-members[0].end)>.51/rate))) {
                st.setError("Choose aligned, independent clips and leave 10 ms of audio at both sides of the join.");
                return false;
            }
            for (const auto& other:t->Intervals()) {
                if (other!=c && other->GetPlayEndTime()>start && other->GetPlayStartTime()<start+duration-.5/rate) {
                    st.setError("The new duration overlaps a neighboring clip.");
                    return false;
                }
            }
            members.push_back({t,c,start,end});
        }
        const auto group=freeGroup(list,3);
        const auto at=members.front().start+seam;
        auto install=[&](int64_t id,WaveTrack& t) {
            const auto it=std::find_if(members.begin(),members.end(),[&](const auto& m) {
                return static_cast<int64_t>(m.track->GetId())==id;
            });
            if (it==members.end()) {
                if (preview) { t.SetSolo(false);t.SetMute(true); }
                return;
            }
            auto c=it->clip;
            if (&t!=it->track) {
                c.reset();
                for (const auto& x:t.Intervals())
                    if (x->GetPlayStartTime()==it->start) { c=x; break; }
                if (!c) throw std::runtime_error("The source has changed.");
            }
            if (preview) {
                t.SetSolo(false);
                t.SetMute(false);
                // An imported stem is often muted while the original plays.
                // Audition only the chosen sound on the temporary track.
                for (const auto& part:t.Intervals()) part->SetClipMuted(part!=c);
            }
            const auto rate=t.GetRate();
            const int radius=std::max(1,int(std::round(rate*.01)));
            const int length=int(std::llround((it->end-it->start)*rate));
            const int n=2*radius;
            const int a=int(std::llround(seam*rate))-radius;
            const int b=int(std::llround(seam*rate)-radius+length-std::llround(duration*rate));
            if (a<0 || b<0 || a>length-n || b>length-n) throw std::runtime_error("Choose an interior seam.");
            std::vector<float> l(n),r(n),sl(n),sr(n);
            const auto sourceId=static_cast<int64_t>(it->clip->GetId());
            auto read=[&](int first,float* left,float* right) {
                if (au_clip_stem_range(id,sourceId,first,left,right,n)!=n)
                    throw std::runtime_error("Could not read the join.");
            };
            read(a,l.data(),r.data()); read(b,sl.data(),sr.data());
            for (int i=0;i<n;++i) {
                const auto blend=.5-.5*std::cos(3.141592653589793*i/(n-1));
                l[i]=float(l[i]*(1-blend)+sl[i]*blend);
                r[i]=float(r[i]*(1-blend)+sr[i]*blend);
            }
            auto tmp=WaveTrackFactory::Get(*st.project).Create(t.NChannels(),floatSample,rate);
            tmp->Append(0,reinterpret_cast<constSamplePtr>(l.data()),floatSample,n);
            if (t.NChannels()>1) tmp->Append(1,reinterpret_cast<constSamplePtr>(r.data()),floatSample,n);
            tmp->Flush();
            tmp->MoveTo(it->start+a/rate);
            auto bridge=tmp->GetClip(0);
            if (!bridge) throw std::runtime_error("Could not write the join.");
            bridge->SetName(wxT("Seam"));
            bridge->SetClipMuted(c->IsClipMuted());
            bridge->SetColorIndex(c->GetColorIndex());
            bridge->SetSourceName(c->GetSourceName());
            // The source read includes clip gain but not the live inserts.
            // Keep that rack editable through the blended middle section.
            bridge->SetStudioRack(c->GetStudioRack());
            auto tail=WaveClip::NewSharedFrom(*c,t.GetSampleBlockFactory(),false,false);
            if (a==0 || b+n>=length) throw std::runtime_error("Leave audio before and after the transition.");
            tail->TrimLeftTo(it->start+(b+n)/rate);
            tail->ShiftBy((a-b)/rate);
            c->TrimRightTo(it->start+a/rate);
            c->SetGroupId(count>1?group:-1);
            bridge->SetGroupId(count>1?group+1:-1);
            tail->SetGroupId(count>1?group+2:-1);
            t.InsertInterval(bridge,true);
            t.InsertInterval(tail,false);
        };
        if (preview) return previewTrackChanges(std::max(members.front().start,at-1.5),
                                              std::min(members.front().start+duration,at+1.5),install);
        stopStreamAndReset(st);
        return applyTrackEdit(st,[&] {
            for (const auto& m:members) install(static_cast<int64_t>(m.track->GetId()),*m.track);
            auto* marker=LabelTrack::Create(list,wxT("Arrangement"));
            marker->AddLabel(SelectedRegion(at,at),wxT("Seam"));
            st.collapseSelectionAt(at);
            st.pushUndo("Fit to Duration","Fit to Duration");
        });
    } AU_CATCH_ALL_RET(false)
}

// Orders and frame positions are from the rendered lane, not the original
// source handles. Only explicitly declared gaps can be dropped. Restore all
// cuts as one edit so a long interview doesn't create an undo state per cut.
bool au_restore_rendered_layout(int64_t id, const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* lane = st.findWaveTrack(id);
        if (!lane || !json || st.recordingTake || lane->GetRate() != 48000) return false;
        const auto rows = QJsonDocument::fromJson(QByteArray(json));
        if (!rows.isArray()) return false;
        const auto clips = rows.array();
        if (clips.isEmpty()) return true;
        auto intervals = lane->Intervals();
        auto iter = intervals.begin();
        if (iter == intervals.end()) return false;
        const auto source = *iter;
        if (++iter != intervals.end() || source->GetPlayStartSample() != 0 || source->IsTimeLocked()) return false;
        const auto total = source->GetPlayEndSample().as_long_long();
        std::map<qint64,QJsonObject> regions;
        std::set<qint64> cuts;
        qint64 cursor = 0;
        for (const auto& value : clips) {
            const auto c = value.toObject();
            const auto at = c["at"].toInteger(-1), frames = c["frames"].toInteger(-1);
            if (at < cursor || frames <= 0 || at >= total || frames > total-at) {
                st.setError("The clip layout doesn't match the rendered track.");
                return false;
            }
            if (at) cuts.insert(at);
            cursor = at + frames;
            if (cursor < total) cuts.insert(cursor);
            regions.emplace(at,c);
        }
        if (cursor != total) {
            st.setError("The clip layout ends before the audio.");
            return false;
        }
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            for (auto at : cuts) {
                const auto pair = lane->SplitAt(at / 48000.);
                if (!pair.first || !pair.second) throw std::runtime_error("Could not split the rendered track.");
            }
            std::vector<std::shared_ptr<WaveClip>> gaps;
            for (const auto& c : lane->Intervals()) {
                const auto at = c->GetPlayStartSample().as_long_long();
                const auto it = regions.find(at);
                if (it == regions.end()) { gaps.push_back(c); continue; }
                const auto& item = it->second;
                if (c->GetPlayEndSample().as_long_long() - at != item["frames"].toInteger())
                    throw std::runtime_error("Could not restore a clip boundary.");
                const auto color = item["color"].toInt(-1);
                if (color >= 0 && color < 10) c->SetColorIndex(color + 1);
                const auto label = item["label"].toString();
                if (!label.trimmed().isEmpty()) c->SetName(wxString::FromUTF8(label.toUtf8().constData()));
                c->SetSourceName(wxString::FromUTF8(item["sourceName"].toString().toUtf8().constData()));
                if (item.contains("clipRack")) {
                    auto json=QJsonDocument(item["clipRack"].toObject()).toJson(QJsonDocument::Compact).toStdString();
                    if (!validStudioInserts(json,lane->GetRate())) throw std::runtime_error("Invalid clip effects.");
                    c->SetStudioRack(utf8ToWx(json));
                }
                c->SetClipMuted(item["muted"].toBool());
                c->SetTimeLocked(item["locked"].toBool());
                const auto group = item["group"].toInteger(-1);
                if (group >= 1) {
                    c->SetGroupId(group);
                    c->SetLoopCell(item["loopCell"].toBool());
                }
                regions.erase(it);
            }
            if (!regions.empty()) throw std::runtime_error("A clip boundary is missing.");
            for (auto& gap : gaps) lane->RemoveInterval(gap);
            st.pushUndo("Restored Clip Layout", "Restore Clips");
        });
    } AU_CATCH_ALL_RET(false)
}
