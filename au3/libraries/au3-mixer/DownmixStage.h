/**********************************************************************

  Audacity: A Digital Audio Editor

  DownmixStage.h

*******************************************************************/

#pragma once

#include <vector>
#include <memory>

#include "au3-audio-graph/AudioGraphBuffers.h"
#include "au3-audio-graph/AudioGraphSource.h"

class DownmixSource;
class WideSampleSequence;
class AudacityProject;

// Optional processor between latency-aligned tracks and the master chain.
// Built on stream creation. Both the producer thread and file renderers run
// the same processor. Ordinary AU3 clients retain the stock downmix.
class MIXER_API StudioBusMixer {
public:
    using Inputs = std::vector<const WideSampleSequence*>;
    using Factory = std::unique_ptr<StudioBusMixer> (*)(const AudacityProject&, const Inputs&,
                                                       double, double, double, bool);
    static void Register(Factory factory);
    static std::unique_ptr<StudioBusMixer> Create(const AudacityProject&, const Inputs&,
                                                  double rate, double start, double end, bool live);
    virtual ~StudioBusMixer() = default;
    virtual void Loop(double start, double end) = 0;
    virtual void Seek(double time) = 0;
    virtual void Begin(size_t frames) = 0;
    virtual void Add(size_t index, const float* left, const float* right, size_t frames,
                     float* meterLeft = nullptr, float* meterRight = nullptr) = 0;
    virtual void Finish(float* left, float* right, size_t frames) = 0;
};

//! Combines multiple audio graph sources into a single source
class DownmixStage final : public AudioGraph::Source
{
public:
    enum class ApplyVolume
    {
        Discard,//< No source volume is applied
        MapChannels, //< Apply volume per source's channel
        Mixdown, //< Average volume from all channels in the source, numOutChannels should be 1
    };

private:
    std::vector<std::unique_ptr<DownmixSource> > mDownmixSources;
    // Resample into these buffers, or produce directly when not resampling
    AudioGraph::Buffers mFloatBuffers;
    size_t mNumChannels;
    ApplyVolume mApplyVolume;
    std::unique_ptr<StudioBusMixer> mBuses;

public:

    DownmixStage(std::vector<std::unique_ptr<DownmixSource> > downmixSources, size_t numChannels, size_t bufferSize, ApplyVolume applyGain);

    ~DownmixStage() override;
    void SetBuses(std::unique_ptr<StudioBusMixer> graph) { mBuses = std::move(graph); }
    void SeekBuses(double time) { if (mBuses) mBuses->Seek(time); }

    bool AcceptsBuffers(const Buffers& buffers) const override;

    bool AcceptsBlockSize(size_t blockSize) const override;

    std::optional<size_t> Acquire(Buffers& data, size_t maxToProcess) override;
    sampleCount Remaining() const override;

    bool Release() override;
};
