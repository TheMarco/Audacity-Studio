/**********************************************************************

  Audacity: A Digital Audio Editor

  WaveTrack.cpp

  Dominic Mazzoni

*******************************************************************//**

\class WaveTrack
\brief A Track that contains audio waveform data.

*//****************************************************************//**

\class WaveTrack::Location
\brief Used only by WaveTrack, a special way to hold location that
can accommodate merged regions.

*//****************************************************************/

/*!
@class WaveTrackFactory
@brief Used to create or clone a WaveTrack, with appropriate context
from the project that will own the track.
*/

#include "WaveTrack.h"
#include <iomanip>
#include <sstream>

#include "WaveClip.h"

#include <wx/defs.h>
#include <wx/debug.h>
#include <wx/log.h>

#include <algorithm>
#include <float.h>
#include <math.h>
#include <numeric>
#include <optional>
#include <type_traits>
#include <unordered_set>

#include "au3-math/float_cast.h"

#include "au3-stretching-sequence/AudioSegmentSampleView.h"
#include "au3-track/ChannelAttachments.h"
#include "au3-stretching-sequence/ClipTimeAndPitchSource.h"
#include "au3-mixer/Envelope.h"
#include "Sequence.h"
#include "au3-time-and-pitch/StaffPadTimeAndPitch.h"

#include "au3-stretching-sequence/TempoChange.h"
#include "au3-project/Project.h"
#include "au3-project-rate/ProjectRate.h"
#include "SampleBlock.h"

#include "au3-basic-ui/BasicUI.h"
#include "au3-preferences/Prefs.h"
#include "au3-project-rate/QualitySettings.h"
#include "au3-track/TimeWarper.h"

#include "au3-exceptions/InconsistencyException.h"

#include <cmath>

using std::max;

namespace {
void CopyStudioSettings(WaveClip& dst, const WaveClip& src)
{
    dst.SetClipMuted(src.IsClipMuted());
    dst.SetTimeLocked(src.IsTimeLocked());
    dst.SetColorIndex(src.GetColorIndex());
    dst.SetStudioRack(src.GetStudioRack());
    dst.SetGroupId(src.GetGroupId());
    dst.SetSourceName(src.GetSourceName());
}

// The archive is still the original recording. Only its placement in the
// destination changes. Never let a pass overwrite newly rendered samples.
WaveClip::TakeAnchor RebaseTake(const WaveClip& src, const WaveClip& dst,
                                WaveClip::TakeAnchor anchor, bool rendered)
{
    const auto length = dst.GetSequence(0)->GetNumSamples().as_long_long();
    const double time = src.GetSequenceStartTime() + src.SamplesToTime(std::max(0LL, anchor.start));
    const double start = (time - dst.GetSequenceStartTime()) * dst.GetRate() / dst.GetStretchRatio();
    if (rendered || anchor.start < 0 || anchor.frames <= 0 || start < -.5 || start > length + .5)
        anchor.detached = true;
    anchor.start = std::llround(std::clamp(start, 0., double(length)));
    if (anchor.frames > length - anchor.start) anchor.detached = true;
    return anchor;
}

/*!
 * @post result: `result->GetStretchRatio() == 1`
 */
WaveTrack::IntervalHolder GetRenderedCopy(
    const WaveTrack::IntervalHolder& pInterval,
    const std::function<void(double)>& reportProgress,
    const SampleBlockFactoryPtr& factory, sampleFormat format)
{
    auto& interval = *pInterval;
    using Interval = WaveTrack::Interval;
    if (!interval.HasPitchOrSpeed()) {
        return pInterval;
    }

    const auto dst = WaveClip::NewShared(interval.NChannels(), factory, format, interval.GetRate());

    const auto originalPlayStartTime = interval.GetPlayStartTime();
    const auto originalPlayEndTime = interval.GetPlayEndTime();
    const auto originalTrimLeft = interval.GetTrimLeft();
    const auto originalTrimRight = interval.GetTrimRight();
    const auto stretchRatio = interval.GetStretchRatio();

    auto success = false;
    Finally Do { [&] {
            if (!success) {
                interval.SetTrimLeft(originalTrimLeft);
                interval.SetTrimRight(originalTrimRight);
            }
        } };

    // Leave 1 second of raw, unstretched audio before and after visible region
    // to give the algorithm a chance to be in a steady state when reaching the
    // play boundaries.
    // Work with the actual trim durations. A tempo change can put the
    // sequence offset between samples, so subtracting it from a snapped
    // timeline boundary can produce a negative source sample index.
    interval.SetTrimLeft(originalTrimLeft - stretchRatio);
    interval.SetTrimRight(originalTrimRight - stretchRatio);
    const auto tmpPlayStartTime = interval.GetPlayStartTime();

    constexpr auto sourceDurationToDiscard = 0.;
    constexpr auto blockSize = 1024;
    const auto numChannels = interval.NChannels();
    ClipTimeAndPitchSource stretcherSource { interval, sourceDurationToDiscard,
                                             PlaybackDirection::forward };
    TimeAndPitchInterface::Parameters params;
    params.timeRatio = stretchRatio;
    params.pitchRatio = std::pow(2., interval.GetCentShift() / 1200.);
    params.preserveFormants
        =interval.GetPitchAndSpeedPreset() == PitchAndSpeedPreset::OptimizeForVoice;
    StaffPadTimeAndPitch stretcher { interval.GetRate(), numChannels,
                                     stretcherSource, std::move(params) };

    // The displayed boundaries are quantized separately to the track grid.
    // Truncating raw samples times ratio can shorten the rendered clip and
    // leave a one-frame gap when an effect (e.g. Reverse) moves it.
    const auto totalNumOutSamples = sampleCount {
        std::llround(interval.GetPlayDuration() * interval.GetRate()) };

    sampleCount numOutSamples { 0 };
    AudioContainer container(blockSize, numChannels);

    while (numOutSamples < totalNumOutSamples)
    {
        const auto numSamplesToGet
            =limitSampleBufferSize(blockSize, totalNumOutSamples - numOutSamples);
        stretcher.GetSamples(container.Get(), numSamplesToGet);
        constSamplePtr data[2];
        data[0] = reinterpret_cast<constSamplePtr>(container.Get()[0]);
        if (interval.NChannels() == 2) {
            data[1] = reinterpret_cast<constSamplePtr>(container.Get()[1]);
        }
        dst->Append(data, floatSample, numSamplesToGet, 1, widestSampleFormat);
        numOutSamples += numSamplesToGet;
        if (reportProgress) {
            reportProgress(
                numOutSamples.as_double() / totalNumOutSamples.as_double());
        }
    }
    dst->Flush();

    // Now we're all like `this` except unstretched. We can clear leading and
    // trailing, stretching transient parts.
    dst->SetPlayStartTime(tmpPlayStartTime);
    dst->ClearLeft(originalPlayStartTime);
    dst->ClearRight(originalPlayEndTime);

    // We don't preserve cutlines but the relevant part of the envelope.
    auto dstEnvelope = std::make_unique<Envelope>(interval.GetEnvelope());
    const auto samplePeriod = 1. / interval.GetRate();
    dstEnvelope->CollapseRegion(
        originalPlayEndTime, interval.GetSequenceEndTime() + samplePeriod, samplePeriod);
    // CollapseRegion takes absolute times. A trimmed clip moved toward the
    // start of the project can have a negative sequence offset. Leaving that
    // hidden prefix in the envelope moves its points beyond the new audio.
    dstEnvelope->CollapseRegion(dstEnvelope->GetOffset(), originalPlayStartTime, samplePeriod);
    dstEnvelope->SetOffset(originalPlayStartTime);
    dst->SetEnvelope(move(dstEnvelope));
    CopyStudioSettings(*dst, interval);
    dst->SetLoopCell(interval.IsLoopCell());
    dst->SetTransitionShape(interval.TransitionShape());
    dst->SetCueSource(interval.CueSource());
    for (const auto& take : interval.StudioTakes()) {
        auto copy = WaveClip::NewSharedFrom(*take, factory, false, true);
        copy->SetStudioAnchor(RebaseTake(interval, *dst, take->StudioAnchor(), true));
        dst->StudioTakes().push_back(std::move(copy));
    }

    success = true;

    assert(!dst->HasPitchOrSpeed());
    return dst;
}
}

std::shared_ptr<const WaveTrack::Interval>
WaveTrack::GetNextInterval(const Interval& interval, PlaybackDirection searchDirection) const
{
    std::shared_ptr<const Interval> result;
    auto bestMatchTime = searchDirection == PlaybackDirection::forward
                         ? std::numeric_limits<double>::max()
                         : std::numeric_limits<double>::lowest();

    for (const auto& other : Intervals()) {
        if ((searchDirection == PlaybackDirection::forward
             && (other->Start() > interval.Start() && other->Start() < bestMatchTime))
            ||
            (searchDirection == PlaybackDirection::backward
             && (other->Start() < interval.Start() && other->Start() > bestMatchTime))) {
            result = other;
            bestMatchTime = other->Start();
        }
    }
    return result;
}

WaveTrack::IntervalHolder WaveTrack::GetNextInterval(
    const Interval& interval, PlaybackDirection searchDirection)
{
    return std::const_pointer_cast<Interval>(
        std::as_const(*this).GetNextInterval(interval, searchDirection));
}

WaveTrack::IntervalHolder WaveTrack::GetIntervalAtTime(double t)
{
    IntervalHolder result;
    for (const auto& interval : Intervals()) {
        if (interval->WithinPlayRegion(t)) {
            return interval;
        }
    }
    return nullptr;
}

namespace {
struct WaveTrackData : ClientData::Cloneable<> {
    WaveTrackData() = default;
    WaveTrackData(const WaveTrackData&);
    WaveTrackData& operator=(const WaveTrackData&) = delete;
    ~WaveTrackData() override;
    std::unique_ptr<ClientData::Cloneable<> > Clone() const override;

    static WaveTrackData& Get(WaveTrack& track);
    static const WaveTrackData& Get(const WaveTrack& track);

    double GetOrigin() const;
    void SetOrigin(double origin);

    sampleFormat GetSampleFormat() const;
    void SetSampleFormat(sampleFormat format);

    float GetVolume() const;
    void SetVolume(float value);
    float GetPan() const;
    void SetPan(float value);
    WaveTrack::GainLane duck;
    wxString voiceKey;
    double extraTail{};
    wxString route;

    int GetRate() const;
    void SetRate(int value);

private:
    //! Atomic because it may be read by worker threads in playback
    std::atomic<float> mGain{ 1.0f };
    //! Atomic because it may be read by worker threads in playback
    std::atomic<float> mPan{ 0.0f };

    int mRate{ 44100 };
    double mOrigin{ 0.0 };
    sampleFormat mFormat { floatSample };
};

static const ChannelGroup::Attachments::RegisteredFactory
    waveTrackDataFactory{
    [](auto&) { return std::make_unique<WaveTrackData>(); } };

//! Copy can't be generated by default because of atomic members
WaveTrackData::WaveTrackData(const WaveTrackData& other)
{
    SetVolume(other.GetVolume());
    SetPan(other.GetPan());
    mRate = other.mRate;
    mOrigin = other.mOrigin;
    mFormat = other.mFormat;
    duck = other.duck;
    voiceKey = other.voiceKey;
    extraTail = other.extraTail;
    route = other.route;
}

WaveTrackData::~WaveTrackData() = default;

std::unique_ptr<ClientData::Cloneable<> > WaveTrackData::Clone() const
{
    return std::make_unique<WaveTrackData>(*this);
}

WaveTrackData& WaveTrackData::Get(WaveTrack& track)
{
    return track.Attachments::Get<WaveTrackData>(waveTrackDataFactory);
}

const WaveTrackData& WaveTrackData::Get(const WaveTrack& track)
{
    return Get(const_cast<WaveTrack&>(track));
}

double WaveTrackData::GetOrigin() const
{
    return mOrigin;
}

void WaveTrackData::SetOrigin(double origin)
{
    mOrigin = origin;
}

sampleFormat WaveTrackData::GetSampleFormat() const
{
    return mFormat;
}

void WaveTrackData::SetSampleFormat(sampleFormat format)
{
    mFormat = format;
}

float WaveTrackData::GetVolume() const
{
    return mGain.load(std::memory_order_relaxed);
}

void WaveTrackData::SetVolume(float value)
{
    mGain.store(value, std::memory_order_relaxed);
}

float WaveTrackData::GetPan() const
{
    return mPan.load(std::memory_order_relaxed);
}

void WaveTrackData::SetPan(float value)
{
    mPan.store(value, std::memory_order_relaxed);
}

int WaveTrackData::GetRate() const
{
    return mRate;
}

void WaveTrackData::SetRate(int value)
{
    mRate = value;
}

namespace {
bool AreAligned(const WaveTrack::IntervalConstHolders& a,
                const WaveTrack::IntervalConstHolders& b)
{
    if (a.size() != b.size()) {
        return false;
    }

    const auto compare = [](const auto& a, const auto& b) {
        // clips are aligned if both sequence start/end
        // points and play start/end points of the first clip match
        // the corresponding points of the other clip
        return a->GetPlayStartTime() == b->GetPlayStartTime()
               && a->GetSequenceStartTime() == b->GetSequenceStartTime()
               && a->GetPlayEndTime() == b->GetPlayEndTime()
               && a->GetSequenceEndTime() == b->GetSequenceEndTime();
    };

    return std::mismatch(a.begin(), a.end(), b.begin(), compare).first == a.end();
}
}

//Handles possible future file values
Track::LinkType ToLinkType(int value)
{
    if (value < 0) {
        return Track::LinkType::None;
    } else if (value > 3) {
        return Track::LinkType::Group;
    }
    return static_cast<Track::LinkType>(value);
}
}

double WaveTrack::ProjectNyquistFrequency(const AudacityProject& project)
{
    auto& tracks = TrackList::Get(project);
    return std::max(ProjectRate::Get(project).GetRate(),
                    tracks.Any<const WaveTrack>().max(&WaveTrack::GetRate))
           / 2.0;
}

static auto DefaultName = TranslatableString("wave-track", "Audio");

WaveChannel::WaveChannel(WaveTrack& owner)
    : mOwner{owner}
{
}

WaveChannel::~WaveChannel() = default;

wxString WaveTrack::GetDefaultAudioTrackNamePreference()
{
    const auto name = AudioTrackNameSetting.ReadWithDefault(L"");

    if (name.empty() || (name == au3::qtToWx(DefaultName.msgid()))) {
        // When nothing was specified,
        // the default-default is whatever translation of...
        /*: The default name for an audio track. */
        return DefaultName.Translation();
    } else {
        return name;
    }
}

static ProjectFileIORegistry::ObjectReaderEntry readerEntry{
    "wavetrack",
    WaveTrack::New
};

std::shared_ptr<WaveTrack> WaveTrackFactory::Create() const
{
    return Create(QualitySettings::SampleFormatChoice(), mRate.GetRate());
}

std::shared_ptr<WaveTrack> WaveTrackFactory::DoCreate(size_t nChannels,
                                                      sampleFormat format, double rate) const
{
    auto result = std::make_shared<WaveTrack>(
        WaveTrack::CreateToken {}, mpFactory, format, rate);
    // Set the number of channels correctly before building all channel
    // attachments
    if (nChannels > 1) {
        result->CreateRight();
    }
    // Only after make_shared returns, can weak_from_this be used, which
    // attached object factories may need
    result->AttachedTrackObjects::BuildAll();
    return result;
}

std::shared_ptr<WaveTrack> WaveTrackFactory::Create(sampleFormat format, double rate) const
{
    return DoCreate(1, format, rate);
}

WaveTrack::Holder WaveTrackFactory::Create(size_t nChannels) const
{
    assert(nChannels > 0);
    assert(nChannels <= 2);
    return Create(nChannels, QualitySettings::SampleFormatChoice(), mRate.GetRate());
}

TrackListHolder WaveTrackFactory::CreateMany(size_t nChannels) const
{
    return CreateMany(nChannels,
                      QualitySettings::SampleFormatChoice(), mRate.GetRate());
}

void WaveTrack::MergeChannelAttachments(WaveTrack&& other)
{
    this->AttachedTrackObjects::ForCorresponding(other,
                                                 [this](TrackAttachment* pLeft, TrackAttachment* pRight){
        // Precondition of callback from ClientData::Site
        assert(pLeft && pRight);
        const auto pLeftAttachments
            =dynamic_cast<ChannelAttachmentsBase*>(pLeft);
        const auto pRightAttachments
            =dynamic_cast<ChannelAttachmentsBase*>(pRight);
        // They should have come from the same factory of channel attachments
        assert((pLeftAttachments == nullptr) == (pRightAttachments == nullptr));
        if (pLeftAttachments) {
            // First fixup the back-pointers from channel views to their track
            pRightAttachments->Reparent(shared_from_this());
            // Then "steal" them
            pLeftAttachments->MakeStereo(shared_from_this(),
                                         std::move(*pRightAttachments));
        }
    });
}

//! Erase all attachments for a given index
void WaveTrack::EraseChannelAttachments(size_t ii)
{
    this->AttachedTrackObjects::ForEach(
        [this, ii](TrackAttachment& attachment){
        if (const auto pAttachments
                =dynamic_cast<ChannelAttachmentsBase*>(&attachment)) {
            pAttachments->Erase(shared_from_this(), ii);
        }
    });
}

WaveTrack::Holder WaveTrackFactory::Create(size_t nChannels, sampleFormat format, double rate) const
{
    assert(nChannels > 0);
    assert(nChannels <= 2);
    return CreateMany(nChannels, format, rate)->DetachFirst()
           ->SharedPointer<WaveTrack>();
}

TrackListHolder WaveTrackFactory::CreateMany(size_t nChannels, sampleFormat format, double rate) const
{
    // There are some cases where more than two channels are requested
    if (nChannels == 2) {
        return TrackList::Temporary(nullptr, DoCreate(nChannels, format, rate));
    }
    auto result = TrackList::Temporary(nullptr);
    while (nChannels--) {
        result->Add(DoCreate(1, format, rate));
    }
    return result;
}

WaveTrack::Holder WaveTrackFactory::Create(size_t nChannels, const WaveTrack& proto) const
{
    return proto.EmptyCopy(nChannels, mpFactory);
}

WaveTrack* WaveTrack::New(AudacityProject& project)
{
    auto& trackFactory = WaveTrackFactory::Get(project);
    auto& tracks = TrackList::Get(project);
    auto result = tracks.Add(trackFactory.Create());
    return result;
}

WaveTrack::WaveTrack(CreateToken&&, const SampleBlockFactoryPtr& pFactory,
                     sampleFormat format, double rate)
    : mpFactory(pFactory)
    , mChannel(*this)
{
    WaveTrackData::Get(*this).SetSampleFormat(format);
    DoSetRate(static_cast<int>(rate));
}

auto WaveTrack::Create(
    const SampleBlockFactoryPtr& pFactory, sampleFormat format, double rate)
-> Holder
{
    auto result
        =std::make_shared<WaveTrack>(CreateToken {}, pFactory, format, rate);
    // Only after make_shared returns, can weak_from_this be used, which
    // attached object factories may need
    // (but this is anyway just the factory for unit test purposes)
    result->AttachedTrackObjects::BuildAll();
    return result;
}

void WaveTrack::CopyClips(WaveClipHolders& clips,
                          SampleBlockFactoryPtr pFactory, const WaveClipHolders& orig, bool backup)
{
    for (const auto& clip : orig) {
        InsertClip(
            clips, WaveClip::NewSharedFrom(*clip, pFactory, true, backup), false,
            backup, false);
    }
}

size_t WaveChannel::NChannels() const
{
    return 1;
}

size_t WaveTrack::NChannels() const
{
    return mRightChannel.has_value() ? 2 : 1;
}

AudioGraph::ChannelType WaveChannel::GetChannelType() const
{
    if (GetTrack().Channels().size() == 1) {
        return AudioGraph::MonoChannel;
    } else if (GetChannelIndex() == 0) {
        return AudioGraph::LeftChannel;
    } else {
        // TODO: more-than-two-channels
        return AudioGraph::RightChannel;
    }
}

AudioGraph::ChannelType WaveTrack::GetChannelType() const
{
    // Not quite meaningful but preserving old behavior
    return (*Channels().begin())->WaveChannel::GetChannelType();
}

// Copy the track metadata but not the contents.
void WaveTrack::Init(const WaveTrack& orig)
{
    WritableSampleTrack::Init(orig);
    mpFactory = orig.mpFactory;
}

WaveTrack::~WaveTrack()
{
}

/*! @excsafety{No-fail} */
void WaveTrack::MoveTo(double origin)
{
    double delta = origin - GetStartTime();
    for (const auto& pInterval : Intervals()) {
        // assume No-fail-guarantee
        pInterval->ShiftBy(delta);
    }
    WaveTrackData::Get(*this).SetOrigin(origin);
}

/*! @excsafety{No-fail} */
void WaveTrack::ShiftBy(double t0, double delta)
{
    for (const auto& pInterval : Intervals()) { // assume No-fail-guarantee
        if (pInterval->Start() >= t0) {
            pInterval->ShiftBy(delta);
        }
    }
    const auto origin = WaveTrackData::Get(*this).GetOrigin();
    if (t0 <= origin) {
        const auto offset = t0 >= 0 ? delta : t0 + delta;
        WaveTrackData::Get(*this).SetOrigin(origin + offset);
    }
}

auto WaveTrack::DuplicateWithOtherTempo(double newTempo) const -> Holder
{
    const auto srcCopy = Duplicate();
    ::DoProjectTempoChange(*srcCopy, newTempo);
    return std::static_pointer_cast<WaveTrack>(srcCopy);
}

bool WaveTrack::LinkConsistencyFix(const bool doFix)
{
    // This implies satisfaction of the precondition of SetRate()
    assert(!doFix || IsLeader());

    auto err = !WritableSampleTrack::LinkConsistencyFix(doFix);

    auto linkType = GetLinkType();
    if (linkType != LinkType::None) {
        auto next = *TrackList::Channels(this).first.advance(1);
        if (next == nullptr) {
            //next track is absent or not a wave track, fix and report error
            if (doFix) {
                wxLogWarning(L"Missing right track. Removing link from left wave track %s.", GetName());
                SetLinkType(linkType = LinkType::None);
            }
            err = true;
        } else if (doFix) {
            // non-error upgrades happen here
            if (!AreAligned(SortedClipArray(), next->SortedClipArray())
                || !RateConsistencyCheck() || !FormatConsistencyCheck()) {
                SetLinkType(linkType = LinkType::None);
            } else {
                SetLinkType(linkType = LinkType::Aligned);
            }
        }
    }
    if (doFix) {
        // More non-error upgrading
        // Set the common channel group rate from the unzipped leader's rate
        if (mLegacyRate > 0) {
            WaveTrack* next{};
            if (linkType != LinkType::None) {
                next = *TrackList::Channels(this).first.advance(1);
            }
            SetRate(mLegacyRate);
            mLegacyRate = 0;
            if (next && next->mLegacyRate > 0) {
                next->SetRate(next->mLegacyRate);
                next->mLegacyRate = 0;
            }
            if (mLegacyFormat != undefinedSample) {
                WaveTrackData::Get(*this).SetSampleFormat(mLegacyFormat);
            }
            if (next && next->mLegacyFormat != undefinedSample) {
                WaveTrackData::Get(*next).SetSampleFormat(mLegacyFormat);
            }
        }
        if (linkType != LinkType::None) {
            // Make a real wide wave track from two deserialized narrow tracks
            ZipClips();
        }
        if (mStudioRender) {
            if (mStudioRender->NChannels() != NChannels() || mStudioRender->GetSequenceSamplesCount() == 0)
                mStudioRender.reset();
            else SetStudioRender(mStudioRender);
        }
    }
    return !err;
}

static const Track::TypeInfo& typeInfo()
{
    static const Track::TypeInfo info{
        { "wave", "wave", TranslatableString("wave-track", "Wave Track") },
        true, &WritableSampleTrack::ClassTypeInfo() };
    return info;
}

auto WaveTrack::GetTypeInfo() const -> const TypeInfo&
{
    return typeInfo();
}

auto WaveTrack::ClassTypeInfo() -> const TypeInfo&
{
    return typeInfo();
}

Track::Holder WaveTrack::PasteInto(
    AudacityProject& project, TrackList& list) const
{
    auto& trackFactory = WaveTrackFactory::Get(project);
    auto& pSampleBlockFactory = trackFactory.GetSampleBlockFactory();
    auto pFirstTrack = EmptyCopy(pSampleBlockFactory);
    constexpr bool moveClips = false;
    list.Add(pFirstTrack->SharedPointer());
    pFirstTrack->Paste(0.0, *this, moveClips);
    return pFirstTrack->SharedPointer();
}

size_t WaveTrack::NIntervals() const
{
    return NarrowClips().size();
}

auto WaveTrack::GetClip(size_t iInterval) -> IntervalHolder
{
    return std::static_pointer_cast<Interval>(DoGetInterval(iInterval));
}

auto WaveTrack::GetClip(size_t iInterval) const -> IntervalConstHolder
{
    return const_cast<WaveTrack&>(*this).GetClip(iInterval);
}

std::shared_ptr<WideChannelGroupInterval>
WaveTrack::DoGetInterval(size_t iInterval)
{
    if (iInterval < NIntervals()) {
        return mClips[iInterval];
    }
    return {};
}

bool WaveTrack::HasClipNamed(const wxString& name) const
{
    auto clips = Intervals();
    return std::any_of(clips.begin(), clips.end(),
                       [&](const auto& pClip){ return pClip->GetName() == name; });
}

std::shared_ptr<::Channel> WaveTrack::DoGetChannel(size_t iChannel)
{
    auto nChannels = NChannels();
    if (iChannel >= nChannels) {
        return {};
    }
    // TODO: more-than-two-channels
    ::Channel& aliased = (iChannel == 0)
                         ? mChannel
                         : *mRightChannel;
    // Use aliasing constructor of std::shared_ptr
    return { shared_from_this(), &aliased };
}

ChannelGroup& WaveChannel::DoGetChannelGroup() const
{
    return mOwner;
}

std::shared_ptr<WaveClipChannel>
WaveChannel::GetInterval(size_t iInterval)
{
    return
        ::Channel::GetInterval<WaveClipChannel>(iInterval);
}

std::shared_ptr<const WaveClipChannel>
WaveChannel::GetInterval(size_t iInterval) const
{
    return
        ::Channel::GetInterval<const WaveClipChannel>(iInterval);
}

IteratorRange<Channel::IntervalIterator<WaveClipChannel> >
WaveChannel::Intervals() { return ::Channel::Intervals<WaveClipChannel>(); }

IteratorRange<Channel::IntervalIterator<const WaveClipChannel> >
WaveChannel::Intervals() const
{
    return ::Channel::Intervals<const WaveClipChannel>();
}

WaveClipHolders& WaveTrack::NarrowClips()
{
    return mClips;
}

const WaveClipHolders& WaveTrack::NarrowClips() const
{
    return mClips;
}

Track::Holder WaveTrack::Clone(bool backup) const
{
    auto newTrack = EmptyCopy(NChannels());
    if (backup) {
        //Init-time rate and format should be preserved as initialization
        //phase is not yet completed for that track.
        newTrack->mLegacyFormat = mLegacyFormat;
        newTrack->mLegacyRate = mLegacyRate;
    }
    newTrack->CopyClips(newTrack->mClips,
                        newTrack->mpFactory, this->mClips, backup);
    if (backup && mStudioRender) newTrack->SetStudioRender(mStudioRender);
    return newTrack;
}

wxString WaveTrack::MakeClipCopyName(const wxString& originalName) const
{
    auto name = originalName;
    for (auto i = 1;; ++i) {
        if (!HasClipNamed(name)) {
            return name;
        }
        //: Template for clip name generation on copy-paste
        name = TranslatableString("wave-track", "%1.%2", "clip name template").arg(originalName).arg(i).Translation();
    }
}

wxString WaveTrack::MakeNewClipName() const
{
    for (auto i = 1;; ++i) {
        //: Template for clip name generation on inserting new empty clip
        auto name = TranslatableString("wave-track", "%1.%2", "clip name template").arg(GetName()).arg(i).Translation();
        if (!HasClipNamed(name)) {
            return name;
        }
    }
}

double WaveChannel::GetRate() const
{
    return GetTrack().GetRate();
}

double WaveTrack::GetRate() const
{
    return WaveTrackData::Get(*this).GetRate();
}

void WaveTrack::SetRate(double newRate)
{
    assert(newRate > 0);
    newRate = std::max(1.0, newRate);
    DoSetRate(newRate);

    for (const auto& clip : Intervals()) {
        clip->SetRate(newRate);
    }
}

void WaveTrack::DoSetRate(double newRate)
{
    auto& data = WaveTrackData::Get(*this);
    data.SetRate(static_cast<int>(newRate));
}

float WaveTrack::GetVolume() const
{
    return WaveTrackData::Get(*this).GetVolume();
}

void WaveTrack::DoSetVolume(float value)
{
    WaveTrackData::Get(*this).SetVolume(value);
}

void WaveTrack::SetVolume(float newVolume)
{
    if (GetVolume() != newVolume) {
        DoSetVolume(newVolume);
        Notify(true);
    }
}

float WaveTrack::GetPan() const
{
    return WaveTrackData::Get(*this).GetPan();
}

double WaveTrack::StudioTail() const
{
    return WaveTrackData::Get(*this).extraTail;
}

void WaveTrack::SetStudioTail(double seconds)
{
    WaveTrackData::Get(*this).extraTail = seconds;
}

double WaveTrack::StudioOutputEnd() const
{
    if (mStudioRender) return mStudioRender->GetPlayEndTime();
    double end = 0;
    for (const auto& clip : Intervals()) {
        if (!clip->IsClipMuted()) end = std::max(end, clip->GetPlayEndTime());
    }
    return end > 0 ? SnapToSample(end + StudioTail()) : 0;
}

const wxString& WaveTrack::StudioVoiceKey() const
{
    return WaveTrackData::Get(*this).voiceKey;
}

void WaveTrack::SetStudioVoiceKey(wxString value)
{
    WaveTrackData::Get(*this).voiceKey = std::move(value);
}

const wxString& WaveTrack::StudioRoute() const
{
    return WaveTrackData::Get(*this).route;
}

void WaveTrack::SetStudioRoute(wxString value)
{
    WaveTrackData::Get(*this).route = std::move(value);
}

const WaveTrack::GainLane& WaveTrack::GetDuck() const
{
    return WaveTrackData::Get(*this).duck;
}

void WaveTrack::SetDuck(GainLane value)
{
    WaveTrackData::Get(*this).duck = std::move(value);
}

void WaveTrack::DoSetPan(float value)
{
    WaveTrackData::Get(*this).SetPan(value);
}

void WaveTrack::SetPan(float newPan)
{
    if (newPan > 1.0) {
        newPan = 1.0;
    } else if (newPan < -1.0) {
        newPan = -1.0;
    }

    if (GetPan() != newPan) {
        DoSetPan(newPan);
        Notify(true);
    }
}

float WaveChannel::GetChannelVolume(int channel) const
{
    return GetTrack().GetChannelVolume(channel);
}

float WaveChannel::GetVolume() const
{
    return GetTrack().GetVolume();
}

float WaveTrack::GetChannelVolume(int channel) const
{
    // channel is not necessarily less than the channel group width but
    // a mono track might pan differently according to that
    float left = 1.0;
    float right = 1.0;

    const auto pan = GetPan();
    if (pan < 0) {
        right = (pan + 1.0);
    } else if (pan > 0) {
        left = 1.0 - pan;
    }

    const auto volume = GetVolume();
    if ((channel % 2) == 0) {
        return left * volume;
    } else {
        return right * volume;
    }
}

sampleCount WaveTrack::GetVisibleSampleCount() const
{
    sampleCount result{ 0 };

    for (const auto& clip : Intervals()) {
        result += clip->GetVisibleSampleCount();
    }

    return result;
}

sampleFormat WaveTrack::GetSampleFormat() const
{
    return WaveTrackData::Get(*this).GetSampleFormat();
}

/*! @excsafety{Weak} -- Might complete on only some clips */
void WaveTrack::ConvertToSampleFormat(sampleFormat format,
                                      const std::function<void(size_t)>& progressReport)
{
    for (const auto& pClip : Intervals()) {
        pClip->ConvertToSampleFormat(format, progressReport);
    }
    WaveTrackData::Get(*this).SetSampleFormat(format);
}

bool WaveTrack::IsEmpty() const
{
    return mClips.empty();
}

bool WaveTrack::IsEmpty(double t0, double t1) const
{
    if (t0 > t1) {
        return true;
    }

    //wxPrintf("Searching for overlap in %.6f...%.6f\n", t0, t1);
    for (const auto& clip : Intervals()) {
        if (clip->IntersectsPlayRegion(t0, t1)) {
            //wxPrintf("Overlapping clip: %.6f...%.6f\n",
            //       clip->GetStartTime(),
            //       clip->GetEndTime());
            // We found a clip that overlaps this region
            return false;
        }
    }
    //wxPrintf("No overlap found\n");

    // Otherwise, no clips overlap this region
    return true;
}

Track::Holder WaveTrack::Cut(double t0, double t1, bool moveClips)
{
    if (t1 < t0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    auto result = Copy(t0, t1);
    Clear(t0, t1, moveClips);
    return result;
}

/*! @excsafety{Strong} */
auto WaveTrack::SplitCut(double t0, double t1) -> Holder
{
    if (t1 < t0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    // SplitCut is the same as 'Copy', then 'SplitDelete'
    auto result = Copy(t0, t1);
    SplitDelete(t0, t1);
    return std::static_pointer_cast<WaveTrack>(result);
}

//Trim trims within a clip, rather than trimming everything.
//If a bound is outside a clip, it trims everything.
/*! @excsafety{Weak} */
void WaveTrack::Trim(double t0, double t1)
{
    if (t0 >= t1) {
        return;
    }

    bool inside0 = false;
    bool inside1 = false;

    for (const auto& clip : Intervals()) {
        if (t1 > clip->GetPlayStartTime() && t1 < clip->GetPlayEndTime()) {
            clip->SetTrimRight(
                clip->GetTrimRight() + clip->GetPlayEndTime() - t1);
            inside1 = true;
        }

        if (t0 > clip->GetPlayStartTime() && t0 < clip->GetPlayEndTime()) {
            clip->SetTrimLeft(
                clip->GetTrimLeft() + t0 - clip->GetPlayStartTime());
            inside0 = true;
        }
    }

    //if inside0 is false, then the left selector was between
    //clips, so DELETE everything to its left.
    if (const auto endTime = GetEndTime()
        ; !inside1 && t1 < endTime
        ) {
        constexpr bool moveClips = false;
        Clear(t1, endTime, moveClips);
    }

    if (const auto startTime = GetStartTime()
        ; !inside0 && t0 > startTime
        ) {
        SplitDelete(startTime, t0);
    }
}

WaveTrack::Holder WaveTrack::EmptyCopy(size_t nChannels,
                                       const SampleBlockFactoryPtr& pFactory) const
{
    const auto rate = GetRate();
    auto result = std::make_shared<WaveTrack>(CreateToken {},
                                              pFactory, GetSampleFormat(), rate);
    if (nChannels > 1) {
        result->CreateRight();
    }
    result->Init(*this);
    // Copy state rather than BuildAll()
    Track::CopyAttachments(*result, *this, true /* deep copy */);
    // The previous line might have destroyed the rate information stored in
    // channel group data.  The copy is not yet in a TrackList.  Reassign rate
    // in case the track needs to make WaveClips before it is properly joined
    // with the opposite channel in a TrackList.
    result->DoSetRate(rate);
    result->mpFactory = pFactory ? pFactory : mpFactory;
    WaveTrackData::Get(*result).SetOrigin(0);
    return result;
}

auto WaveTrack::EmptyCopy(
    const SampleBlockFactoryPtr& pFactory) const -> Holder
{
    return EmptyCopy(NChannels(), pFactory);
}

Track::Holder WaveTrack::TrackEmptyCopy() const
{
    return EmptyCopy();
}

void WaveTrack::MakeMono()
{
    mRightChannel.reset();
    for (auto& pClip : mClips) {
        pClip->DiscardRightChannel();
    }
    EraseChannelAttachments(1);
}

bool WaveTrack::MixDownToMono(const std::function<void(double)>& progress, const std::function<bool()>& cancel)
{
    WaveClipHolders stereoClips;
    std::copy_if(mClips.begin(), mClips.end(), std::back_inserter(stereoClips),
                 [](const auto& pClip){ return pClip->NChannels() == 2; });

    if (stereoClips.empty()) {
        return true;
    }

    auto i = 0u;
    const auto clipProgress = [&](double p)
    { progress((p + i) / stereoClips.size()); };
    for (; i < stereoClips.size(); ++i) {
        if (!stereoClips[i]->MakeMono(clipProgress, cancel)) {
            return false;
        }
    }

    if (NChannels() == 2) {
        mRightChannel.reset();
        EraseChannelAttachments(1);
    }

    return true;
}

bool WaveTrack::FixClipChannels(
    const std::function<void(double)>& progress, const std::function<bool()>& cancel)
{
    if (NChannels() == 1) {
        return MixDownToMono(progress, cancel);
    } else {
        for (const auto& clip : mClips) {
            clip->MakeStereo();
        }
        return true;
    }
}

auto WaveTrack::MonoToStereo() -> Holder
{
    assert(!GetOwner());
    MakeMono();

    // Make temporary new mono track
    auto newTrack = Duplicate();

    // Make a list
    auto result = TrackList::Temporary(nullptr, shared_from_this());
    result->Add(newTrack);
    // Destroy the temporary track, widening this track to stereo
    ZipClips();

    return std::static_pointer_cast<WaveTrack>(result->DetachFirst());
}

auto WaveTrack::SplitChannels() -> std::vector<Holder>
{
    std::vector<Holder> result;
    if (NChannels() == 2) {
        auto pOwner = GetOwner();
        assert(pOwner); // pre

        auto pLeftTrack = EmptyCopy(1);
        auto pRightTrack = EmptyCopy(1);

        for (auto& pClip : mClips) {
            auto pRightClip = pClip->SplitChannels();
            pLeftTrack->mClips.emplace_back(pClip);
            pRightTrack->mClips.emplace_back(pRightClip);
        }

        pOwner->Append(pLeftTrack, true);
        pOwner->Append(pRightTrack, true);

        pLeftTrack->EraseChannelAttachments(1);
        pRightTrack->EraseChannelAttachments(0);

        result.push_back(pLeftTrack);
        result.push_back(pRightTrack);
    } else {
        // For mono tracks, just return the original track
        result.push_back(SharedPointer<WaveTrack>());
    }
    return result;
}

void WaveTrack::SwapChannels()
{
    assert(NChannels() == 2);
    for (const auto& pClip: mClips) {
        pClip->SwapChannels();
    }
    this->AttachedTrackObjects::ForEach([this](TrackAttachment& attachment){
        if (const auto pAttachments
                =dynamic_cast<ChannelAttachmentsBase*>(&attachment)) {
            pAttachments->SwapChannels(shared_from_this());
        }
    });
}

Track::Holder WaveTrack::Copy(double t0, double t1, bool forClipboard) const
{
    if (t1 < t0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    // If for the clipboard, then this is definitely not a backup action.
    // MH: And if it isn't ?..
    const auto backup = !forClipboard;
    if (forClipboard) {
        // Cut and Clear use these same track-frame boundaries.
        t0 = SnapToSample(t0);
        t1 = SnapToSample(t1);
    }
    auto newTrack = EmptyCopy(NChannels());
    for (const auto pClip : Intervals()) {
        // PRL:  Why shouldn't cutlines be copied and pasted too?  I don't know,
        // but that was the old behavior.  But this function is also used by the
        // Duplicate command and I changed its behavior in that case.
        if (pClip->IsEmpty()) {
            continue;
        } else if (t0 <= pClip->GetPlayStartTime() && t1 >= pClip->GetPlayEndTime()) {
            newTrack->CopyWholeClip(*pClip, t0, forClipboard, backup);
        } else if (forClipboard && pClip->GetStretchRatio() != 1.0) {
            // A valid timeline range may be shorter than one source sample.
            // Keep the underlying blocks and trim to the exact play region.
            const auto start = std::max(t0, pClip->GetPlayStartTime());
            const auto end = std::min(t1, pClip->GetPlayEndTime());
            if (end > start) {
                auto part = WaveClip::NewSharedFrom(*pClip, GetSampleBlockFactory(), false, false);
                part->TrimLeftTo(start);
                part->TrimRightTo(end);
                part->ShiftBy(-t0);
                newTrack->InsertInterval(std::move(part), false, false);
            }
        } else if (pClip->CountSamples(t0, t1) >= 1) {
            newTrack->CopyPartOfClip(*pClip, t0, t1, forClipboard, backup);
        }
    }
    newTrack->FinishCopy(t0, t1, forClipboard);
    return newTrack;
}

void WaveTrack::CopyWholeClip(
    const Interval& clip, double t0, bool forClipboard, bool backup)
{
    const auto& pFactory = GetSampleBlockFactory();
    const auto newClip = WaveClip::NewSharedFrom(clip, pFactory, !forClipboard, backup);
    InsertInterval(newClip, false, false);
    newClip->ShiftBy(-t0);
}

void WaveTrack::CopyPartOfClip(
    const Interval& clip, double t0, double t1, bool forClipboard, bool backup)
{
    const auto& pFactory = GetSampleBlockFactory();
    auto newClip = WaveClip::NewSharedFromRange(
        clip, pFactory, !forClipboard, backup, t0, t1);
    newClip->SetName(clip.GetName());
    newClip->ShiftBy(-t0);
    if (newClip->GetPlayStartTime() < 0) {
        newClip->SetPlayStartTime(0);
    }
    InsertInterval(std::move(newClip), false, false);
}

void WaveTrack::FinishCopy(
    double t0, double t1, bool forClipboard)
{
    // AWD, Oct 2009: If the selection ends in whitespace, create a
    // placeholder clip representing that whitespace
    // PRL:  Only if we want the track for pasting into other tracks.  Not if
    // it goes directly into a project as in the Duplicate command.
    if (forClipboard && TimeToLongSamples(GetEndTime()) < TimeToLongSamples(t1 - t0)) {
        auto placeholder = CreateClip();
        placeholder->SetIsPlaceholder(true);
        placeholder->InsertSilence(0, (t1 - t0) - GetEndTime());
        placeholder->ShiftBy(GetEndTime());
        InsertInterval(move(placeholder), true, false);
    }
}

/*! @excsafety{Strong} */
void WaveTrack::Clear(double t0, double t1, bool moveClips)
{
    bool addCutLines = false;
    bool split = false;

    HandleClear(t0, t1, addCutLines, split, moveClips);
}

/*! @excsafety{Strong} */
void WaveTrack::ClearAndAddCutLine(double t0, double t1)
{
    bool addCutLines = true;
    bool split = false;
    bool moveClips = false;

    HandleClear(t0, t1, addCutLines, split, moveClips);
}

namespace {
//Internal structure, which is supposed to contain
//data related to clip boundaries, and used during
//ClearAndPaste to restore old splits after new
//data is pasted
struct SplitInfo
{
    //Time, where boundary is located
    double time;
    //Contains trimmed data, which should be re-appended to
    //the clip to the left from the boundary, may be null
    WaveTrack::IntervalHolder left;
    //Contains trimmed data, which should be re-appended to
    //the clip to the right from the boundary, may be null
    WaveTrack::IntervalHolder right;
    //Contains clip name next to the left from the boundary,
    //if present, that needs to be re-assigned to the matching
    //clip after split
    std::optional<wxString> leftClipName;
    //Contains clip name next to the right from the boundary,
    //if present, that needs to be re-assigned to the matching
    //clip after split
    std::optional<wxString> rightClipName;
};
}

//
// ClearAndPaste() is a specialized version of HandleClear()
// followed by Paste() and is used mostly by effects that
// can't replace track data directly using Get()/Set().
//
// HandleClear() removes any cut/split lines with the
// cleared range, but, in most cases, effects want to preserve
// the existing cut/split lines, trimmed data and clip names,
// so they are saved before the HandleClear()/Paste() and restored after.
// When pasted track has split lines with hidden data at same places
// as the target one, then only targets hidden data is preserved, and
// hidden data from pasted track is discarded.
//
// If the pasted track overlaps two or more clips, then it will
// be pasted with visible split lines.  Normally, effects do not
// want these extra lines, so they may be merged out.
//
/*! @excsafety{Weak} -- This WaveTrack remains destructible in case of AudacityException.
But some of its cutline clips may have been destroyed. */
void WaveTrack::ClearAndPaste(
    double t0,                     // Start of time to clear
    double t1,                     // End of time to clear
    const WaveTrack& src,          // What to paste
    bool preserve,                 // Whether to reinsert splits/cuts
    bool merge,                    // Whether to remove 'extra' splits
    const TimeWarper* effectWarper, // How does time change
    bool clearByTrimming)
{
    // Get a modifiable copy of `src` because it may come from another project
    // with different tempo, making boundary queries incorrect.
    const auto& tempo = GetProjectTempo(*this);
    if (!tempo.has_value()) {
        THROW_INCONSISTENCY_EXCEPTION;
    }
    const auto copyHolder = src.DuplicateWithOtherTempo(*tempo);
    const auto clipsBefore = SortedIntervalArray();
    ClearAndPasteAtSameTempo(
        t0, t1, *copyHolder, preserve, merge, effectWarper, clearByTrimming);

    const auto clipsAfter = SortedIntervalArray();
    // If clips before and after have the same play start and end times, apply the IDs of the original clips:
    if (clipsBefore.size() == clipsAfter.size()) {
        for (size_t i = 0; i < clipsBefore.size(); ++i) {
            if (clipsBefore[i]->GetPlayStartTime() != clipsAfter[i]->GetPlayStartTime()
                || clipsBefore[i]->GetPlayEndTime() != clipsAfter[i]->GetPlayEndTime()) {
                return;
            }
        }
        for (size_t i = 0; i < clipsBefore.size(); ++i) {
            clipsAfter[i]->SetId(clipsBefore[i]->GetId());
        }
    }
}

void WaveTrack::ClearAndPasteAtSameTempo(
    double t0, double t1, const WaveTrack& src, bool preserve, bool merge,
    const TimeWarper* effectWarper, bool clearByTrimming)
{
    const auto srcNChannels = src.NChannels();
    assert(srcNChannels == NChannels());
    assert(
        GetProjectTempo(*this).has_value()
        && GetProjectTempo(*this) == GetProjectTempo(src));

    t0 = SnapToSample(t0);
    t1 = SnapToSample(t1);

    const auto srcEndTime = SnapToSample(src.GetEndTime());
    const double dur = std::min(t1 - t0, srcEndTime);

    // A zero-width replacement is an insertion. Make room even if generated
    // audio is a separate clip, or it will overlap the existing right side.
    if (dur == 0.0) {
        PasteWaveTrackAtSameTempo(t0, src, merge, true /* moveClips */);
        return;
    }

    auto& track = *this;

    std::vector<SplitInfo> splits;
    IntervalHolders cuts;

    //helper routine, that finds SplitInfo by time value,
    //or creates a new one if no one exists yet
    auto get_split = [&](double time) {
        auto it = std::find_if(splits.begin(), splits.end(),
                               [time](const SplitInfo& split) { return split.time == time; });
        if (it == splits.end()) {
            it = splits.insert(
                splits.end(),
                { time, nullptr, nullptr, std::nullopt, std::nullopt }
                );
        }
        return it;
    };

    // If provided time warper was NULL, use a default one that does nothing
    IdentityTimeWarper localWarper;
    const TimeWarper* warper = (effectWarper ? effectWarper : &localWarper);

    const auto roundTime = [&track](double t){
        return track.SnapToSample(t);
    };

    // Align to a sample
    t0 = roundTime(t0);
    t1 = roundTime(t1);

    // Save the cut/split lines whether preserving or not since merging
    // needs to know if a clip boundary is being crossed since Paste()
    // will add split lines around the pasted clip if so.
    for (const auto&& clip : track.Intervals()) {
        // Remember clip boundaries as locations to split
        // we need to copy clips, trims and names, because the original ones
        // could be changed later during Clear/Paste routines
        const auto st = roundTime(clip->GetPlayStartTime());
        if (st >= t0 && st <= t1) {
            auto it = get_split(st);
            if (clip->GetTrimLeft() != 0) {
                //keep only hidden left part
                it->right = track.CopyClip(*clip, false);
                it->right->SetTrimLeft(.0);
                it->right->ClearRight(clip->GetPlayStartTime());
            }
            it->rightClipName = clip->GetName();
        }

        const auto et = roundTime(clip->GetPlayEndTime());
        if (et >= t0 && et <= t1) {
            auto it = get_split(et);
            if (clip->GetTrimRight() != 0) {
                //keep only hidden right part
                it->left = track.CopyClip(*clip, false);
                it->left->SetTrimRight(.0);
                it->left->ClearLeft(clip->GetPlayEndTime());
            }
            it->leftClipName = clip->GetName();
        }

        // Search for cut lines
        auto cutlines = clip->GetCutLines();
        for (auto& cut : cutlines) {
            const auto unrounded
                =clip->GetSequenceStartTime() + cut->GetSequenceStartTime();
            const double cs = roundTime(unrounded);

            // Remember cut point
            if (cs >= t0 && cs <= t1) {
                // Remember the absolute offset and add to our cuts array.
                cut->SetSequenceStartTime(cs);
                bool removed = clip->RemoveCutLine(unrounded);
                assert(removed);
                cuts.push_back(move(cut));
            }
        }
    }

    // Only join cuts made by this operation. Preserve the original boundaries
    // independently, even when the replacement changes the selection length.
    const auto mayMerge = [&](double time) {
        return merge && std::none_of(splits.begin(), splits.end(),
                                     [time](const SplitInfo& split) { return split.time == time; });
    };
    const bool mergeLeft = mayMerge(t0);
    const bool mergeRight = mayMerge(t1);
    const auto tolerance = 2.0 / track.GetRate();

    constexpr auto addCutLines = false;
    constexpr auto split = true; // Do not move the remaining right part of the clip back to the left.
    constexpr auto moveClips = false;

    // Now, clear the selection
    track.HandleClear(t0, t1, addCutLines, split, moveClips, clearByTrimming);

    const auto pasteDelta = TimeToLongSamples(srcEndTime) - (TimeToLongSamples(t1) - TimeToLongSamples(t0));
    if (pasteDelta != 0) {
        track.ShiftBy(t1, LongSamplesToTime(pasteDelta));
    }

    // And paste in the new data
    track.PasteWaveTrackAtSameTempo(t0, src, merge, moveClips);
    const auto warpedT1 = t0 + srcEndTime;

    // First, merge the new clip(s) in with the existing clips
    if (merge && !splits.empty()) {
        if (mergeRight) {
            // Get a sorted array of the clips
            auto clips = track.SortedIntervalArray();

            // Scan the sorted clips for the first clip whose start time
            // exceeds the pasted regions end time.
            IntervalHolder prev;
            for (const auto clip : clips) {
                // Merge this clip and the previous clip if the end time
                // falls within it and this isn't the first clip in the track.
                if (fabs(warpedT1 - clip->GetPlayStartTime()) < tolerance) {
                    if (prev && clip->HasEqualPitchAndSpeed(*prev)) {
                        track.MergeClips(
                            track.GetClipIndex(*prev), track.GetClipIndex(*clip));
                    }
                    break;
                }
                prev = clip;
            }
        }

        if (mergeLeft) {
            // Refill the array since clips have changed.
            auto clips = track.SortedIntervalArray();

            // Scan the sorted clips to look for the start of the pasted
            // region.
            IntervalHolder prev;
            for (const auto clip : clips) {
                if (prev) {
                    // It must be that clip is what was pasted and it begins where
                    // prev ends.
                    // use Weak-guarantee
                    if (clip->HasEqualPitchAndSpeed(*prev)) {
                        track.MergeClips(
                            track.GetClipIndex(*prev), track.GetClipIndex(*clip));
                    }
                    break;
                }
                if (fabs(t0 - clip->GetPlayEndTime()) < tolerance) {
                    // Merge this clip and the next clip if the start time
                    // falls within it and this isn't the last clip in the track.
                    prev = clip;
                } else {
                    prev = nullptr;
                }
            }
        }
    }

    // Restore cut/split lines
    if (preserve) {
        auto attachLeft = [](Interval& target, Interval& src) {
            // What this lambda does is restoring the left hidden data of `target`
            // that was cleared by `HandleClear`. Hence, `target` has no left
            // hidden data at this stage.
            assert(target.GetTrimLeft() == 0);
            if (target.GetTrimLeft() != 0) {
                return;
            }

            // `src` was created by copy from `target`, so they have equal width,
            // pitch and speed.
            assert(target.NChannels() == src.NChannels());
            assert(target.HasEqualPitchAndSpeed(src));

            auto trim = src.GetPlayEndTime() - src.GetPlayStartTime();
            auto success = target.Paste(target.GetPlayStartTime(), src);
            assert(success); // because of precondition above
            target.SetTrimLeft(trim);
            //Play start time needs to be adjusted after
            //prepending data to the sequence
            target.ShiftBy(-trim);
        };

        auto attachRight = [](Interval& target, Interval& src)
        {
            // See `attachLeft` for rationale behind these asserts.
            assert(target.GetTrimRight() == 0);
            if (target.GetTrimRight() != 0) {
                return;
            }
            assert(target.NChannels() == src.NChannels());
            assert(target.HasEqualPitchAndSpeed(src));

            auto trim = src.GetPlayEndTime() - src.GetPlayStartTime();
            auto success = target.Paste(target.GetPlayEndTime(), src);
            assert(success); // because of precondition above
            target.SetTrimRight(trim);
        };

        // Restore the split lines and trims, transforming the position appropriately
        for (const auto& split: splits) {
            auto at = roundTime(warper->Warp(split.time));
            for (const auto&& clip : track.Intervals()) {
                // Clips in split began as copies of a clip in the track,
                // therefore have the same width, satisfying preconditions to
                // attach
                if (clip->SplitsPlayRegion(at)) {//strictly inside
                    auto newClip = CopyClip(*clip, true);
                    clip->ClearRight(at);
                    newClip->ClearLeft(at);
                    if (split.left) {
                        // clip was cleared right
                        attachRight(*clip, *split.left);
                    }
                    if (split.right) {
                        // new clip was cleared left
                        attachLeft(*newClip, *split.right);
                    }
                    track.InsertInterval(move(newClip), false);
                    break;
                } else if (clip->GetPlayStartSample()
                           == track.TimeToLongSamples(at) && split.right) {
                    // Satisfy the precondition of attachLeft first!
                    const auto trim = clip->GetTrimLeft();
                    const auto seqStartTime = clip->GetSequenceStartTime();
                    clip->Clear(seqStartTime, seqStartTime + trim);
                    // This clearing, although only removing the hidden part, moved
                    // the clip leftwards. We don't want this in this case.
                    clip->ShiftBy(trim);
                    attachLeft(*clip, *split.right);
                } else if (clip->GetPlayEndSample()
                           == track.TimeToLongSamples(at) && split.left) {
                    // Satisfy the precondition of attachRight first!
                    clip->Clear(
                        clip->GetPlayEndTime(), clip->GetSequenceEndTime());
                    attachRight(*clip, *split.left);
                }
            }
        }

        //Restore clip names
        for (const auto& split : splits) {
            auto s = track.TimeToLongSamples(warper->Warp(split.time));
            for (auto&& clip : track.Intervals()) {
                if (split.rightClipName.has_value() && clip->GetPlayStartSample() == s) {
                    clip->SetName(*split.rightClipName);
                } else if (split.leftClipName.has_value() && clip->GetPlayEndSample() == s) {
                    clip->SetName(*split.leftClipName);
                }
            }
        }

        // Restore the saved cut lines, also transforming if time altered
        for (const auto&& clip : track.Intervals()) {
            const double st = clip->GetPlayStartTime();
            const double et = clip->GetPlayEndTime();

            // Scan the cuts for any that live within this clip
            for (auto& cut : cuts) {
                if (!cut) {
                    continue;
                }

                //cutlines in this array were orphaned previously
                double cs = cut->GetSequenceStartTime();

                // Offset the cut from the start of the clip and add it to
                // this clips cutlines.
                if (cs >= st && cs <= et) {
                    cut->SetSequenceStartTime(warper->Warp(cs) - st);
                    clip->AddCutLine(cut);
                    cut = {};
                }
            }
        }
    }

    const auto delta = LongSamplesToTime(1);
    if (mergeLeft) {
        track.Join(t0 - delta, t0 + delta, {}, false /* evenIfPitchOrSpeedMismatch */);
    }
    if (mergeRight) {
        track.Join(warpedT1 - delta, warpedT1 + delta, {}, false /* evenIfPitchOrSpeedMismatch */);
    }
}

/*! @excsafety{Strong} */
void WaveTrack::SplitDelete(double t0, double t1)
{
    constexpr bool addCutLines = false;
    constexpr bool split = true;
    constexpr bool moveClips = false;
    HandleClear(t0, t1, addCutLines, split, moveClips);
}

std::ptrdiff_t WaveTrack::FindClip(const Interval& clip)
{
    auto clips = Intervals();
    const auto begin = clips.begin();
    const auto pred = [&](auto pClip){ return pClip.get() == &clip; };
    auto iter = std::find_if(begin, clips.end(), pred);
    return std::distance(begin, iter);
}

void WaveTrack::RemoveClip(std::ptrdiff_t distance)
{
    auto& clips = NarrowClips();
    if (distance < clips.size()) {
        clips.erase(clips.begin() + distance);
    }
}

/*! @excsafety{Strong} */
void WaveTrack::HandleClear(double t0, double t1, bool addCutLines,
                            const bool split, const bool moveClips, const bool clearByTrimming)
{
    // For debugging, use an ASSERT so that we stop
    // closer to the problem.
    wxASSERT(t1 >= t0);
    if (t1 < t0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    t0 = SnapToSample(t0);
    t1 = SnapToSample(t1);

    IntervalHolders clipsToDelete;
    IntervalHolders clipsToAdd;

    // We only add cut lines when deleting in the middle of a single clip
    // The cut line code is not really prepared to handle other situations
    if (addCutLines) {
        for (const auto& clip : Intervals()) {
            if (clip->PartlyWithinPlayRegion(t0, t1)) {
                addCutLines = false;
                break;
            }
        }
    }

    for (const auto& clip : Intervals()) {
        if (clip->CoversEntirePlayRegion(t0, t1)) {
            // Whole clip must be deleted - remember this
            clipsToDelete.push_back(clip);
        } else if (clip->IntersectsPlayRegion(t0, t1)) {
            // Clip data is affected by command
            if (addCutLines) {
                // Don't modify this clip in place, because we want a strong
                // guarantee, and might modify another clip
                clipsToDelete.push_back(clip);
                auto newClip = CopyClip(*clip, true);
                newClip->ClearAndAddCutLine(t0, t1);
                clipsToAdd.push_back(move(newClip));
            } else {
                // A timeline sample need not coincide with a source sample
                // on a stretched clip. Deleting rounded source samples and
                // then shifting the next clip by the timeline duration can
                // create an overlap or gap. Keep both sides in timeline time.
                const bool stretchedRipple = moveClips && t1 > t0 && clip->GetStretchRatio() != 1.0;
                if (split || clearByTrimming || stretchedRipple) {
                    // Three cases:

                    if (clip->AtOrBeforePlayRegion(t0)) {
                        // Delete from the left edge

                        // Don't modify this clip in place, because we want a strong
                        // guarantee, and might modify another clip
                        clipsToDelete.push_back(clip);
                        auto newClip = CopyClip(*clip, true);
                        newClip->TrimLeft(t1 - clip->GetPlayStartTime());
                        if (!split) {
                            // If this is not a split-cut, where things are left in
                            // place, we need to reposition the clip.
                            newClip->ShiftBy(t0 - t1);
                        }
                        clipsToAdd.push_back(move(newClip));
                    } else if (clip->AfterPlayRegion(t1)) {
                        // Delete to right edge

                        // Don't modify this clip in place, because we want a strong
                        // guarantee, and might modify another clip
                        clipsToDelete.push_back(clip);
                        auto newClip = CopyClip(*clip, true);
                        newClip->TrimRight(clip->GetPlayEndTime() - t0);

                        clipsToAdd.push_back(move(newClip));
                    } else {
                        // Delete in the middle of the clip...we actually create two
                        // NEW clips out of the left and right halves...

                        auto leftClip = CopyClip(*clip, true);
                        leftClip->TrimRight(clip->GetPlayEndTime() - t0);
                        clipsToAdd.push_back(move(leftClip));

                        auto rightClip = CopyClip(*clip, true);
                        rightClip->TrimLeft(t1 - clip->GetPlayStartTime());
                        if (!split) {
                            // If this is not a split-cut, where things are left in
                            // place, we need to reposition the clip.
                            rightClip->ShiftBy(t0 - t1);
                        }
                        clipsToAdd.push_back(move(rightClip));

                        clipsToDelete.push_back(clip);
                    }
                } else {
                    // (We are not doing a split cut)

                    // Don't modify this clip in place, because we want a strong
                    // guarantee, and might modify another clip
                    clipsToDelete.push_back(clip);
                    auto newClip = CopyClip(*clip, true);

                    // clip->Clear keeps points < t0 and >= t1 via Envelope::CollapseRegion
                    newClip->Clear(t0, t1);

                    clipsToAdd.push_back(move(newClip));
                }
            }
        }
    }

    // Only now, change the contents of this track
    // use No-fail-guarantee for the rest

    for (const auto& clip: clipsToDelete) {
        RemoveInterval(clip);
    }

    const auto moveClipsLeft = !split && moveClips;
    if (moveClipsLeft) {
        // Clip is "behind" the region -- offset it unless we're splitting
        // or we're using the "don't move other clips" mode
        for (const auto& clip : Intervals()) {
            if (clip->AtOrBeforePlayRegion(t1)) {
                clip->ShiftBy(-(t1 - t0));
            }
        }
    }

    for (auto& clip: clipsToAdd) {
        InsertInterval(move(clip), false);
    }
}

double WaveTrack::PasteWaveTrack(double t0, const WaveTrack& other, bool moveClips)
{
    // Get a modifiable copy of `src` because it may come from another project
    // with different tempo, making boundary queries incorrect.
    const auto& tempo = GetProjectTempo(*this);
    if (!tempo.has_value()) {
        THROW_INCONSISTENCY_EXCEPTION;
    }
    const auto copyHolder = other.DuplicateWithOtherTempo(*tempo);
    return PasteWaveTrackAtSameTempo(t0, *copyHolder, false, moveClips);
}

// The pasted interval and the resampled sequence are rounded separately.
// With stretch enabled the sequence may end a frame before the interval.
// Extend only that last fraction with silence, never retime the recording.
static void alignResampledPaste(WaveClip& clip, double origin, double start, double end)
{
    clip.SetSequenceStartTime(origin);
    clip.SetTrimLeft(start - origin);
    clip.SetTrimRight(0);
    if (end <= start || clip.IsEmpty()) {
        throw SimpleMessageBoxException{
            ExceptionType::BadUserAction,
            TranslatableString("wave-track", "A copied clip is shorter than one sample at the destination rate.")
        };
    }
    const auto missing = std::round((end - clip.GetPlayEndTime()) * clip.GetRate());
    if (missing > 0) {
        const auto extra = sampleCount{ std::ceil(missing / clip.GetStretchRatio()) };
        clip.InsertSilence(clip.GetSequenceEndTime(), clip.SamplesToTime(extra));
    }
    clip.TrimRightTo(end);
}

double WaveTrack::PasteWaveTrackAtSameTempo(double t0, const WaveTrack& other, bool merge, bool moveClips)
{
    const auto otherNChannels = other.NChannels();
    assert(otherNChannels == NChannels());
    assert(
        GetProjectTempo(*this).has_value()
        && GetProjectTempo(*this) == GetProjectTempo(other));
    const auto startTime = other.GetStartTime();
    const auto endTime = other.GetEndTime();

    auto& track = *this;
    const auto rate = track.GetRate();
    const bool convert = moveClips && other.GetRate() != rate;
    // Convert each clipboard boundary once, before adding the cursor.
    // Otherwise Resample rounds the cursor on the source grid, while the
    // following clips each round a fractional shift on the target grid.
    const auto targetTime = [&](double time) {
        return convert
               ? std::floor(other.TimeToLongSamples(time).as_double() * rate / other.GetRate() + .5) / rate
               : time;
    };
    const auto insertDuration = targetTime(endTime);
    //
    // Pasting is a bit complicated, because with the existence of multiclip mode,
    // we must guess the behaviour the user wants.
    //
    // Currently, two modes are implemented:
    //
    // - If a single clip should be pasted, and it should be pasted inside another
    //   clip, no NEW clips are generated. The audio is simply inserted.
    //   This resembles the old (pre-multiclip support) behaviour. However, if
    //   the clip is pasted outside of any clip, a NEW clip is generated. This is
    //   the only behaviour which is different to what was done before, but it
    //   shouldn't confuse users too much.
    //
    // - If multiple clips should be pasted, or a single clip that does not fill
    // the duration of the pasted track, these are always pasted as single
    // clips, and the current clip is split, when necessary. This may seem
    // strange at first, but it probably is better than trying to auto-merge
    // anything. The user can still merge the clips by hand (which should be a
    // simple command reachable by a hotkey or single mouse click).
    //

    if (other.GetNumClips() == 0) {
        return track.SnapToSample(t0);
    }

    t0 = track.SnapToSample(t0);
    const auto cursor = track.SnapToSample(t0 + insertDuration);

    //wxPrintf("paste: we have at least one clip\n");

    const auto clipAtT0 = track.GetIntervalAtTime(t0);
    const auto otherFirstClip = other.GetLeftmostClip();
    const auto otherLastClip = other.GetRightmostClip();
    const auto pitchAndSpeedMatch
        =!clipAtT0 || (clipAtT0->HasEqualPitchAndSpeed(*otherFirstClip)
                       && clipAtT0->HasEqualPitchAndSpeed(*otherLastClip));

    // `singleClipMode` will try to merge. Only allow this if clips on both ends
    // of the selection have equal stretch ratio.
    const bool singleClipMode
        =other.GetNumClips() == 1
          && std::abs(startTime) < track.LongSamplesToTime(1) * 0.5
          // Merging into a stretched source rounds the pasted duration
          // again. Split at the cursor to preserve alignment instead.
          && (!moveClips || otherFirstClip->GetStretchRatio() == 1.0)
          && pitchAndSpeedMatch && merge;

    if (insertDuration != 0 && track.TimeToLongSamples(insertDuration) == 0) {
        // PRL:  I added this check to avoid violations of preconditions in other WaveClip and Sequence
        // methods, but allow the value 0 so I don't subvert the purpose of commit
        // 739422ba70ceb4be0bb1829b6feb0c5401de641e which causes append-recording always to make
        // a new clip.
        return t0;
    }

    // Make room for the pasted data
    if (moveClips) {
        if (!singleClipMode) {
            // We need to insert multiple clips, so split the current clip and ...
            track.SplitAt(t0);
        }

        //else if there is a clip at t0 insert new clip inside it and ...

        // ... move everything to the right
        const auto insertion = track.TimeToLongSamples(t0);
        for (const auto& clip : track.Intervals()) {
            // Compare frame numbers. Subtracting one sample in floating point
            // can also shift the last frame just before the insertion.
            if (track.TimeToLongSamples(clip->GetPlayStartTime()) >= insertion) {
                clip->ShiftBy(insertDuration);
            }
        }
    } else if (!merge) {
        track.SplitAt(t0);
    }

    // See if the clipboard data is one clip only and if it should be merged. If
    // edit-clip-can-move mode is checked, merging happens only if the pasting
    // point splits a clip. If it isn't, merging also happens when the pasting
    // point is at the exact beginning of a clip.
    if (singleClipMode && merge) {
        // Single clip mode
        // wxPrintf("paste: checking for single clip mode!\n");

        IntervalHolder insideClip{};
        for (const auto& clip : track.Intervals()) {
            if (moveClips) {
                if (clip->SplitsPlayRegion(t0)) {
                    //wxPrintf("t0=%.6f: inside clip is %.6f ... %.6f\n",
                    //       t0, clip->GetStartTime(), clip->GetEndTime());
                    insideClip = clip;
                    break;
                }
            } else {
                // If clips are immovable we also allow prepending to clips
                if (clip->WithinPlayRegion(t0)) {
                    insideClip = clip;
                    break;
                }
            }
        }

        if (insideClip) {
            // Exhibit traditional behaviour
            if (auto pClip = other.GetClip(0)) {
                // This branch only gets executed in `singleClipMode` - we've
                // already made sure that stretch ratios are equal, satisfying
                // `WaveClip::Paste`'s precondition.
                assert(insideClip->HasEqualPitchAndSpeed(*pClip));
                // This too should follow from the assertion of the same number
                // of channels in the tracks, near the top
                assert(insideClip->NChannels() == pClip->NChannels());
                bool success = insideClip->Paste(t0, *pClip);
                assert(success);
            }
            return cursor;
        }
        // Just fall through and exhibit NEW behaviour
    }

    // Insert NEW clips
    for (const auto& clip : other.Intervals()) {
        // AWD Oct. 2009: Don't actually paste in placeholder clips
        if (!clip->GetIsPlaceholder()) {
            // If clip has no name (i.e. generated), assigning a new name
            const auto name = clip->GetName().IsEmpty()
                              ? track.MakeNewClipName()
                              : clip->GetName();
            const auto oldPlayStart = clip->GetPlayStartTime();
            const auto newSequenceStart = convert ? clip->GetSequenceStartTime()
                                                  : (oldPlayStart + t0) - clip->GetTrimLeft();
            const auto newClip = CreateClip(newSequenceStart, name, clip.get());
            newClip->Resample(rate);
            if (convert) {
                // Split clips share a sequence origin (often negative).
                // Round it with the same tie rule as both visible edges
                // so the halves read consecutive samples.
                alignResampledPaste(*newClip, t0 + targetTime(clip->GetSequenceStartTime()),
                                    t0 + targetTime(oldPlayStart), t0 + targetTime(clip->GetPlayEndTime()));
            }
            track.InsertInterval(move(newClip), false);
        }
    }
    return cursor;
}

bool WaveTrack::RateConsistencyCheck() const
{
    // The channels and all clips in them should have the same sample rate.
    std::optional<double> oRate;
    auto channels = TrackList::Channels(this);
    return std::all_of(channels.begin(), channels.end(),
                       [&](const WaveTrack* pTrack){
        if (!pTrack) {
            return false;
        }

        const auto rate = pTrack->mLegacyRate;
        if (!oRate) {
            oRate = rate;
        } else if (*oRate != rate) {
            return false;
        }
        return true;
    });
}

bool WaveTrack::FormatConsistencyCheck() const
{
    const auto channels = TrackList::Channels(this);
    return std::all_of(channels.begin(), channels.end(),
                       [&](const WaveTrack* pTrack){
        return pTrack && pTrack->mLegacyFormat == mLegacyFormat;
    });
}

bool WaveTrack::InsertClip(WaveClipHolders& clips, WaveClipHolder clip,
                           bool newClip, bool backup, bool allowEmpty)
{
    if (!backup && !clip->GetIsPlaceholder() && !allowEmpty && clip->IsEmpty()) {
        return false;
    }

    const auto& tempo = GetProjectTempo(*this);
    if (tempo.has_value()) {
        clip->OnProjectTempoChange(std::nullopt, *tempo);
    }
    clips.push_back(std::move(clip));
    Publish({ clips.back(),
              newClip ? WaveTrackMessage::New : WaveTrackMessage::Inserted });

    return true;
}

void WaveTrack::ApplyPitchAndSpeed(
    std::optional<TimeInterval> interval, ProgressReporter reportProgress)
{
    // Assert that the interval is reasonable, but this function will be no-op
    // anyway if not
    assert(!interval.has_value()
           || interval->first <= interval->second);
    if (GetNumClips() == 0) {
        return;
    }

    if (interval) {
        interval.emplace(
            SnapToSample(interval->first), SnapToSample(interval->second));
    }

    // If there is no specified interval, we look at all clips in the track.
    const auto examinedClips
        =interval ? GetSortedClipsIntersecting(interval->first, interval->second)
          : SortedClipArray();
    if (examinedClips.empty()) {
        return;
    }

    const auto startTime
        =interval
          ? std::max(examinedClips.front()->GetPlayStartTime(), interval->first)
          : examinedClips.front()->GetPlayStartTime();
    const auto endTime
        =interval
          ? std::min(examinedClips.back()->GetPlayEndTime(), interval->second)
          : examinedClips.back()->GetPlayEndTime();
    if (startTime >= endTime) {
        assert(false);
        return;
    }

    if (auto clipAtT0 = GetClipAtTime(startTime);
        clipAtT0 && clipAtT0->SplitsPlayRegion(startTime)
        && clipAtT0->HasPitchOrSpeed()) {
        Split(startTime, startTime);
    }
    if (auto clipAtT1 = GetClipAtTime(endTime);
        clipAtT1 && clipAtT1->SplitsPlayRegion(endTime)
        && clipAtT1->HasPitchOrSpeed()) {
        Split(endTime, endTime);
    }

    IntervalHolders srcIntervals;
    auto clip = GetIntervalAtTime(startTime);
    while (clip && clip->GetPlayStartTime() < endTime)
    {
        if (clip->HasPitchOrSpeed()) {
            srcIntervals.push_back(clip);
        }
        clip = GetNextInterval(*clip, PlaybackDirection::forward);
    }

    ApplyPitchAndSpeedOnIntervals(srcIntervals, reportProgress);
}

/*! @excsafety{Weak} */
void WaveTrack::Paste(double t0, const Track& src, bool moveClips)
{
    if (const auto other = dynamic_cast<const WaveTrack*>(&src)) {
        PasteWaveTrack(t0, *other, moveClips);
    } else {
        // THROW_INCONSISTENCY_EXCEPTION; // ?
        (void)0;// Empty if intentional.
    }
}

void WaveTrack::Silence(double t0, double t1, ProgressReporter reportProgress)
{
    if (t1 < t0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    ApplyPitchAndSpeed({ { t0, t1 } }, std::move(reportProgress));

    auto start = TimeToLongSamples(t0);
    auto end = TimeToLongSamples(t1);

    for (const auto& pClip : Intervals()) {
        auto clipStart = pClip->GetPlayStartSample();
        auto clipEnd = pClip->GetPlayEndSample();
        if (clipEnd > start && clipStart < end) {
            auto offset = std::max(start - clipStart, sampleCount(0));
            // Clip sample region and Get/Put sample region overlap
            auto length = std::min(end, clipEnd) - (clipStart + offset);
            pClip->SetSilence(offset, length);
        }
    }
}

/*! @excsafety{Strong} */
void WaveTrack::InsertSilence(double t, double len)
{
    // Nothing to do, if length is zero.
    // Fixes Bug 1626
    if (len == 0) {
        return;
    }
    if (len <= 0) {
        THROW_INCONSISTENCY_EXCEPTION;
    }

    t = SnapToSample(t);
    len = SnapToSample(len);
    if (len == 0) return;
    auto&& clips = Intervals();
    if (clips.empty() || t >= GetEndTime()) {
        // End-of-track silence needs a clip to extend the project duration.
        auto clip = CreateClip(0);
        clip->InsertSilence(0, len);
        // use No-fail-guarantee
        clip->SetPlayStartTime(t);
        InsertInterval(move(clip), true);
    } else {
        // Assume at most one clip contains t
        const auto end = clips.end();
        const auto it = std::find_if(clips.begin(), end,
                                     [&](const IntervalHolder& clip) { return clip->SplitsPlayRegion(t); });

        // use Strong-guarantee
        if (it != end) {
            (*it)->InsertSilence(t, len);
        }

        // use No-fail-guarantee
        for (const auto&& clip : clips) {
            if (clip->AtOrBeforePlayRegion(t)) {
                clip->ShiftBy(len);
            }
        }
    }
}

//Performs the opposite of Join
//Analyses selected region for possible Joined clips and disjoins them
/*! @excsafety{Weak} */
void WaveTrack::Disjoin(double t0, double t1)
{
    auto minSamples = TimeToLongSamples(WAVETRACK_MERGE_POINT_TOLERANCE);
    const size_t maxAtOnce = 1048576;
    std::vector<float> buffer;
    std::vector<samplePtr> buffers;
    Regions regions;

    const size_t width = NChannels();

    for (const auto& interval : Intervals()) {
        double startTime = interval->Start();
        double endTime = interval->End();

        if (endTime < t0 || startTime > t1) {
            continue;
        }

        // Assume all clips will have the same width
        if (buffer.empty()) {
            buffer.resize(maxAtOnce * width);
            buffers.resize(width);
            auto pBuffer = buffer.data();
            for (size_t ii = 0; ii < width; ++ii, pBuffer += maxAtOnce) {
                buffers[ii] = reinterpret_cast<samplePtr>(pBuffer);
            }
        }

        const auto allZeroesAt = [&](size_t i) {
            auto pData = buffer.data() + i;
            for (size_t ii = 0; ii < width; ++ii, pData += maxAtOnce) {
                if (*pData != 0.0) {
                    return false;
                }
            }
            return true;
        };

        // simply look for a sequence of zeroes (across all channels) and if the
        // sequence is longer than the minimum number, split-delete the region

        sampleCount seqStart = -1;
        auto start = interval->TimeToSamples(std::max(.0, t0 - startTime));
        auto end = interval->TimeToSamples(std::min(endTime, t1) - startTime);

        auto len = (end - start);
        for (decltype(len) done = 0; done < len; done += maxAtOnce) {
            auto numSamples = limitSampleBufferSize(maxAtOnce, len - done);

            auto bufferIt = buffers.begin();

            for (auto channel : interval->Channels()) {
                channel->GetSamples(
                    *bufferIt++, floatSample, start + done, numSamples);
            }

            for (decltype(numSamples) i = 0; i < numSamples; ++i) {
                auto curSamplePos = start + done + i;

                //start a NEW sequence
                if (seqStart == -1 && allZeroesAt(i)) {
                    seqStart = curSamplePos;
                } else if (curSamplePos == end - 1 || !allZeroesAt(i)) {
                    if (seqStart != -1) {
                        decltype(end) seqEnd;

                        //consider the end case, where selection ends in zeroes
                        if (curSamplePos == end - 1 && allZeroesAt(i)) {
                            seqEnd = end;
                        } else {
                            seqEnd = curSamplePos;
                        }
                        if (seqEnd - seqStart + 1 > minSamples) {
                            regions.push_back(
                                Region(
                                    startTime + interval->SamplesToTime(seqStart),
                                    startTime + interval->SamplesToTime(seqEnd)
                                    )
                                );
                        }
                        seqStart = -1;
                    }
                }
            } // samples
        } // blocks
    } // finding regions

    for (const auto& region : regions) {
        SplitDelete(region.start, region.end);
    }
}

namespace {
// Build an envelope for `target` from the visible (play-range)
// automation points of each clip in `sources`, in order. The audio side
// of `target` is left untouched; only its envelope is replaced.
//
// Boundary preserves are emitted at every clip's play start and play end.
// At seams between adjacent clips the preserves coincide in time:
//   - if their values agree (within kSeamValueTolerance), the second
//     emission is suppressed and a single preserve carries both;
//   - if their values disagree, the second emission is appended via raw
//     Envelope::Insert after the first.
void RebuildJoinedEnvelope(
    WaveClip& target, const WaveTrack::IntervalHolders& sources, int rate)
{
    const auto& templateEnv = target.GetEnvelope();
    auto rebuilt = std::make_unique<Envelope>(
        templateEnv.GetExponential(),
        templateEnv.GetMinValue(),
        templateEnv.GetMaxValue(),
        templateEnv.GetDefaultValue());
    rebuilt->SetOffset(target.GetSequenceStartTime());
    const double newSeqLen
        =target.GetSequenceEndTime() - target.GetSequenceStartTime();
    const double sampleDur = 1.0 / rate;
    rebuilt->SetTrackLen(newSeqLen, sampleDur);

    const double interiorMargin = sampleDur / 2;
    // Suppress interpolation roundoff only. A 0.001 absolute tolerance
    // erased even large relative level changes in quiet passages.
    constexpr double kSeamValueTolerance = 1e-12;
    const double offset = rebuilt->GetOffset();

    bool hasLast = false;
    double lastT = 0.0;
    double lastV = 0.0;

    auto emitPoint = [&](double absT, double value) {
        const double relT = absT - offset;
        if (!hasLast || relT > lastT + interiorMargin) {
            rebuilt->Insert(relT, value);
            hasLast = true;
            lastT = relT;
            lastV = value;
            return;
        }
        // Coincident in time with the previous emission.
        if (fabs(value - lastV) <= kSeamValueTolerance) {
            return; // same point, suppress duplicate
        }
        // Genuine seam discontinuity: append a second point at the same
        // time with the new value. Raw indexed Insert is needed because
        // InsertOrReplace would overwrite the previous point.
        rebuilt->Insert(
            static_cast<int>(rebuilt->GetNumberOfPoints()),
            EnvPoint { relT, value });
        lastV = value;
    };

    // Keep explicit points even if both sides of a split agree on the gain.
    auto boundary = [&](const Envelope& env, double absT, bool atStart) -> std::pair<double, bool> {
        const double srcOffset = env.GetOffset();
        const auto n = env.GetNumberOfPoints();
        for (size_t j = 0; j < n; ++j) {
            const auto& point = env[static_cast<int>(j)];
            const double t = srcOffset + point.GetT();
            if (t < absT - interiorMargin) {
                continue;
            }
            if (t > absT + interiorMargin) {
                break;
            }
            // A previous Join records a level step as two points at the
            // same time. Only the left value belongs to a clip ending
            // here. The right value belongs to a clip starting here.
            if (j + 1 < n) {
                const auto& next = env[static_cast<int>(j + 1)];
                if (point.GetT() == next.GetT())
                    return { atStart ? next.GetVal() : point.GetVal(), true };
            }
            return { env.GetValue(absT), true };
        }
        return { env.GetValue(absT), false };
    };

    // playEnd of clip[i] is held until clip[i+1]'s playStart is known so the
    // pair can be resolved together. Omit synthesized points only when
    // the two sides continue the same ramp.
    struct PendingBoundary {
        double absT;
        double value;
        bool isExplicit;
    };
    PendingBoundary pendingEnd {};

    const size_t numSources = sources.size();
    for (size_t i = 0; i < numSources; ++i) {
        const auto& clip = sources[i];
        const auto& srcEnv = clip->GetEnvelope();
        const auto n = srcEnv.GetNumberOfPoints();
        const double srcOffset = srcEnv.GetOffset();
        const double playStart = clip->GetPlayStartTime();
        const double playEnd = clip->GetPlayEndTime();
        const bool isFirst = (i == 0);
        const bool isLast = (i + 1 == numSources);

        const auto [startValue, startExplicit] = boundary(srcEnv, playStart, true);

        if (isFirst) {
            // A point hidden by the trim still determines the slope of
            // the visible ramp. Keep its interpolated value at the edge.
            if (startExplicit || (n && srcOffset + srcEnv[0].GetT() < playStart)) {
                emitPoint(playStart, startValue);
            }
        } else {
            // Seam: pair pendingEnd from the previous clip with this clip's
            // playStart.
            const auto& prev = pendingEnd;
            // A one-frame gap has two distinct automation boundaries.
            const bool sameTime
                =fabs(prev.absT - playStart) <= interiorMargin;
            const bool sameValue
                =fabs(prev.value - startValue) <= kSeamValueTolerance;
            if (sameTime && sameValue) {
                if (prev.isExplicit) {
                    emitPoint(prev.absT, prev.value);
                } else if (startExplicit) {
                    emitPoint(playStart, startValue);
                } else {
                    // Matching levels alone do not imply matching slopes.
                    // A continuous ramp has this midpoint in the envelope's
                    // interpolation space (linear amplitude or linear dB).
                    const auto left = sources[i - 1]->GetEnvelope().GetValue(prev.absT - interiorMargin);
                    const auto right = srcEnv.GetValue(playStart + interiorMargin);
                    const auto midpoint = rebuilt->GetExponential()
                        ? std::sqrt(left * right) : (left + right) * .5;
                    if (fabs(midpoint - startValue) > kSeamValueTolerance)
                        emitPoint(playStart, startValue);
                }
            } else {
                // Non-coincident seam, or coincident with different values:
                // keep both points.
                emitPoint(prev.absT, prev.value);
                emitPoint(playStart, startValue);
            }
        }

        for (size_t j = 0; j < n; ++j) {
            const auto& p = srcEnv[static_cast<int>(j)];
            const double absT = srcOffset + p.GetT();
            if (absT > playStart + interiorMargin
                && absT < playEnd - interiorMargin) {
                emitPoint(absT, p.GetVal());
            }
        }

        const auto [endValue, endExplicit] = boundary(srcEnv, playEnd, false);

        if (isLast) {
            if (endExplicit || (n && srcOffset + srcEnv[static_cast<int>(n - 1)].GetT() > playEnd)) {
                emitPoint(playEnd, endValue);
            }
        } else {
            // Defer; will be resolved against next clip's playStart.
            pendingEnd = PendingBoundary { playEnd, endValue, endExplicit };
        }
    }

    target.SetEnvelope(std::move(rebuilt));
}
}

namespace {
// Split clips can refer to the same archive, including after a reload.
// Compare immutable block IDs, not just the take length or display name.
bool SameTakeAudio(const WaveClip& a, const WaveClip& b)
{
    if (a.NChannels() != b.NChannels() || a.StudioComp() != b.StudioComp())
        return false;
    for (size_t ch = 0; ch < a.NChannels(); ++ch) {
        const auto& left = *a.GetSequenceBlockArray(ch);
        const auto& right = *b.GetSequenceBlockArray(ch);
        if (!std::equal(left.begin(), left.end(), right.begin(), right.end(),
                        [](const auto& l, const auto& r) {
            return l.start == r.start && l.sb->GetBlockID() == r.sb->GetBlockID();
        })) return false;
    }
    return true;
}

// Paste transfers only whole, attached punches. Join replaces the original
// clips, so also retain detached and partially visible folders for extraction.
// Rebase from the untrimmed source, before a paste can crop either half.
void RestoreJoinedTakes(WaveClip& joined, const WaveClipHolders& sources, const SampleBlockFactoryPtr& factory)
{
    struct Folder {
        WaveClipHolder audio;
        std::vector<std::pair<long long, long long>> spans;
    };
    std::vector<Folder> folders;
    for (const auto& clip : sources) {
        const bool rendered = clip->HasPitchOrSpeed() && !joined.HasPitchOrSpeed();
        for (const auto& take : clip->StudioTakes()) {
            const auto anchor = RebaseTake(*clip, joined, take->StudioAnchor(), rendered);
            auto folder = std::find_if(folders.begin(), folders.end(), [&](const Folder& saved) {
                const auto old = saved.audio->StudioAnchor();
                return old.start == anchor.start && old.frames == anchor.frames && SameTakeAudio(*saved.audio, *take);
            });
            if (folder == folders.end()) {
                auto copy = WaveClip::NewSharedFrom(*take, factory, false, true);
                copy->SetStudioAnchor(anchor);
                folders.push_back({ std::move(copy), {} });
                folder = std::prev(folders.end());
            }
            if (anchor.detached) {
                // A rendered half must stay detached even if its unrendered
                // sibling also contains the original archive.
                folder->audio->SetStudioAnchor(anchor);
                continue;
            }
            // Only the outer handles survive Join. Track the parts of this
            // punch contributed by matching clips, in frames relative to it.
            const auto first = clip->GetPlayStartTime() == joined.GetPlayStartTime()
                ? 0LL : clip->TimeToSamples(clip->GetTrimLeft()).as_long_long();
            const auto last = clip->GetPlayEndTime() == joined.GetPlayEndTime()
                ? clip->GetSequence(0)->GetNumSamples().as_long_long()
                : clip->TimeToSamples(clip->GetPlayEndTime() - clip->GetSequenceStartTime()).as_long_long();
            const auto origin = take->StudioAnchor().start;
            folder->spans.emplace_back(first - origin, last - origin);
        }
    }
    WaveClipHolders restored;
    for (auto& folder : folders) {
        // A gap or an unrelated clip can fill the remaining time without
        // containing any of the punch. Allow extraction but never overwrite it.
        std::sort(folder.spans.begin(), folder.spans.end());
        long long covered = 0;
        for (const auto& [first, last] : folder.spans) {
            if (first > covered) break;
            covered = std::max(covered, last);
        }
        auto anchor = folder.audio->StudioAnchor();
        if (covered < anchor.frames) {
            anchor.detached = true;
            folder.audio->SetStudioAnchor(anchor);
        }
        restored.push_back(std::move(folder.audio));
    }
    joined.StudioTakes() = std::move(restored);
}
}

/*! @excsafety{Weak} */
void WaveTrack::Join(double t0, double t1, const ProgressReporter& reportProgress, bool evenIfPitchOrSpeedMismatch)
{
    // Merge all WaveClips overlapping selection into one
    const auto& intervals = Intervals();
    IntervalHolders originalSources;

    {
        IntervalHolders intervalsToJoin;
        for (const auto& interval : intervals) {
            if (interval->IntersectsPlayRegion(t0, t1)) {
                intervalsToJoin.push_back(interval);
            }
        }
        if (intervalsToJoin.size() < 2u) {
            return;
        }
        if (std::any_of(
                intervalsToJoin.begin() + 1, intervalsToJoin.end(),
                [first = intervalsToJoin[0]](const auto& interval) {
            return !first->HasEqualPitchAndSpeed(*interval);
        })) {
            if (!evenIfPitchOrSpeedMismatch) {
                return;
            }
            ApplyPitchAndSpeedOnIntervals(intervalsToJoin, reportProgress);
            // A rendered half no longer has its hidden prefix. Rebase shared
            // punches once from the originals, before either half clamps them.
            originalSources = std::move(intervalsToJoin);
        }
    }

    IntervalHolders clipsToDelete;
    IntervalHolder newClip{};

    const auto rate = GetRate();
    for (const auto& clip: intervals) {
        if (clip->IntersectsPlayRegion(t0, t1)) {
            // Put in sorted order
            auto it = clipsToDelete.begin(), end = clipsToDelete.end();
            for (; it != end; ++it) {
                if ((*it)->GetPlayStartTime() > clip->GetPlayStartTime()) {
                    break;
                }
            }
            //wxPrintf("Insert clip %.6f at position %d\n", clip->GetStartTime(), i);
            clipsToDelete.insert(it, clip);
        }
    }

    //if there are no clips to delete, nothing to do
    if (clipsToDelete.empty()) {
        return;
    }

    const auto firstToDelete = clipsToDelete[0].get();
    auto t = firstToDelete->GetPlayStartTime();
    auto previousEnd = TimeToLongSamples(t);
    //preserve left trim data if any
    newClip = CreateClip(
        firstToDelete->GetPlayStartTime(),
        firstToDelete->GetName());
    CopyStudioSettings(*newClip, *firstToDelete);

    for (const auto& clip : clipsToDelete) {
        // wxPrintf("t=%.6f adding clip (offset %.6f, %.6f ... %.6f)\n",
        //       t, clip->GetOffset(), clip->GetStartTime(),
        //       clip->GetEndTime());

        // Count gaps between the original clips on the track's sample grid.
        // The intermediate paste can round short on a stretched clip, even
        // though the two pieces touch exactly on the timeline.
        const auto gap = TimeToLongSamples(clip->GetPlayStartTime()) - previousEnd;
        previousEnd = TimeToLongSamples(clip->GetPlayEndTime());
        if (gap > 0) {
            const auto addedSilence = LongSamplesToTime(gap);
            // wxPrintf("Adding %.6f seconds of silence\n");
            auto offset = clip->GetPlayStartTime();
            auto value = clip->GetEnvelope().GetValue(offset);
            newClip->AppendSilence(addedSilence, value);
            t = newClip->GetPlayEndTime();
        }

        // wxPrintf("Pasting at %.6f\n", t);
        if (!newClip->Paste(t, *clip))
            throw std::runtime_error("Could not join these clips without losing audio.");

        t = newClip->GetPlayEndTime();

        RemoveClip(FindClip(*clip));
    }

    RebuildJoinedEnvelope(*newClip, clipsToDelete, rate);
    RestoreJoinedTakes(*newClip, originalSources.empty() ? clipsToDelete : originalSources, mpFactory);

    InsertInterval(move(newClip), false);
}

/*! @excsafety{Partial}
-- Some prefix (maybe none) of the buffer is appended,
and no content already flushed to disk is lost. */
bool WaveChannel::AppendBuffer(constSamplePtr buffer, sampleFormat format,
                               size_t len, unsigned stride, sampleFormat effectiveFormat)
{
    const size_t iChannel = GetChannelIndex();
    return GetTrack()
           .Append(iChannel, buffer, format, len, stride, effectiveFormat);
}

/*! @excsafety{Partial}
-- Some prefix (maybe none) of the buffer is appended,
and no content already flushed to disk is lost. */
bool WaveChannel::Append(constSamplePtr buffer, sampleFormat format,
                         size_t len)
{
    const size_t iChannel = GetChannelIndex();
    return GetTrack()
           .Append(iChannel, buffer, format, len, 1, widestSampleFormat);
}

/*! @excsafety{Partial}
-- Some prefix (maybe none) of the buffer is appended,
and no content already flushed to disk is lost. */
bool WaveTrack::Append(size_t iChannel,
                       constSamplePtr buffer, sampleFormat format,
                       size_t len, unsigned int stride, sampleFormat effectiveFormat)
{
    assert(iChannel < NChannels());
    auto pTrack = this;
    constSamplePtr buffers[]{ buffer };
    auto pClip = RightmostOrNewClip();
    return pClip->Append(iChannel, 1,
                         buffers, format, len, stride, effectiveFormat);
}

size_t WaveTrack::GetBestBlockSize(sampleCount s) const
{
    auto bestBlockSize = GetMaxBlockSize();

    for (const auto& clip : Intervals()) {
        auto startSample = clip->GetPlayStartSample();
        auto endSample = clip->GetPlayEndSample();
        if (s >= startSample && s < endSample) {
            // ignore extra channels (this function will soon be removed)
            bestBlockSize
                =clip->GetBestBlockSize(s - clip->GetSequenceStartSample());
            break;
        }
    }

    return bestBlockSize;
}

size_t WaveTrack::GetMaxBlockSize() const
{
    const auto clips = Intervals();
    auto maxblocksize = std::accumulate(clips.begin(), clips.end(), size_t {},
                                        [](size_t acc, auto pClip){
        return std::max(acc, pClip->GetMaxBlockSize());
    });

    if (maxblocksize == 0) {
        // We really need the maximum block size, so create a
        // temporary sequence to get it.
        maxblocksize
            =Sequence{ mpFactory, SampleFormats{ GetSampleFormat(), GetSampleFormat() } }
        .GetMaxBlockSize();
    }

    wxASSERT(maxblocksize > 0);

    return maxblocksize;
}

size_t WaveTrack::GetIdealBlockSize()
{
    // ignore extra channels (this function will soon be removed)
    return (*NewestOrNewClip()->Channels().begin())->GetClip()
           .GetSequence(0)->GetIdealBlockSize();
}

// TODO restore a proper exception safety guarantee; comment below is false
// because failure might happen after only one channel is done
/*! @excsafety{Mixed} */
/*! @excsafety{No-fail} -- The rightmost clip will be in a flushed state. */
/*! @excsafety{Partial}
-- Some initial portion (maybe none) of the append buffer of the rightmost
clip gets appended; no previously saved contents are lost. */
void WaveTrack::Flush()
{
    if (NIntervals() == 0) {
        return;
    }
    // After appending, presumably.  Do this to the clip that gets appended.
    GetRightmostClip()->Flush();
}

void WaveTrack::RepairChannels()
{
    for (auto pInterval : Intervals()) {
        pInterval->RepairChannels();
    }
}

void WaveTrack::SetLegacyFormat(sampleFormat format)
{
    mLegacyFormat = format;
}

const ChannelGroup* WaveTrack::FindChannelGroup() const
{
    return this;
}

bool WaveTrack::GetMute() const
{
    return PlayableTrack::GetMute();
}

bool WaveTrack::GetSolo() const
{
    return PlayableTrack::GetSolo();
}

const char* WaveTrack::WaveTrack_tag = "wavetrack";

static constexpr auto Offset_attr = "offset";
static constexpr auto Rate_attr = "rate";
static constexpr auto Volume_attr
    ="gain"; // https://github.com/audacity/audacity/issues/7097: keep
             // backward-compatibility with older projects.
static constexpr auto Pan_attr = "pan";
static constexpr auto Linked_attr = "linked";
static constexpr auto SampleFormat_attr = "sampleformat";
static constexpr auto Channel_attr = "channel"; // write-only!

bool WaveTrack::HandleXMLTag(const std::string_view& tag, const AttributesList& attrs)
{
    if (tag == WaveTrack_tag) {
        double dblValue;
        long nValue;

        for (const auto& pair : attrs) {
            const auto& attr = pair.first;
            const auto& value = pair.second;

            if (attr == Rate_attr) {
                // mRate is an int, but "rate" in the project file is a float.
                if (!value.TryGet(dblValue)
                    || (dblValue < 1.0) || (dblValue > 1000000.0)) { // allow a large range to be read
                    return false;
                }

                // Defer the setting of rate until LinkConsistencyFix
                mLegacyRate = lrint(dblValue);
            } else if (attr == Offset_attr && value.TryGet(dblValue)) {
                // Offset is only relevant for legacy project files. The value
                // is cached until the actual WaveClip containing the legacy
                // track is created.
                mLegacyProjectFileOffset = dblValue;
            } else if (this->WritableSampleTrack::HandleXMLAttribute(attr, value)) {
            } else if (this->Track::HandleCommonXMLAttribute(attr, value)) {
            } else if (attr == "studioextratail" && value.TryGet(dblValue)) {
                if (dblValue >= 0 && dblValue <= 120) SetStudioTail(dblValue);
            } else if (attr == "studiovoicekey" && value.IsStringView()) {
                auto key = value.ToWString();
                if (key.size() <= 64) SetStudioVoiceKey(key);
            } else if (attr == "studioroute" && value.IsStringView()) {
                auto route = value.ToWString();
                if (route.size() <= 4194304) SetStudioRoute(route);
            } else if (attr == "studioduck" && value.IsStringView()) {
                std::istringstream input(wxString(value.ToWString()).ToStdString());
                input.imbue(std::locale::classic());
                auto& points = WaveTrackData::Get(*this).duck.points;
                double time = 0, level = 0;
                while (input >> time >> level) {
                    if (!std::isfinite(time) || !std::isfinite(level) || time < 0 || time > 86400 ||
                        level < 0 || level > 1 || points.size() >= 100000 ||
                        (!points.empty() && time <= points.back().first)) return false;
                    points.emplace_back(time,level);
                }
                if (!input.eof()) return false;
            } else if (attr == "studioducksettings" && value.IsStringView()) {
                WaveTrackData::Get(*this).duck.settings = value.ToWString();
            } else if (attr == Volume_attr && value.TryGet(dblValue)) {
                DoSetVolume(dblValue);
            } else if (attr == Pan_attr && value.TryGet(dblValue)
                       && (dblValue >= -1.0) && (dblValue <= 1.0)) {
                DoSetPan(dblValue);
            } else if (attr == Linked_attr && value.TryGet(nValue)) {
                SetLinkType(ToLinkType(nValue), false);
            } else if (attr == SampleFormat_attr && value.TryGet(nValue)
                       && Sequence::IsValidSampleFormat(nValue)) {
                //Remember sample format until consistency check is performed.
                SetLegacyFormat(static_cast<sampleFormat>(nValue));
            }
        } // while
        return true;
    }

    return false;
}

void WaveTrack::HandleXMLEndTag(const std::string_view& WXUNUSED(tag))
{
#if 0
    // In case we opened a pre-multiclip project, we need to
    // simulate closing the waveclip tag.
    NewestOrNewClip()->HandleXMLEndTag(WaveClip::WaveClip_tag);
#else
    // File compatibility breaks have intervened long since, and the line above
    // would now have undesirable side effects
#endif
}

XMLTagHandler* WaveTrack::HandleXMLChild(const std::string_view& tag)
{
    if (tag == "studiorender" && !mStudioRender && mLegacyRate > 0) {
        mStudioRender = WaveClip::NewShared(1, mpFactory, floatSample, mLegacyRate, GetProjectTempo(*this));
        return mStudioRender.get();
    }
    if (auto pChild = WaveTrackIORegistry::Get().CallObjectAccessor(tag, *this)) {
        // Deserialize any extra attached structures
        return pChild;
    }

    const auto getClip = [this]() -> WaveClip& {
        return (*NewestOrNewClip()->Channels().begin())->GetClip();
    };

    //
    // This is legacy code (1.2 and previous) and is not called for new projects!
    if (tag == Sequence::Sequence_tag || tag == "envelope") {
        // This is a legacy project, so set the cached offset
        NewestOrNewClip()->SetSequenceStartTime(mLegacyProjectFileOffset);

        // Legacy project file tracks are imported as one single wave clip
        if (tag == Sequence::Sequence_tag) {
            return getClip().GetSequence(0);
        } else if (tag == "envelope") {
            return &getClip().GetEnvelope();
        }
    }

    // JKC... for 1.1.0, one step better than what we had, but still badly broken.
    // If we see a waveblock at this level, we'd better generate a sequence.
    if (tag == Sequence::WaveBlock_tag) {
        // This is a legacy project, so set the cached offset
        NewestOrNewClip()->SetSequenceStartTime(mLegacyProjectFileOffset);
        auto pSeq = getClip().GetSequence(0);
        return pSeq;
    }

    // This is for the new file format (post-1.2)
    if (tag == WaveClip::WaveClip_tag) {
        // Make clips (which don't serialize the rate) consistent with channel rate,
        // though the consistency check of channels with each other remains to do.
        // Not all `WaveTrackData` fields are properly initialized by now,
        // use deserialization helpers.
        auto clip = WaveClip::NewShared(1, mpFactory, mLegacyFormat, mLegacyRate, GetProjectTempo(*this));
        const auto xmlHandler = clip.get();
        auto& clips = NarrowClips();
        clips.push_back(std::move(clip));
        Publish({ clips.back(), WaveTrackMessage::Deserialized });
        return xmlHandler;
    }

    return nullptr;
}

void WaveTrack::WriteXML(XMLWriter& xmlFile) const
// may throw
{
    const auto channels = Channels();
    size_t iChannel = 0,
           nChannels = channels.size();
    for (const auto pChannel : channels) {
        WriteOneXML(*pChannel, xmlFile, iChannel++, nChannels);
    }
}

void WaveTrack::WriteOneXML(const WaveChannel& channel, XMLWriter& xmlFile,
                            size_t iChannel, size_t nChannels)
// may throw
{
    // Track data has always been written using channel-major iteration.
    // Do it still this way for compatibility.

    // Some values don't vary independently in channels but have been written
    // redundantly for each channel.  Keep doing this in 3.4 and later in case
    // a project is opened in an earlier version.

    xmlFile.StartTag(WaveTrack_tag);
    auto& track = channel.GetTrack();

    // Name, selectedness, etc. are channel group properties
    track.Track::WriteCommonXMLAttributes(xmlFile);

    // Write the "channel" attribute so earlier versions can interpret stereo
    // tracks, but this version doesn't read it
    {
        enum ChannelType {
            LeftChannel = 0,
            RightChannel = 1,
            MonoChannel = 2
        };
        const auto channelType = (nChannels == 0)
                                 ? MonoChannel
                                 : (iChannel == 0)
                                 ? LeftChannel
                                 : RightChannel;
        xmlFile.WriteAttr(Channel_attr, channelType);
    }

    // The "linked" flag is used to define the beginning of a channel group
    // that isn't mono
    const auto linkType = static_cast<int>(
        (iChannel == 0) && (nChannels == 2)
        ? LinkType::Aligned
        : LinkType::None);
    xmlFile.WriteAttr(Linked_attr, linkType);

    // VS: trying to save tracks that didn't pass all necessary
    // initializations on project read from the disk.
    const auto useLegacy = track.mLegacyRate != 0;

    // More channel group properties written redundantly
    track.WritableSampleTrack::WriteXMLAttributes(xmlFile);
    xmlFile.WriteAttr(Rate_attr, useLegacy ? track.mLegacyRate : track.GetRate());
    xmlFile.WriteAttr(Volume_attr, static_cast<double>(track.GetVolume()));
    xmlFile.WriteAttr(Pan_attr, static_cast<double>(track.GetPan()));
    if (track.StudioTail() > 0) xmlFile.WriteAttr("studioextratail", track.StudioTail(), 12);
    if (!track.StudioVoiceKey().empty()) xmlFile.WriteAttr("studiovoicekey", track.StudioVoiceKey());
    if (!track.StudioRoute().empty()) xmlFile.WriteAttr("studioroute", track.StudioRoute());
    const auto& duck = track.GetDuck();
    if (!duck.points.empty()) {
        std::ostringstream out;
        out.imbue(std::locale::classic());
        out << std::setprecision(17);
        for (const auto& p : duck.points) out << p.first << ' ' << p.second << ' ';
        xmlFile.WriteAttr("studioduck", wxString::FromUTF8(out.str()));
        xmlFile.WriteAttr("studioducksettings", duck.settings);
    }
    xmlFile.WriteAttr(SampleFormat_attr, static_cast<long>(useLegacy ? track.mLegacyFormat : track.GetSampleFormat()));

    // Other persistent data specified elsewhere;
    // NOT written redundantly any more
    if (iChannel == 0) {
        WaveTrackIORegistry::Get().CallWriters(track, xmlFile);
    }

    for (const auto& clip : channel.Intervals()) {
        clip->WriteXML(xmlFile);
    }
    if (track.mStudioRender && track.mStudioRender->NChannels() == nChannels) {
        track.mStudioRender->WriteXML(iChannel, xmlFile, true);
    }

    xmlFile.EndTag(WaveTrack_tag);
}

std::optional<TranslatableString> WaveTrack::GetErrorOpening() const
{
    for (const auto& pClip : Intervals()) {
        const auto width = pClip->NChannels();
        for (size_t ii = 0; ii < width; ++ii) {
            if (pClip->GetSequence(ii)->GetErrorOpening()) {
                return TranslatableString("wave-track", "A track has a corrupted sample sequence.");
            }
        }
    }

    return {};
}

auto WaveTrack::GetLeftmostClip() -> IntervalHolder
{
    auto clips = Intervals();
    if (clips.empty()) {
        return nullptr;
    }
    const auto begin = clips.begin(),
               iter = std::min_element(begin, clips.end(),
                                       [](const auto& a, const auto b) {
        return a->GetPlayStartTime() < b->GetPlayStartTime();
    });
    return GetClip(std::distance(begin, iter));
}

auto WaveTrack::GetLeftmostClip() const -> IntervalConstHolder
{
    return const_cast<WaveTrack&>(*this).GetLeftmostClip();
}

auto WaveTrack::GetRightmostClip() -> IntervalHolder
{
    auto clips = Intervals();
    if (clips.empty()) {
        return nullptr;
    }
    const auto begin = clips.begin(),
               iter = std::max_element(begin, clips.end(),
                                       [](const auto& a, const auto b) {
        return a->GetPlayEndTime() < b->GetPlayEndTime();
    });
    return GetClip(std::distance(begin, iter));
}

auto WaveTrack::GetRightmostClip() const -> IntervalConstHolder
{
    return const_cast<WaveTrack&>(*this).GetRightmostClip();
}

ClipConstHolders WaveTrack::GetClipInterfaces() const
{
    auto clips = Intervals();
    return { clips.begin(), clips.end() };
}

double WaveChannel::GetStartTime() const
{
    return GetTrack().GetStartTime();
}

double WaveTrack::GetStartTime() const
{
    return ChannelGroup::GetStartTime();
}

double WaveChannel::GetEndTime() const
{
    return GetTrack().GetEndTime();
}

double WaveTrack::GetEndTime() const
{
    const auto end = ChannelGroup::GetEndTime();
    return mStudioRender ? std::max(end, mStudioRender->GetPlayEndTime()) : end;
}

std::string WaveTrack::StudioInputs() const
{
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << std::setprecision(17) << NChannels() << ' ' << GetRate();
    for (const auto& clip : Intervals()) {
        out << ' ' << static_cast<int64_t>(clip->GetId()) << ' ' << clip->GetVersion()
            << ' ' << clip->GetPlayStartTime() << ' ' << clip->GetPlayEndTime()
            << ' ' << clip->GetTrimLeft() << ' ' << clip->GetTrimRight()
            << ' ' << clip->GetCentShift() << ' ' << clip->GetStretchRatio()
            << ' ' << clip->GetEnvelope().GetVersion() << ' ' << clip->IsClipMuted()
            << ' ' << clip->GetStudioRack().ToStdString();
    }
    for (const auto& p : GetDuck().points) out << ' ' << p.first << ' ' << p.second;
    return out.str();
}

void WaveTrack::SetStudioRender(WaveClipHolder clip)
{
    mStudioPlayback.reset();
    mStudioRender = std::move(clip);
    mStudioInputs = mStudioRender ? StudioInputs() : std::string{};
}

void WaveTrack::CheckStudioRender()
{
    if (mStudioRender && mStudioInputs != StudioInputs()) SetStudioRender({});
    SyncStudioFader();
}

void WaveTrack::SyncStudioFader() const
{
    if (!mStudioPlayback) return;
    mStudioPlayback->SetVolume(GetVolume());
    mStudioPlayback->SetPan(GetPan());
    mStudioPlayback->SetMute(GetMute());
    mStudioPlayback->SetSolo(GetSolo());
    mStudioPlayback->SetStudioRoute(StudioRoute());
}

const WaveTrack& WaveTrack::ForStudioPlayback() const
{
    if (!mStudioRender) return *this;
    if (!mStudioPlayback) {
        auto wet = Create(mpFactory, floatSample, GetRate());
        if (NChannels() == 2) wet->CreateRight();
        wet->CopyPlaybackId(*this);
        wet->InsertInterval(mStudioRender, false);
        mStudioPlayback = std::move(wet);
    }
    SyncStudioFader();
    return *mStudioPlayback;
}

bool WaveChannel::DoGet(size_t iChannel, size_t nBuffers,
                        const samplePtr buffers[], sampleFormat format,
                        sampleCount start, size_t len, bool backwards, fillFormat fill,
                        bool mayThrow, sampleCount* pNumWithinClips) const
{
    // These two assertions still remain after the great wide wave track and clip
    // refactoring!
    assert(iChannel == 0);
    assert(nBuffers <= 1);
    return GetTrack().DoGet(GetChannelIndex(), std::min<size_t>(nBuffers, 1),
                            buffers, format, start, len, backwards, fill, mayThrow, pNumWithinClips);
}

//
// Getting/setting samples.  The sample counts here are
// expressed relative to t=0.0 at the track's sample rate.
//

bool WaveTrack::DoGet(size_t iChannel, size_t nBuffers,
                      const samplePtr buffers[], sampleFormat format,
                      sampleCount start, size_t len, bool backwards, fillFormat fill,
                      bool mayThrow, sampleCount* pNumWithinClips) const
{
    const auto nChannels = NChannels();
    assert(iChannel + nBuffers <= nChannels); // precondition
    return std::all_of(buffers, buffers + nBuffers, [&](samplePtr buffer) {
        const auto result = GetOne(mClips, iChannel++,
                                   buffer, format, start, len, backwards, fill, mayThrow,
                                   pNumWithinClips);
        return result;
    });
}

bool WaveTrack::GetOne(const WaveClipHolders& clips, size_t iChannel,
                       samplePtr buffer, sampleFormat format, sampleCount start, size_t len,
                       bool backwards, fillFormat fill, bool mayThrow,
                       sampleCount* pNumWithinClips) const
{
    if (backwards) {
        start -= len;
    }
    // Simple optimization: When this buffer is completely contained within one clip,
    // don't clear anything (because we won't have to). Otherwise, just clear
    // everything to be on the safe side.
    bool doClear = true;
    bool result = true;
    sampleCount samplesCopied = 0;
    for (const auto& clip: clips) {
        if (start >= clip->GetPlayStartSample() && start + len <= clip->GetPlayEndSample()) {
            doClear = false;
            break;
        }
    }
    if (doClear) {
        // Usually we fill in empty space with zero
        if (fill == FillFormat::fillZero) {
            ClearSamples(buffer, format, 0, len);
        }
        // but we don't have to.
        else if (fill == FillFormat::fillTwo) {
            wxASSERT(format == floatSample);
            float* pBuffer = (float*)buffer;
            for (size_t i=0; i < len; i++) {
                pBuffer[i]=2.0f;
            }
        } else {
            wxFAIL_MSG(wxT("Invalid fill format"));
        }
    }

    // Iterate the clips.  They are not necessarily sorted by time.
    for (const auto& clip: clips) {
        auto clipStart = clip->GetPlayStartSample();
        auto clipEnd = clip->GetPlayEndSample();

        if (clipEnd > start && clipStart < start + len) {
            if (clip->HasPitchOrSpeed()) {
                return false;
            }

            // Clip sample region and Get/Put sample region overlap
            auto samplesToCopy
                =std::min(start + len - clipStart, clip->GetVisibleSampleCount());
            auto startDelta = clipStart - start;
            decltype(startDelta) inclipDelta = 0;
            if (startDelta < 0) {
                inclipDelta = -startDelta; // make positive value
                samplesToCopy -= inclipDelta;
                // samplesToCopy is now either len or
                //    (clipEnd - clipStart) - (start - clipStart)
                //    == clipEnd - start > 0
                // samplesToCopy is not more than len
                //
                startDelta = 0;
                // startDelta is zero
            } else {
                // startDelta is nonnegative and less than len
                // samplesToCopy is positive and not more than len
            }

            if (!clip->GetSamples(iChannel,
                                  (samplePtr)(((char*)buffer)
                                              + startDelta.as_size_t()
                                              * SAMPLE_SIZE(format)),
                                  format, inclipDelta, samplesToCopy.as_size_t(), mayThrow)) {
                result = false;
            } else {
                samplesCopied += samplesToCopy;
            }
        }
    }
    if (pNumWithinClips) {
        *pNumWithinClips = samplesCopied;
    }
    if (result == true && backwards) {
        ReverseSamples(buffer, format, 0, len);
    }
    return result;
}

ChannelGroupSampleView
WaveTrack::GetSampleView(double t0, double t1, bool mayThrow) const
{
    ChannelGroupSampleView result;
    for (const auto& channel : Channels()) {
        result.push_back(channel->GetSampleView(t0, t1, mayThrow));
    }
    return result;
}

ChannelSampleView
WaveChannel::GetSampleView(double t0, double t1, bool mayThrow) const
{
    std::vector<std::shared_ptr<const WaveClipChannel> >
    intersectingIntervals;
    for (const auto& interval : Intervals()) {
        if (interval->Intersects(t0, t1)) {
            intersectingIntervals.push_back(interval);
        }
    }
    if (intersectingIntervals.empty()) {
        return { AudioSegmentSampleView { (TimeToLongSamples(t1) - TimeToLongSamples(t0)).as_size_t() } };
    }
    std::sort(
        intersectingIntervals.begin(), intersectingIntervals.end(),
        [](const auto& a, const auto& b) { return a->Start() < b->Start(); });
    std::vector<AudioSegmentSampleView> segments;
    segments.reserve(2 * intersectingIntervals.size() + 1);
    for (auto i = 0u; i < intersectingIntervals.size(); ++i) {
        const auto& interval = intersectingIntervals[i];
        const auto intervalStartTime = interval->Start();
        if (t0 < intervalStartTime) {
            const auto numSamples = TimeToLongSamples(intervalStartTime - t0);
            segments.push_back(AudioSegmentSampleView { numSamples.as_size_t() });
            t0 = intervalStartTime;
        }
        const auto intervalT0 = t0 - intervalStartTime;
        const auto intervalT1 = std::min(t1, interval->End()) - intervalStartTime;
        if (intervalT1 > intervalT0) {
            auto newSegment
                =interval->GetSampleView(intervalT0, intervalT1, mayThrow);
            t0 += intervalT1 - intervalT0;
            segments.push_back(std::move(newSegment));
        }
        if (t0 == t1) {
            break;
        }
    }
    if (t0 < t1) {
        segments.push_back(AudioSegmentSampleView {
            (TimeToLongSamples(t1) - TimeToLongSamples(t0)).as_size_t() });
    }
    return segments;
}

/*! @excsafety{Weak} */
bool WaveChannel::Set(constSamplePtr buffer, sampleFormat format,
                      sampleCount start, size_t len, sampleFormat effectiveFormat)
{
    for (const auto& clip: Intervals()) {
        auto clipStart = clip->GetPlayStartSample();
        auto clipEnd = clip->GetPlayEndSample();

        if (clipEnd > start && clipStart < start + len) {
            // Test as also in WaveTrack::GetOne()
            if (clip->HasPitchOrSpeed()) {
                return false;
            }

            // Clip sample region and Get/Put sample region overlap
            auto samplesToCopy
                =std::min(start + len - clipStart, clip->GetVisibleSampleCount());
            auto startDelta = clipStart - start;
            decltype(startDelta) inclipDelta = 0;
            if (startDelta < 0) {
                inclipDelta = -startDelta; // make positive value
                samplesToCopy -= inclipDelta;
                // samplesToCopy is now either len or
                //    (clipEnd - clipStart) - (start - clipStart)
                //    == clipEnd - start > 0
                // samplesToCopy is not more than len
                //
                startDelta = 0;
                // startDelta is zero
            } else {
                // startDelta is nonnegative and less than len
                // samplesToCopy is positive and not more than len
            }

            clip->SetSamples(
                buffer + startDelta.as_size_t() * SAMPLE_SIZE(format),
                format, inclipDelta, samplesToCopy.as_size_t(), effectiveFormat);
        }
    }
    return true;
}

sampleFormat WaveChannel::WidestEffectiveFormat() const
{
    return GetTrack().WidestEffectiveFormat();
}

sampleFormat WaveTrack::WidestEffectiveFormat() const
{
    auto result = narrowestSampleFormat;
    for (const auto& pClip : Intervals()) {
        result = std::max(result, pClip->GetSampleFormats().Effective());
    }
    return result;
}

bool WaveChannel::HasTrivialEnvelope() const
{
    return GetTrack().HasTrivialEnvelope();
}

bool WaveTrack::HasTrivialEnvelope() const
{
    if (!GetDuck().points.empty()) return false;
    auto pTrack = this;
    if (!pTrack) {
        return false;
    }
    auto clips = pTrack->Intervals();
    return std::all_of(clips.begin(), clips.end(),
                       [](const auto& pClip){ return !pClip->IsClipMuted() && pClip->GetEnvelope().IsTrivial(); });
}

void WaveChannel::GetEnvelopeValues(
    double* buffer, size_t bufferLen, double t0, bool backwards) const
{
    return GetTrack().GetEnvelopeValues(buffer, bufferLen, t0, backwards);
}

void WaveTrack::GetEnvelopeValues(
    double* buffer, size_t bufferLen, double t0, bool backwards) const
{
    auto pTrack = this;
    if (!pTrack) {
        return;
    }

    if (backwards) {
        t0 -= bufferLen / pTrack->GetRate();
    }
    // The output buffer corresponds to an unbroken span of time which the callers expect
    // to be fully valid.  As clips are processed below, the output buffer is updated with
    // envelope values from any portion of a clip, start, end, middle, or none at all.
    // Since this does not guarantee that the entire buffer is filled with values we need
    // to initialize the entire buffer to a default value.
    //
    // This does mean that, in the cases where a usable clip is located, the buffer value will
    // be set twice.  Unfortunately, there is no easy way around this since the clips are not
    // stored in increasing time order.  If they were, we could just track the time as the
    // buffer is filled.
    for (decltype(bufferLen) i = 0; i < bufferLen; i++) {
        buffer[i] = 1.0;
    }

    double startTime = t0;
    const auto rate = pTrack->GetRate();
    auto tstep = 1.0 / rate;
    double endTime = t0 + tstep * bufferLen;
    for (const auto& clip: pTrack->Intervals()) {
        // IF clip intersects startTime..endTime THEN...
        auto dClipStartTime = clip->GetPlayStartTime();
        auto dClipEndTime = clip->GetPlayEndTime();
        if ((dClipStartTime < endTime) && (dClipEndTime > startTime)) {
            auto rbuf = buffer;
            auto rlen = bufferLen;
            auto rt0 = t0;

            if (rt0 < dClipStartTime) {
                // This is not more than the number of samples in
                // (endTime - startTime) which is bufferLen:
                auto nDiff = (sampleCount)floor((dClipStartTime - rt0) * rate + 0.5);
                auto snDiff = nDiff.as_size_t();
                rbuf += snDiff;
                wxASSERT(snDiff <= rlen);
                rlen -= snDiff;
                rt0 = dClipStartTime;
            }

            if (rt0 + rlen * tstep > dClipEndTime) {
                auto nClipLen = clip->GetPlayEndSample() - clip->GetPlayStartSample();

                if (nClipLen <= 0) { // Testing for bug 641, this problem is consistently '== 0', but doesn't hurt to check <.
                    return;
                }

                // This check prevents problem cited in http://bugzilla.audacityteam.org/show_bug.cgi?id=528#c11,
                // Gale's cross_fade_out project, which was already corrupted by bug 528.
                // This conditional prevents the previous write past the buffer end, in clip->GetEnvelope() call.
                // Never increase rlen here.
                // PRL bug 827:  rewrote it again
                rlen = limitSampleBufferSize(rlen, nClipLen);
                rlen = std::min(rlen, size_t(floor(0.5 + (dClipEndTime - rt0) / tstep)));
            }
            // Samples are obtained for the purpose of rendering a wave track,
            // so quantize time
            if (clip->IsClipMuted()) {
                std::fill_n(rbuf, rlen, 0.);
            } else {
                clip->GetEnvelope().GetValues(rbuf, rlen, rt0, tstep);
            }
        }
    }
    const auto& points = GetDuck().points;
    if (!points.empty()) {
        const auto find = [&](double time) {
            return std::lower_bound(points.begin(), points.end(), time,
                [](const auto& p, double x) { return p.first < x; });
        };
        auto previous = guideClock.Position(t0);
        auto next = find(previous);
        for (size_t i = 0; i < bufferLen; ++i) {
            const double x = guideClock.Position(t0 + i * tstep);
            if (x < previous) next = find(x);
            previous = x;
            while (next != points.end() && next->first < x) ++next;
            if (next == points.begin()) buffer[i] *= next->second;
            else if (next == points.end()) buffer[i] *= points.back().second;
            else {
                const auto& prev = *(next-1);
                const auto mix = (x-prev.first)/(next->first-prev.first);
                buffer[i] *= prev.second + mix * (next->second - prev.second);
            }
        }
    }
    if (backwards) {
        std::reverse(buffer, buffer + bufferLen);
    }
}

// When the time is both the end of a clip and the start of the next clip, the
// latter clip is returned.
auto WaveTrack::GetClipAtTime(double time) const -> IntervalConstHolder
{
    const auto clips = SortedClipArray();
    auto p = std::find_if(
        clips.rbegin(), clips.rend(), [&](const auto& pClip) {
        return pClip->WithinPlayRegion(time);
    });
    return p != clips.rend() ? *p : nullptr;
}

WaveTrack::IntervalConstHolders
WaveTrack::GetSortedClipsIntersecting(double t0, double t1) const
{
    assert(t0 <= t1);
    WaveTrack::IntervalConstHolders result;
    const auto clips = SortedClipArray();
    std::copy_if(
        clips.begin(), clips.end(), back_inserter(result),
        [&](const auto& pClip) { return pClip->IntersectsPlayRegion(t0, t1); });
    return result;
}

WaveTrack::IntervalConstHolder WaveTrack::GetSortedClipByIndex(size_t index) const
{
    const auto clips = SortedClipArray();
    return index < clips.size() ? clips[index] : nullptr;
}

auto WaveTrack::CreateClip(double offset, const wxString& name,
                           const Interval* pToCopy, bool copyCutlines) -> IntervalHolder
{
    if (pToCopy) {
        constexpr auto backup = false;
        auto pNewClip
            =WaveClip::NewSharedFrom(*pToCopy, mpFactory, copyCutlines, backup);
        pNewClip->SetName(name);
        pNewClip->SetSequenceStartTime(offset);
        return pNewClip;
    } else {
        return DoCreateClip(offset, name);
    }
}

auto WaveTrack::CopyClip(const Interval& toCopy, bool copyCutlines)
-> IntervalHolder
{
    return CreateClip(toCopy.GetSequenceStartTime(),
                      toCopy.GetName(), &toCopy, copyCutlines);
}

void WaveTrack::CreateRight()
{
    mRightChannel.emplace(*this);
}

auto WaveTrack::DoCreateClip(double offset, const wxString& name) const
-> WaveClipHolder
{
    auto clip = WaveClip::NewShared(NChannels(), mpFactory, GetSampleFormat(), GetRate());
    clip->SetName(name);
    clip->SetSequenceStartTime(offset);

    const auto& tempo = GetProjectTempo(*this);
    if (tempo.has_value()) {
        clip->OnProjectTempoChange(std::nullopt, *tempo);
    }
    assert(clip->NChannels() == NChannels());
    return clip;
}

auto WaveTrack::NewestOrNewClip() -> IntervalHolder
{
    const auto& intervals = Intervals();
    if (intervals.empty()) {
        const auto origin = WaveTrackData::Get(*this).GetOrigin();
        const auto name = MakeNewClipName();
        auto pInterval = CreateClip(origin, name);
        InsertInterval(pInterval, true, true);
        return pInterval;
    } else {
        return mClips.back();
    }
}

/*! @excsafety{No-fail} */
auto WaveTrack::RightmostOrNewClip() -> IntervalHolder
{
    if (mClips.empty()) {
        auto pInterval = CreateClip(
            WaveTrackData::Get(*this).GetOrigin());
        InsertInterval(pInterval, true, true);
        return pInterval;
    } else {
        auto end = mClips.end(),
             it = max_element(mClips.begin(), end,
                              [](const auto& pClip1, const auto& pClip2){
            return pClip1->GetPlayStartTime() < pClip2->GetPlayStartTime();
        });
        assert(it != end);
        return *it;
    }
}

// For internal purposes only
int WaveTrack::GetClipIndex(const Interval& clip) const
{
    int result = 0;
    const auto& clips = Intervals();
    const auto test
        =[&](const auto& pOtherClip){ return &clip == pOtherClip.get(); };
    auto begin = clips.begin(),
         end = clips.end(),
         iter = std::find_if(begin, end, test);
    return std::distance(begin, iter);
}

int WaveTrack::GetNumClips() const
{
    return NarrowClips().size();
}

bool WaveTrack::CanOffsetClips(
    const std::vector<Interval*>& movingClips,
    double amount,
    double* allowedAmount /* = NULL */)
{
    if (allowedAmount) {
        *allowedAmount = amount;
    }

    const auto& moving = [&](Interval* clip){
        // linear search might be improved, but expecting few moving clips
        // compared with the fixed clips
        return movingClips.end()
               != std::find(movingClips.begin(), movingClips.end(), clip);
    };

    for (const auto& c: Intervals()) {
        if (moving(c.get())) {
            continue;
        }
        for (const auto clip : movingClips) {
            if (c->GetPlayStartTime() < clip->GetPlayEndTime() + amount
                && c->GetPlayEndTime() > clip->GetPlayStartTime() + amount) {
                if (!allowedAmount) {
                    return false; // clips overlap
                }
                if (amount > 0) {
                    if (c->GetPlayStartTime() - clip->GetPlayEndTime() < *allowedAmount) {
                        *allowedAmount = c->GetPlayStartTime() - clip->GetPlayEndTime();
                    }
                    if (*allowedAmount < 0) {
                        *allowedAmount = 0;
                    }
                } else {
                    if (c->GetPlayEndTime() - clip->GetPlayStartTime() > *allowedAmount) {
                        *allowedAmount = c->GetPlayEndTime() - clip->GetPlayStartTime();
                    }
                    if (*allowedAmount > 0) {
                        *allowedAmount = 0;
                    }
                }
            }
        }
    }

    if (allowedAmount) {
        if (*allowedAmount == amount) {
            return true;
        }

        // Check if the NEW calculated amount would not violate
        // any other constraint
        if (!CanOffsetClips(movingClips, *allowedAmount, nullptr)) {
            *allowedAmount = 0; // play safe and don't allow anything
            return false;
        } else {
            return true;
        }
    } else {
        return true;
    }
}

bool WaveTrack::CanInsertClip(
    const Interval& candidateClip, double& slideBy, double tolerance) const
{
    const auto& clips = Intervals();
    if (clips.empty()) {
        return true;
    }
    // Find clip in this that overlaps most with `clip`:
    const auto candidateClipStartTime = candidateClip.GetPlayStartTime();
    const auto candidateClipEndTime = candidateClip.GetPlayEndTime();
    const auto t0 = SnapToSample(candidateClipStartTime + slideBy);
    const auto t1 = SnapToSample(candidateClipEndTime + slideBy);
    std::vector<double> overlaps;
    std::transform(
        clips.begin(), clips.end(), std::back_inserter(overlaps),
        [&](const auto& pClip) {
        return pClip->IntersectsPlayRegion(t0, t1)
               ? std::min(pClip->GetPlayEndTime(), t1)
               - std::max(pClip->GetPlayStartTime(), t0)
               : 0.0;
    });
    const auto maxOverlap = std::max_element(overlaps.begin(), overlaps.end());
    if (*maxOverlap > tolerance) {
        return false;
    }
    auto iter = clips.begin();
    std::advance(iter, std::distance(overlaps.begin(), maxOverlap));
    const auto overlappedClip = *iter;
    const auto requiredOffset =  slideBy
                                + *maxOverlap * (overlappedClip->GetPlayStartTime() < t0 ? 1 : -1);
    // Brute-force check to see if there's another clip that'd be in the way.
    if (std::any_of(
            clips.begin(), clips.end(),
            [&](const auto& pClip)
    {
        const auto result = pClip->IntersectsPlayRegion(
            SnapToSample(candidateClipStartTime + requiredOffset),
            SnapToSample(candidateClipEndTime + requiredOffset));
        return result;
    })) {
        return false;
    }
    slideBy = requiredOffset;
    return true;
}

/*! @excsafety{Weak} */
void WaveTrack::Split(double t0, double t1)
{
    SplitAt(t0);
    if (t0 != t1) {
        SplitAt(t1);
    }
}

bool WaveTrack::SplitsSomeClip(double t) const
{
    const auto intervals = Intervals();
    return std::any_of(intervals.begin(), intervals.end(), [t](const auto& interval){ return interval->SplitsPlayRegion(t); });
}

/*! @excsafety{Weak} */
auto WaveTrack::SplitAt(double t) -> std::pair<IntervalHolder, IntervalHolder>
{
    // Test the actual edit position. A click less than half a frame
    // inside the clip can snap back to its edge.
    t = SnapToSample(t);
    for (const auto&& c : Intervals()) {
        if (c->SplitsPlayRegion(t)) {
            auto newClip = CopyClip(*c, true);
            c->TrimRightTo(t);// put t on a sample
            newClip->TrimLeftTo(t);
            auto result = std::pair{ c, newClip };

            // This could invalidate the iterators for the loop!  But we return
            // at once so it's okay
            InsertInterval(move(newClip), false); // transfer ownership
            return result;
        }
    }
    return {};
}

// Can't promise strong exception safety for a pair of tracks together
bool WaveTrack::MergeClips(int clipidx1, int clipidx2)
{
    const auto clip1 = GetClip(clipidx1);
    const auto clip2 = GetClip(clipidx2);

    if (!clip1 || !clip2) {
        return false; // Don't throw, just do nothing.
    }
    if (!clip1->HasEqualPitchAndSpeed(*clip2)) {
        return false;
    }

    // Append data from second clip to first clip
    // use Strong-guarantee
    bool success = clip1->Paste(clip1->GetPlayEndTime(), *clip2);
    assert(success); // assuming clips of the same track must have same width

    // use No-fail-guarantee for the rest
    // Delete second clip
    RemoveInterval(clip2);
    return true;
}

void WaveTrack::ApplyPitchAndSpeedOnIntervals(
    const IntervalHolders& srcIntervals,
    const ProgressReporter& reportProgress)
{
    IntervalHolders dstIntervals;
    dstIntervals.reserve(srcIntervals.size());
    std::transform(
        srcIntervals.begin(), srcIntervals.end(),
        std::back_inserter(dstIntervals), [&](const IntervalHolder& interval) {
        return GetRenderedCopy(interval,
                               reportProgress, mpFactory, GetSampleFormat());
    });

    // If we reach this point it means that no error was thrown - we can replace
    // the source with the destination intervals.
    for (auto i = 0; i < srcIntervals.size(); ++i) {
        ReplaceInterval(srcIntervals[i], dstIntervals[i]);
    }
}

namespace {
bool ClipsAreUnique(const WaveClipHolders& clips)
{
    // This is used only in assertions
    using Set = std::unordered_set<WaveClipHolder>;
    return clips.size() == Set{ clips.begin(), clips.end() }.size();
}
}

void WaveTrack::InsertInterval(const IntervalHolder& clip,
                               bool newClip, bool allowEmpty)
{
    if (clip) {
        constexpr bool backup = false;
        InsertClip(mClips, clip, newClip, backup, allowEmpty);
        // Detect errors resulting in duplicate shared pointers to clips
        assert(ClipsAreUnique(mClips));
    }
}

void WaveTrack::RemoveInterval(const IntervalHolder& interval)
{
    return RemoveInterval(std::const_pointer_cast<const Interval>(interval));
}

void WaveTrack::RemoveInterval(const IntervalConstHolder& interval)
{
    const auto end = mClips.end(),
               iter = find(mClips.begin(), end, interval);
    if (iter != end) {
        mClips.erase(iter);
    }
}

void WaveTrack::ReplaceInterval(
    const IntervalHolder& oldOne, const IntervalHolder& newOne)
{
    assert(newOne == oldOne || FindClip(*newOne) == Intervals().size());
    assert(oldOne->NChannels() == newOne->NChannels());
    RemoveInterval(oldOne);
    InsertInterval(newOne, false);
    newOne->SetName(oldOne->GetName());
}

/*! @excsafety{Weak} -- Partial completion may leave clips at differing sample rates!
*/
void WaveTrack::Resample(int rate, const std::function<void(size_t)>& progressReport)
{
    for (const auto& pClip : Intervals()) {
        pClip->Resample(rate, progressReport);
    }
    DoSetRate(rate);
}

bool WaveTrack::SetFloats(const float* const* buffers,
                          sampleCount start, size_t len, sampleFormat effectiveFormat)
{
    bool result = true;
    size_t ii = 0;
    for (const auto& pChannel : Channels()) {
        const auto buffer = buffers[ii++];
        assert(buffer); // precondition
        result = pChannel->SetFloats(buffer, start, len, effectiveFormat)
                 && result;
    }
    return result;
}

auto WaveTrack::SortedClipArray() const -> IntervalConstHolders
{
    const auto& intervals = Intervals();
    IntervalConstHolders clips{ intervals.begin(), intervals.end() };
    const auto comp = [](const auto& a, const auto& b) {
        return a->GetPlayStartTime() < b->GetPlayStartTime();
    };
    std::sort(clips.begin(), clips.end(), comp);
    return clips;
}

auto WaveTrack::SortedIntervalArray() -> IntervalHolders
{
    const auto& intervals = Intervals();
    IntervalHolders result;
    copy(intervals.begin(), intervals.end(), back_inserter(result));
    sort(result.begin(), result.end(), [](const auto& pA, const auto& pB){
        return pA->GetPlayStartTime() < pB->GetPlayStartTime();
    });
    return result;
}

auto WaveTrack::SortedIntervalArray() const -> IntervalConstHolders
{
    const auto& intervals = Intervals();
    IntervalConstHolders result;
    copy(intervals.begin(), intervals.end(), back_inserter(result));
    sort(result.begin(), result.end(), [](const auto& pA, const auto& pB){
        return pA->GetPlayStartTime() < pB->GetPlayStartTime();
    });
    return result;
}

bool WaveTrack::NoPlayRegionsOverlap() const
{
    const auto clips = SortedIntervalArray();
    for (size_t i = 1; i < clips.size(); ++i) {
        if (clips[i - 1]->GetPlayEndTime() > clips[i]->GetPlayStartTime()) {
            return false;
        }
    }
    return true;
}

void WaveTrack::ZipClips(bool mustAlign)
{
    const auto pOwner = GetOwner();
    assert(GetOwner()); // pre
    assert(NChannels() == 1); // pre

    // If deserializing, first un-link the track, so iterator finds the partner.
    SetLinkType(LinkType::None);

    auto iter = pOwner->Find(this);
    assert(this == *iter);
    ++iter;
    assert(iter != pOwner->end()); // pre
    auto pRight = dynamic_cast<WaveTrack*>(*iter);
    assert(pRight && pRight->NChannels() == 1); // pre

    //! Refuse if clips are not well aligned.
    if (mustAlign
        && !AreAligned(this->SortedClipArray(), pRight->SortedClipArray())) {
        return;
    }

    CreateRight();

    if (mStudioRender && pRight->mStudioRender &&
        mStudioRender->GetSequenceSamplesCount() == pRight->mStudioRender->GetSequenceSamplesCount() &&
        mStudioRender->GetPlayStartTime() == pRight->mStudioRender->GetPlayStartTime()) {
        mStudioRender->MakeStereo(std::move(*pRight->mStudioRender),true);
    }
    else mStudioRender.reset();

    // Now steal right side sample data info.  When not requiring alignment,
    // because this is a track that just keeps the sample counts of blocks
    // above 0 for later purposes -- then there is laxity about consistent
    // width of the clips.
    auto iterMe = mClips.begin(),
         endMe = mClips.end();
    auto iterRight = pRight->mClips.begin(),
         endRight = pRight->mClips.end();
    while (iterMe != endMe && iterRight != endRight) {
        (*iterMe)->MakeStereo(std::move(**iterRight), mustAlign);
        ++iterMe;
        ++iterRight;
    }
    assert(!mustAlign || (iterMe == endMe && iterRight == endRight));

    while (iterRight != endRight) {
        // Leftover misaligned mono clips
        mClips.emplace_back(move(*iterRight));
        ++iterRight;
    }

    this->MergeChannelAttachments(std::move(*pRight));

    pOwner->Remove(*pRight);
}

static auto TrackFactoryFactory = []( AudacityProject& project ) {
    return std::make_shared< WaveTrackFactory >(
        ProjectRate::Get(project),
        SampleBlockFactory::New(project));
};

static const AudacityProject::AttachedObjects::RegisteredFactory key2{
    TrackFactoryFactory
};

WaveTrackFactory& WaveTrackFactory::Get(AudacityProject& project)
{
    return project.AttachedObjects::Get< WaveTrackFactory >(key2);
}

const WaveTrackFactory& WaveTrackFactory::Get(const AudacityProject& project)
{
    return Get(const_cast< AudacityProject& >(project));
}

WaveTrackFactory& WaveTrackFactory::Reset(AudacityProject& project)
{
    auto result = TrackFactoryFactory(project);
    project.AttachedObjects::Assign(key2, result);
    return *result;
}

void WaveTrackFactory::Destroy(AudacityProject& project)
{
    project.AttachedObjects::Assign(key2, nullptr);
}

StringSetting AudioTrackNameSetting{
    L"/GUI/TrackNames/DefaultTrackName",
    // Computed default value depends on chosen language
    []{ return DefaultName.Translation(); }
};

DEFINE_XML_METHOD_REGISTRY(WaveTrackIORegistry);
