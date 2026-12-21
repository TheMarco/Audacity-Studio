/**********************************************************************

  Audacity: A Digital Audio Editor

  FindClipping.cpp

  Leland Lucius

*******************************************************************//**

\class FindClippingBase
\brief Locates clipping and inserts labels when found

*//*******************************************************************/
#include "FindClippingBase.h"
#include "au3-label-track/AnalysisTracks.h"
#include "au3-basic-ui/BasicUI.h"
#include "au3-effects/EffectOutputTracks.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-wave-track/WaveTrack.h"
#include <cmath>

const EffectParameterMethods& FindClippingBase::Parameters() const
{
    static CapturedParameters<FindClippingBase, Start, Stop> parameters;
    return parameters;
}

const ComponentInterfaceSymbol FindClippingBase::Symbol { TranslatableString("builtin-effects", "Find Clipping") };

FindClippingBase::FindClippingBase()
{
    Parameters().Reset(*this);
}

FindClippingBase::~FindClippingBase()
{
}

// ComponentInterface implementation

ComponentInterfaceSymbol FindClippingBase::GetSymbol() const
{
    return Symbol;
}

TranslatableString FindClippingBase::GetDescription() const
{
    return TranslatableString("builtin-effects", "Creates labels where clipping is detected");
}

ManualPageID FindClippingBase::ManualPage() const
{
    return L"Find_Clipping";
}

// EffectDefinitionInterface implementation

EffectType FindClippingBase::GetType() const
{
    return EffectTypeAnalyze;
}

// Effect implementation

bool FindClippingBase::Process(EffectInstance&, EffectSettings&)
{
    mRegionsFound = 0;
    std::shared_ptr<AddedAnalysisTrack> addedTrack;
    std::optional<ModifiedAnalysisTrack> modifiedTrack;
    const wxString name { wxString::FromUTF8(au3::trc("builtin-effects", "Clipping").c_str()) };

    auto clt = *inputTracks()->Any<const LabelTrack>().find_if(
        [&](const Track* track) { return track->GetName() == name; });

    LabelTrack* lt {};
    if (!clt) {
        addedTrack = (AddAnalysisTrack(*this, name)), lt = addedTrack->get();
    } else {
        modifiedTrack.emplace(ModifyAnalysisTrack(*this, *clt, name)),
        lt = modifiedTrack->get();
    }

    const auto initialLabels = lt->GetNumLabels();
    int count = 0;

    // JC: Only process selected tracks.
    // PRL:  Compute the strech into temporary tracks.  Don't commit the stretch.
    EffectOutputTracks temp { *mTracks, GetType(), { { mT0, mT1 } } };
    for (auto t : temp.Get().Selected<const WaveTrack>()) {
        double trackStart = t->GetStartTime();
        double trackEnd = t->GetEndTime();
        double t0 = std::max(trackStart, mT0);
        double t1 = std::min(trackEnd, mT1);
        if (t1 > t0) {
            auto start = t->TimeToLongSamples(t0);
            auto end = t->TimeToLongSamples(t1);
            auto len = end - start;

            for (const auto pChannel : t->Channels()) {
                if (!ProcessOne(*lt, count++, *pChannel, start, len)) {
                    return false;
                }
            }
        }
    }

    // Let the analysis-track guards roll back an empty scan.
    mRegionsFound = lt->GetNumLabels() - initialLabels;
    if (mRegionsFound == 0) {
        return true;
    }
    if (addedTrack) {
        addedTrack->Commit();
    }
    if (modifiedTrack) {
        modifiedTrack->Commit();
    }
    return true;
}

bool FindClippingBase::ProcessOne(
    LabelTrack& lt, int count, const WaveChannel& wt, sampleCount start,
    sampleCount len)
{
    if (len < mStart) {
        return true;
    }

    // Runs span reads. Their threshold need not determine the buffer size.
    const size_t blockSize = limitSampleBufferSize(65536, len);
    Floats buffer;
    try
    {
        buffer.reinit(blockSize);
    }
    catch (const std::bad_alloc&)
    {
        BasicUI::ShowMessageBox(TranslatableString("builtin-effects", "Requested value exceeds memory capacity."));
        return false;
    }

    float* ptr = buffer.get();

    sampleCount s = 0, startrun = 0, stoprun = 0, runStart = 0;
    size_t block = 0;
    const auto finishRun = [&](sampleCount end) {
        lt.AddLabel(SelectedRegion(wt.LongSamplesToTime(start + runStart),
                                   wt.LongSamplesToTime(start + end)),
                    // Number of clipped samples out of the entire marked run.
                    TranslatableString("builtin-effects", "%1 of %2", "find clipping")
                    .Format(startrun.as_long_long(), (end - runStart).as_long_long())
                    .Translation());
    };

    while (s < len)
    {
        if (block == 0) {
            if (TrackProgress(count, s.as_double() / len.as_double())) {
                return false;
            }
            block = limitSampleBufferSize(blockSize, len - s);
            wt.GetFloats(buffer.get(), start + s, block);
            ptr = buffer.get();
        }

        float v = fabs(*ptr++);
        if (v >= MAX_AUDIO) {
            if (startrun == 0) {
                runStart = s;
            }
            stoprun = 0;
            startrun++;
        } else {
            if (startrun >= mStart) {
                stoprun++;
                if (stoprun >= mStop) {
                    finishRun(s + 1 - stoprun);
                    startrun = 0;
                    stoprun = 0;
                }
            } else {
                startrun = 0;
            }
        }
        s++;
        block--;
    }
    if (startrun >= mStart) {
        finishRun(len - stoprun);
    }
    return true;
}
