/**********************************************************************

  Audacity: A Digital Audio Editor

  ExportPluginHelpers.cpp

  Dominic Mazzoni

  Vitaly Sverchinsky split from ExportPlugin.h

**********************************************************************/

#include "ExportPluginHelpers.h"
#include <cmath>
#include "au3-track/Track.h"
#include "au3-mixer/Mix.h"
#include "au3-wave-track/WaveTrack.h"
#include "au3-effects/MixAndRender.h"
#include "ExportUtils.h"
#include "ExportPlugin.h"
#include "au3-stretching-sequence/StretchingSequence.h"

//Create a mixer by computing the time warp factor
std::unique_ptr<Mixer> ExportPluginHelpers::CreateMixer(
    const AudacityProject& project, bool selectionOnly, double startTime,
    double stopTime, unsigned numOutChannels, size_t outBufferSize,
    bool outInterleaved, double outRate, sampleFormat outFormat,
    MixerOptions::Downmix* mixerSpec)
{
    Mixer::Inputs inputs;
    StudioBusMixer::Inputs routes;
    const auto& tracks = TrackList::Get(project);
    for (auto pTrack: ExportUtils::FindExportWaveTracks(tracks, selectionOnly)) {
        const auto& source = pTrack->ForStudioPlayback();
        inputs.emplace_back(
            StretchingSequence::Create(source, source.GetClipInterfaces()),
            GetEffectStages(source));
        routes.push_back(inputs.back().pSequence.get());
    }
    auto masterEffectStages = GetMasterEffectStages(project);
    //custom channel mapping isn't support with master effects on
    assert(masterEffectStages.empty() || (numOutChannels <= 2 && mixerSpec == nullptr));
    // MB: the stop time should not be warped, this was a bug.
    auto mixer = std::make_unique<Mixer>(
        std::move(inputs), std::move(masterEffectStages),
        // Throw, to stop exporting, if read fails:
        true, Mixer::WarpOptions { tracks.GetOwner() }, startTime, stopTime,
        numOutChannels, outBufferSize, outInterleaved, outRate, outFormat, true,
        mixerSpec,
        mixerSpec ? Mixer::ApplyVolume::MapChannels : Mixer::ApplyVolume::Mixdown);
    if (!mixerSpec && numOutChannels && numOutChannels <= 2)
        mixer->SetBuses(StudioBusMixer::Create(project, routes, outRate, startTime, stopTime, false));
    const auto gainDb = MasterGainDb::Call(project);
    if (gainDb != 0.0f) {
        mixer->SetOutputGain(std::pow(10.0f, gainDb / 20.0f));
    }
    return mixer;
}

namespace {
double EvalExportProgress(Mixer& mixer, double t0, double t1)
{
    const auto duration = t1 - t0;
    if (duration > 0) {
        return std::clamp(mixer.MixGetCurrentTime() - t0, .0, duration) / duration;
    }
    return .0;
}
}

ExportResult ExportPluginHelpers::UpdateProgress(ExportProcessorDelegate& delegate, Mixer& mixer, double t0, double t1)
{
    delegate.OnProgress(EvalExportProgress(mixer, t0, t1));
    if (delegate.IsStopped()) {
        return ExportResult::Stopped;
    }
    if (delegate.IsCancelled()) {
        return ExportResult::Cancelled;
    }
    return ExportResult::Success;
}
