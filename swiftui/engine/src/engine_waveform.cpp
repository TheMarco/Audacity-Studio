#include "engine_internal.h"

#include "au3-wave-track/SampleBlock.h"
#include "au3-wave-track/Sequence.h"

#include <algorithm>
#include <limits>

using namespace au_studio;

namespace {
struct Column {
    float low = std::numeric_limits<float>::max();
    float high = std::numeric_limits<float>::lowest();
    double energy = 0;
    double weight = 0;
    double coverage = 0;

    void add(float minimum, float maximum, double sumSquares, size_t samples, double stretch) {
        low = std::min(low, minimum);
        high = std::max(high, maximum);
        // Weight by elapsed time even when a column includes multiple clips
        // with different stretch ratios.
        energy += sumSquares * stretch;
        weight += samples * stretch;
    }
};

// Traverse SQLite blocks in time order. Each partial block is read at most
// once, even when hundreds of adjacent columns share it. A complete block
// inside a column already has exact statistics and needs no sample I/O.
class PeakReader {
public:
    PeakReader(double from, double to, int count)
        : t0(from), t1(to), period((to - from) / count), columns(count) {}

    bool read(const WaveClip& clip, int channel, bool handles) {
        const auto from = std::max(t0, handles ? clip.GetSequenceStartTime() : clip.GetPlayStartTime());
        const auto to = std::min(t1, handles ? clip.GetSequenceEndTime() : clip.GetPlayEndTime());
        if (from >= to) return true;

        const auto ch = std::clamp(channel, 0, static_cast<int>(clip.NChannels()) - 1);
        const auto& sequence = *clip.GetSequence(ch);
        const auto& blocks = sequence.GetBlockArray();
        const auto length = sequence.GetNumSamples().as_long_long();
        if (length == 0 || blocks.empty()) return true;
        const double origin = clip.GetSequenceStartTime();
        const double stretch = clip.GetStretchRatio();
        const auto sampleAt = [&](double t) {
            return std::clamp(clip.TimeToSamples(std::clamp(t, from, to) - origin).as_long_long(), 0LL, length);
        };
        const auto first = sampleAt(from);
        const auto last = std::min(length, std::max(first + 1, sampleAt(to)));
        if (first >= last) return true;
        // Adjacent clips share an exclusive boundary. Compensate for the
        // roundoff in seconds -> column so neither leaks into its neighbor.
        const auto columnAt = [&](double t) {
            const double x = (t - t0) / period;
            const double integer = std::round(x);
            const double tolerance = std::min(0.01, 8 * std::numeric_limits<double>::epsilon()
                * (std::abs(t / period) + columns.size()));
            return std::abs(x - integer) <= tolerance ? integer : x;
        };
        const auto left = columnAt(from);
        const auto right = columnAt(to);
        const auto start = static_cast<size_t>(std::floor(left));
        const auto end = std::min(columns.size(), static_cast<size_t>(std::ceil(right)));
        auto block = std::upper_bound(blocks.begin(), blocks.end(), first,
            [](long long sample, const SeqBlock& b) { return sample < b.start.as_long_long(); });
        if (block != blocks.begin()) --block;
        long long loadedStart = -1, loadedEnd = -1;
        for (auto c = start; c < end; ++c) {
            // Measure time coverage separately from the rounded sample count:
            // zoomed-in columns can be narrower than a single sample.
            columns[c].coverage += std::min(right, double(c + 1)) - std::max(left, double(c));
            auto pos = std::clamp(sampleAt(t0 + c * period), first, last - 1);
            const auto stop = std::clamp(sampleAt(t0 + (c + 1) * period), pos + 1, last);
            while (pos < stop) {
                if (block == blocks.end()) return false;
                const auto base = block->start.as_long_long();
                const auto limit = base + static_cast<long long>(block->sb->GetSampleCount());
                if (limit <= pos) {
                    ++block;
                    continue;
                }
                if (pos < base) return false;
                const auto n = static_cast<size_t>(std::min(stop, limit) - pos);
                if (pos == base && stop >= limit) {
                    const auto stats = block->sb->GetMinMaxRMS(false);
                    columns[c].add(stats.min, stats.max, double(stats.RMS) * stats.RMS * n, n, stretch);
                } else {
                    if (pos < loadedStart || pos >= loadedEnd) {
                        loadedStart = pos;
                        loadedEnd = std::min(last, limit);
                        const auto size = static_cast<size_t>(loadedEnd - loadedStart);
                        samples.resize(size);
                        if (block->sb->GetSamples(reinterpret_cast<samplePtr>(samples.data()), floatSample,
                                                  static_cast<size_t>(pos - base), size, false) != size)
                            return false;
                    }
                    const auto* input = samples.data() + (pos - loadedStart);
                    float low = input[0], high = input[0];
                    double sum = 0;
                    for (size_t i = 0; i < n; ++i) {
                        const auto value = input[i];
                        low = std::min(low, value);
                        high = std::max(high, value);
                        sum += double(value) * value;
                    }
                    columns[c].add(low, high, sum, n, stretch);
                }
                pos += static_cast<long long>(n);
            }
        }
        return true;
    }

    void write(float* output, bool includeSilence) const {
        for (const auto& col : columns) {
            if (!col.weight) {
                std::fill_n(output, 3, 0.0f);
                output += 3;
                continue;
            }
            const bool gap = includeSilence && col.coverage < 1.0 - 1e-10;
            *output++ = gap ? std::min(0.0f, col.low) : col.low;
            *output++ = gap ? std::max(0.0f, col.high) : col.high;
            *output++ = static_cast<float>(std::sqrt(col.energy / col.weight * (gap ? col.coverage : 1.0)));
        }
    }

private:
    const double t0, t1, period;
    std::vector<Column> columns;
    std::vector<float> samples;
};

bool getPeaks(int64_t trackId, const int64_t* clipId, int channel, double t0, double t1,
              int count, float* output) {
    if (!output || count <= 0 || !std::isfinite(t0) || !std::isfinite(t1)
        || !std::isfinite(t1 - t0) || (t1 - t0) / count <= 0) return false;
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    auto* track = st.findWaveTrack(trackId);
    if (!track) return false;
    PeakReader reader(t0, t1, count);
    if (clipId) {
        auto clip = st.findClip(track, *clipId);
        if (!clip || !reader.read(*clip, channel, true)) return false;
    } else {
        for (const auto& clip : track->Intervals()) {
            if (clip && !reader.read(*clip, channel, false)) return false;
        }
    }
    reader.write(output, clipId == nullptr);
    return true;
}
} // namespace

extern "C" bool au_waveform_get_peaks(int64_t track_id, int64_t clip_id, int channel,
                                       double t0, double t1, int num_columns, float* out_triplets) {
    try {
        return getPeaks(track_id, &clip_id, channel, t0, t1, num_columns, out_triplets);
    } AU_CATCH_ALL_RET(false)
}

extern "C" bool au_waveform_get_track_peaks(int64_t track_id, int channel, double t0,
                                             double t1, int num_columns, float* out_triplets) {
    try {
        return getPeaks(track_id, nullptr, channel, t0, t1, num_columns, out_triplets);
    } AU_CATCH_ALL_RET(false)
}
