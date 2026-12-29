#pragma once

#include "au3-audio-io/AudioIO.h"
#include "au3-wave-track/Sequence.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

#include <algorithm>
#include <atomic>
#include <cstring>
#include <deque>
#include <memory>
#include <utility>
#include <vector>

namespace au_studio {

// AudioIO drains all channels from the device before appending each channel
// separately. If the first write throws, a normal exception unwind loses the
// rest of that block, the other channels and the last device buffers. Stop
// capture and hold just the uncommitted tail for the usual Stop/Save retry.
class RecordingWriter final : public RecordableSequence {
public:
    RecordingWriter(std::shared_ptr<WaveTrack> track, std::shared_ptr<WaveClip> clip, AudioIO& io, size_t limit = 0)
        : mTrack(std::move(track)), mClip(std::move(clip)), mIO(io), mLimit(limit) {}

    sampleFormat GetSampleFormat() const override { return mTrack->GetSampleFormat(); }
    double GetRate() const override { return mTrack->GetRate(); }
    size_t NChannels() const override { return mTrack->NChannels(); }
    int64_t GetRecordableSequenceId() const override { return mTrack->GetRecordableSequenceId(); }
    bool failed() const { return mFailed.load(std::memory_order_relaxed); }

    // Called on the buffer exchange worker, never the device callback.
    bool Append(size_t channel, constSamplePtr data, sampleFormat format, size_t frames,
                unsigned stride, sampleFormat effective) override {
        if (mLimit) {
            if (channel >= 2 || mAccepted[channel] >= mLimit) return false;
            frames = std::min(frames, mLimit - mAccepted[channel]);
            mAccepted[channel] += frames;
        }
        if (!failed()) {
            const auto before = length(channel);
            try {
                return mTrack->Append(channel, data, format, frames, stride, effective);
            } catch (const AudacityException&) {
                mFailed.store(true, std::memory_order_relaxed);
                mIO.RequestCaptureStop();
                // Sequence::Append may have filled its in-memory block before
                // failing to write it. Do not repeat those samples on retry.
                const auto accepted = std::min(frames, length(channel) - before);
                frames -= accepted;
                if (frames) data += accepted * stride * SAMPLE_SIZE(format);
            }
        }
        if (frames) {
            const auto width = SAMPLE_SIZE(format);
            auto& block = mPending.emplace_back(Block{channel, format, effective, std::vector<char>(frames * width)});
            if (stride == 1) {
                std::memcpy(block.data.data(), data, frames * width);
            } else {
                for (size_t i = 0; i < frames; ++i)
                    std::memcpy(block.data.data() + i * width, data + i * stride * width, width);
            }
        }
        return false;
    }

    void Flush() override {
        if (!failed()) mClip->Flush();
    }
    void RepairChannels() override {
        if (!failed()) mTrack->RepairChannels();
    }
    void InsertSilence(double at, double duration) override {
        // AudioIO runs this inside a guarded call that can swallow a disk
        // error. Defer to the retryable commit, even after a successful flush.
        // A driver overflow can have an unknown length. Still flag its time.
        if (mFirstDropout < 0) mFirstDropout = at;
        if (duration > 0) mDropouts.emplace_back(at, duration);
    }
    double firstDropout() const { return mFirstDropout; }

    // Only after the stream and buffer exchange have stopped. A second
    // failure (including on a different channel) must remain retryable.
    void finish() {
        while (!mPending.empty()) {
            auto& block = mPending.front();
            const auto before = length(block.channel);
            const auto width = SAMPLE_SIZE(block.format);
            try {
                mTrack->Append(block.channel, block.data.data() + block.offset * width,
                               block.format, block.data.size() / width - block.offset, 1, block.effective);
            } catch (...) {
                block.offset += length(block.channel) - before;
                throw;
            }
            mPending.pop_front();
        }
        mClip->Flush();
        while (!mDropouts.empty()) {
            const auto [at, duration] = mDropouts.front();
            // At either boundary WaveTrack::InsertSilence would shift the
            // clip or leave it short. The gap belongs inside this take.
            mClip->InsertSilence(at, duration);
            mDropouts.pop_front();
        }
    }

private:
    size_t length(size_t channel) const {
        const auto* seq = mClip->GetSequence(channel);
        return static_cast<size_t>(seq->GetNumSamples().as_long_long()) + seq->GetAppendBufferLen();
    }
    struct Block {
        size_t channel;
        sampleFormat format, effective;
        std::vector<char> data;
        size_t offset = 0;
    };
    std::shared_ptr<WaveTrack> mTrack;
    std::shared_ptr<WaveClip> mClip;
    AudioIO& mIO;
    size_t mLimit{}, mAccepted[2]{};
    std::atomic<bool> mFailed{false};
    std::deque<Block> mPending;
    double mFirstDropout = -1;
    std::deque<std::pair<double, double>> mDropouts;
};
}
