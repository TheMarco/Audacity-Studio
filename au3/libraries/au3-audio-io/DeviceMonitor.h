#pragma once

#include "MonitorClick.h"
#include <atomic>
#include <cstddef>
#include <cstdint>

// Output-device state only. Never set a project's mute/solo flags for a
// momentary listen, or modify the buffers passed to capture, meters or export.
struct DeviceMonitor {
    MonitorClick click;
    std::atomic<int64_t> isolatedTrack{ -1 };
    std::atomic<unsigned> switches{ 0 };

    void Apply(float* samples, size_t frames, unsigned channels) const noexcept
    {
        const auto mode = switches.load(std::memory_order_relaxed);
        if (!mode || !samples || channels != 2) {
            return;
        }
        const float gain = (mode & 2u) ? .1f : 1.f; // Dim by 20 dB
        for (size_t i = 0; i < frames; ++i, samples += 2) {
            if (mode & 1u) {
                samples[0] = samples[1] = (.5f * samples[0] + .5f * samples[1]) * gain;
            } else {
                samples[0] *= gain;
                samples[1] *= gain;
            }
        }
    }
};
