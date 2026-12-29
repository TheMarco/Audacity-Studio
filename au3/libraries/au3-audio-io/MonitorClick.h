#pragma once

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>

// The device callback alone advances this clock. Prepare is called on the
// control thread before starting the stream. Neither path writes to the mix.
class MonitorClick {
public:
    std::atomic<double> speed{1.0};

    uint64_t Remaining() const noexcept { return remaining.load(std::memory_order_relaxed); }

    void Prepare(double rate, double beatSeconds, unsigned beats, float gain,
                 unsigned bars, bool enabled, double start, double playbackSpeed,
                 double loopFrom = 0, double loopUntil = 0, unsigned passes = 0)
    {
        remaining.store(0, std::memory_order_relaxed);
        continuous = false;
        period = 0;
        if (!(beatSeconds > 0 && beats && gain > 0 && (enabled || bars) && rate > 0)) return;
        continuous = enabled;
        period = beatSeconds * rate;
        meter = beats;
        speed.store(playbackSpeed, std::memory_order_relaxed);
        sampleRate = rate;
        first = start;
        loopStart = loopFrom * rate;
        loopEnd = loopUntil * rate;
        finite = passes > 0;
        repeats = passes > 0 ? passes - 1 : 0;
        for (int strong = 0; strong < 2; ++strong) {
            auto& pulse = pulses[strong];
            pulse.resize(static_cast<size_t>(std::ceil(.020 * rate)));
            for (size_t i = 0; i < pulse.size(); ++i) {
                const auto t = i / rate;
                const auto env = (1 - t * 50) * (1 - t * 50);
                pulse[i] = static_cast<float>(gain * (strong ? 1. : .62) * env
                    * std::sin(6.283185307179586 * t * (strong ? 1500. : 1000.)));
            }
        }
        remaining.store(static_cast<uint64_t>(std::llround(period * meter * bars)), std::memory_order_relaxed);
        Seek(bars ? 0 : start);
    }

    void Seek(double seconds) noexcept
    {
        if (period == 0) return;
        position = seconds * sampleRate;
        ResetBeat();
    }

    // Count-in frames occupy a prefix of the hardware block. They must
    // consume neither a playback frame nor a recording ring-buffer slot.
    size_t Count(float* out, size_t frames, unsigned channels, bool paused) noexcept
    {
        const auto before = Remaining();
        if (!before) return 0;
        const size_t n = paused ? frames : static_cast<size_t>(std::min<uint64_t>(frames, before));
        if (out) std::fill_n(out, n * channels, 0.f);
        if (paused) return n;
        Add(out, n, channels, 1., false);
        remaining.store(before - n, std::memory_order_relaxed);
        if (before == n) Seek(first);
        return n;
    }

    void Render(float* out, size_t n, unsigned channels) noexcept
    {
        if (continuous && !Remaining()) Add(out, n, channels, speed.load(std::memory_order_relaxed), true);
    }

private:
    void ResetBeat() noexcept
    {
        beat = static_cast<int64_t>(std::ceil((position - .5) / period));
        offset = pulses[0].size();
    }

    void Add(float* out, size_t n, unsigned channels, double step, bool loop) noexcept
    {
        for (size_t i = 0; i < n; ++i) {
            if (loop && loopEnd > loopStart && position + .5 * step >= loopEnd && (!finite || repeats)) {
                // A punch repeats only its body. Resume the original project
                // beat after the final pass, without restarting the count-in.
                const auto length = loopEnd - loopStart;
                const double loops = std::floor((position + .5 * step - loopStart) / length);
                const double wraps = finite ? std::min<double>(repeats, loops) : loops;
                position -= wraps * length;
                if (finite) repeats -= static_cast<unsigned>(wraps);
                ResetBeat();
            }
            // Recompute each absolute beat, avoiding cumulative rounding at
            // e.g. 44.1 kHz and 137 BPM.
            if (position + .5 * step >= beat * period) {
                accent = (beat % meter == 0);
                ++beat;
                offset = 0;
            }
            if (out && offset < pulses[accent].size()) {
                const float value = pulses[accent][offset++];
                for (unsigned c = 0; c < channels; ++c) {
                    auto& sample = out[i * channels + c];
                    sample = std::clamp(sample + value, -1.f, 1.f);
                }
            }
            position += step;
        }
    }

    std::vector<float> pulses[2];
    std::atomic<uint64_t> remaining{0};
    double period{}, position{}, sampleRate{}, first{}, loopStart{}, loopEnd{};
    int64_t beat{};
    unsigned meter{}, repeats{};
    bool accent{}, continuous{}, finite{};
    size_t offset{};
};
