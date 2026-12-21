#pragma once

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

namespace au_studio {

// A single audio callback publishes interleaved audio. Scope snapshots and the
// loudness reader have independent cursors and may be lapped by the callback.
class ScopeBuffer {
public:
    // Retain at least half a second even at 384 kHz. Reserve this once
    // when constructing the meter, away from the audio callback and stack.
    static constexpr size_t capacity = 262144;

    uint64_t position() const noexcept { return m_end.load(std::memory_order_acquire); }

    // Called between streams. Keep absolute positions so even a complete restart
    // between two polls cannot hide the first samples of the new stream.
    void reset() noexcept {
        m_start.store(m_end.load(std::memory_order_relaxed), std::memory_order_release);
    }

    void push(const float* input, size_t frames, size_t stride) noexcept {
        if (!input || !frames || !stride) return;
        const uint64_t first = m_end.load(std::memory_order_relaxed);
        const uint64_t end = first + frames;
        // Reserve before writing. If any load observes an overwritten slot,
        // the fence pair also makes this reservation visible to the reader.
        m_reserved.store(end, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        for (size_t i = frames > capacity ? frames - capacity : 0; i < frames; ++i) {
            const float* sample = input + i * stride;
            const float pair[] = {sample[0], sample[stride > 1 ? 1 : 0]};
            uint64_t bits;
            std::memcpy(&bits, pair, sizeof(bits));
            m_samples[(first + i) & mask].store(bits, std::memory_order_relaxed);
        }
        m_end.store(end, std::memory_order_release);
    }

    size_t latest(float* left, float* right, size_t limit) const noexcept {
        if (!left || !right || !limit) return 0;
        for (int attempt = 0; attempt < 3; ++attempt) {
            const auto start = m_start.load(std::memory_order_acquire);
            const auto end = m_end.load(std::memory_order_acquire);
            const auto n = std::min<uint64_t>(end - start, std::min(limit, capacity));
            if (copy(end - n, n, left, right)) return n;
        }
        return 0;
    }

    size_t drain(uint64_t& cursor, std::vector<float>& left, std::vector<float>& right) const {
        for (int attempt = 0; attempt < 3; ++attempt) {
            const auto start = m_start.load(std::memory_order_acquire);
            const auto end = m_end.load(std::memory_order_acquire);
            const auto first = cursor > end ? start : std::max(cursor, start);
            const auto n = std::min<uint64_t>(end - first, capacity);
            left.resize(n);
            right.resize(n);
            if (copy(end - n, n, left.data(), right.data())) {
                cursor = end;
                return n;
            }
        }
        // Retry from the last successful position on the next poll.
        return 0;
    }

private:
    bool copy(uint64_t first, size_t count, float* left, float* right) const noexcept {
        for (size_t i = 0; i < count; ++i) {
            const auto bits = m_samples[(first + i) & mask].load(std::memory_order_relaxed);
            float pair[2];
            std::memcpy(pair, &bits, sizeof(bits));
            left[i] = pair[0];
            right[i] = pair[1];
        }
        std::atomic_thread_fence(std::memory_order_acquire);
        return m_reserved.load(std::memory_order_relaxed) - first <= capacity
            && m_start.load(std::memory_order_acquire) <= first;
    }

    static constexpr size_t mask = capacity - 1;
    static_assert((capacity & mask) == 0);
    static_assert(sizeof(uint64_t) == 2 * sizeof(float));
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    std::unique_ptr<std::atomic<uint64_t>[]> m_samples =
        std::make_unique<std::atomic<uint64_t>[]>(capacity);
    std::atomic<uint64_t> m_start{0}, m_reserved{0}, m_end{0};
};

} // namespace au_studio
