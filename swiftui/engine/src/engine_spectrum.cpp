#include "engine_internal.h"

#include "au3-fft/FFT.h"
#include "au3-fft/RealFFTf.h"
#include "au3-stretching-sequence/StretchingSequence.h"

#include <algorithm>
#include <cstring>
#include <numeric>

using namespace au_studio;

namespace {
// Overlapping FFT windows share most of their samples. Keep both channels
// together and ask the stretcher only for the newly exposed part of a window.
class AudioWindows {
public:
    AudioWindows(WaveTrack& track, const std::shared_ptr<WaveClip>& clip, size_t size,
                 long long readEnd, bool sparse = false)
        : sequence(StretchingSequence::Create(track, clip ? ClipConstHolders{clip} : track.GetClipInterfaces()))
        , channels(track.NChannels()), window(size), limit(readEnd)
        , capacity(sparse ? size : std::max<size_t>(size, 32768))
        , samples(channels * capacity) {}

    void seek(long long first) {
        if (first >= base && first + window <= base + cached) {
            offset = first - base;
            return;
        }
        const long long retained = first >= base ? std::max(0LL, base + cached - first) : 0;
        float* ptr[2]{};
        const auto from = std::max(0LL, first + retained);
        const auto to = std::min(limit, first + capacity);
        for (size_t ch = 0; ch < channels; ++ch) {
            auto* data = samples.data() + ch * capacity;
            if (retained) std::memmove(data, data + (first - base), retained * sizeof(float));
            std::fill(data + retained, data + capacity, 0.0f);
            if (to > from) ptr[ch] = data + (from - first);
        }
        if (to > from && !sequence->GetFloats(ptr, sampleCount{from}, static_cast<size_t>(to - from), false))
            throw std::runtime_error("Could not read the audio for frequency analysis");
        base = first;
        cached = capacity;
        offset = 0;
    }

    const float* channel(size_t ch) const { return samples.data() + ch * capacity + offset; }

private:
    std::shared_ptr<StretchingSequence> sequence;
    const size_t channels;
    const long long window, limit, capacity;
    std::vector<float> samples;
    long long base = 0, cached = 0, offset = 0;
};

size_t paddedSize(int requested, size_t minimum, size_t maximum) {
    while (minimum < maximum && static_cast<int>(minimum) < requested) minimum *= 2;
    return minimum;
}

// One FFT plan and one scratch area for a whole request. For short ranges
// window only selected samples and zero-pad the rest of the transform.
class PowerSpectrumWindow {
public:
    PowerSpectrumWindow(size_t n, size_t used, int type)
        : plan(GetFFT(n)), window(used, 1.0f), frame(n) {
        if (used > 2) NewWindowFunc(std::clamp(type, 0, static_cast<int>(eWinFuncCount) - 1),
                                    used, false, window.data());
        const auto sum = std::accumulate(window.begin(), window.end(), 0.0);
        scale = static_cast<float>(sum > 0 ? 2.0 / sum : 1.0);
    }

    void compute(const float* input, float weight, std::vector<float>& power) {
        for (size_t i = 0; i < window.size(); ++i) frame[i] = input[i] * window[i];
        std::fill(frame.begin() + window.size(), frame.end(), 0.0f);
        RealFFTf(frame.data(), plan.get());
        const auto dc = frame[0] * scale * 0.5f;
        power[0] += weight * dc * dc;
        for (size_t b = 1; b < power.size(); ++b) {
            const auto i = plan->BitReversed[b];
            const auto re = frame[i] * scale;
            const auto im = frame[i + 1] * scale;
            power[b] += weight * (re * re + im * im);
        }
    }

private:
    HFFT plan;
    std::vector<float> window, frame;
    float scale;
};

static double freqForRow(int y, int height, int scaleMode, double minHz, double maxHz) {
    double u = (height > 1) ? static_cast<double>(y) / (height - 1) : 0.0;
    if (scaleMode == 1) { // Logarithmic
        double lo = std::max(10.0, minHz);
        double hi = std::max(lo + 1.0, maxHz);
        return lo * std::pow(hi / lo, u);
    } else if (scaleMode == 2) { // Mel
        auto hzToMel = [](double f) { return 2595.0 * std::log10(1.0 + f / 700.0); };
        auto melToHz = [](double m) { return 700.0 * (std::pow(10.0, m / 2595.0) - 1.0); };
        double m0 = hzToMel(minHz);
        double m1 = hzToMel(maxHz);
        return melToHz(m0 + u * (m1 - m0));
    }
    return minHz + u * (maxHz - minHz);
}

} // namespace

extern "C" bool au_spectrogram_compute(int64_t track_id, int64_t clip_id, int channel,
                            double t0, double t1, int width, int height,
                            int fft_size, int window_type, int scale_mode,
                            float min_freq_hz, float max_freq_hz,
                            float min_db, float max_db, float* out_pixels) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!out_pixels || width <= 0 || height <= 0 || t1 <= t0 || !std::isfinite(t0)
            || !std::isfinite(t1) || !std::isfinite(t1 - t0) || !std::isfinite(min_freq_hz)
            || !std::isfinite(max_freq_hz) || !std::isfinite(min_db) || !std::isfinite(max_db)
            || max_db <= min_db) return false;
        auto* track = st.findWaveTrack(track_id);
        if (!track) return false;
        auto clip = clip_id >= 0 ? st.findClip(track, clip_id) : nullptr;
        if (clip_id >= 0 && !clip) return false;
        const double rate = track->GetRate();
        const auto channels = track->NChannels();
        const auto count = channel < 0 ? channels : 1;
        const auto firstChannel = std::clamp(channel, 0, static_cast<int>(channels) - 1);
        const auto size = paddedSize(fft_size, 128, 8192);
        const auto half = size / 2;
        const auto nyquist = rate / 2;
        const auto minHz = std::clamp<double>(min_freq_hz, 0, nyquist);
        const auto maxHz = std::clamp<double>(max_freq_hz, minHz, nyquist);
        if (minHz >= maxHz) return false;
        const double dt = (t1 - t0) / width;
        const double fftDuration = size / rate;
        const int hops = dt <= fftDuration * 0.75 ? 1
            : static_cast<int>(std::clamp(std::ceil(dt / (fftDuration * 0.5)), 2.0, 6.0));
        const auto endTime = clip ? clip->GetPlayEndTime() : track->GetEndTime();
        const auto startTime = clip ? clip->GetPlayStartTime() : track->GetStartTime();
        AudioWindows audio(*track, clip, size, track->TimeToLongSamples(endTime).as_long_long(),
                           dt * rate / hops > 32768);
        PowerSpectrumWindow fft(size, size, window_type);
        std::vector<float> power(half), peak(half);
        std::vector<double> bins(height);
        for (int y = 0; y < height; ++y) {
            const auto hz = freqForRow(y, height, scale_mode, minHz, maxHz);
            bins[y] = std::clamp(hz * size / rate, 0.0, static_cast<double>(half - 1));
        }

        for (int x = 0; x < width; ++x) {
            std::fill(peak.begin(), peak.end(), 0);
            for (int h = 0; h < hops; ++h) {
                const auto center = t0 + (x + (h + 0.5) / hops) * dt;
                if (center + fftDuration / 2 <= startTime || center - fftDuration / 2 >= endTime) continue;
                audio.seek(track->TimeToLongSamples(center).as_long_long() - static_cast<long long>(half));
                std::fill(power.begin(), power.end(), 0);
                for (size_t ch = 0; ch < count; ++ch)
                    fft.compute(audio.channel(firstChannel + ch), 1.0f / count, power);
                for (size_t b = 0; b < half; ++b) peak[b] = std::max(peak[b], power[b]);
            }
            for (int y = 0; y < height; ++y) {
                // Preserve tones between rows when one pixel covers many bins.
                const auto center = bins[y];
                const auto lower = y > 0 ? (bins[y - 1] + center) / 2 : center;
                const auto upper = y + 1 < height ? (bins[y + 1] + center) / 2 : center;
                const auto first = static_cast<size_t>(std::ceil(lower));
                const auto last = static_cast<size_t>(std::floor(upper));
                float p;
                if (first <= last) {
                    p = *std::max_element(peak.begin() + first, peak.begin() + last + 1);
                } else {
                    const auto index = static_cast<size_t>(center);
                    const auto fraction = static_cast<float>(center - index);
                    p = peak[index] * (1 - fraction) + peak[std::min(index + 1, half - 1)] * fraction;
                }
                const auto db = p > 0 ? 10.0f * std::log10(p) : min_db;
                out_pixels[static_cast<size_t>(y) * width + x] = std::clamp((db - min_db) / (max_db - min_db), 0.0f, 1.0f);
            }
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

extern "C" char* au_analyze_spectrum_json(double t0, double t1, int fft_size, int window_type) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(t0) || !std::isfinite(t1)) return dupCString("{}");
        auto& list = TrackList::Get(*st.project);
        WaveTrack* track = nullptr;
        for (auto* tr : list.Selected<WaveTrack>()) { track = tr; break; }
        if (!track) for (auto* tr : list.Any<WaveTrack>()) { track = tr; break; }
        if (!track) return dupCString("{}");
        if (t1 <= t0) {
            t0 = track->GetStartTime();
            t1 = track->GetEndTime();
        }
        t0 = std::max(0.0, t0);
        t1 = std::min(t1, track->GetEndTime());
        if (t1 <= t0) return dupCString("{}");
        const auto start = track->TimeToLongSamples(t0).as_long_long();
        const auto end = track->TimeToLongSamples(t1).as_long_long();
        if (end <= start) return dupCString("{}");

        const auto size = paddedSize(fft_size, 256, 16384);
        const auto half = size / 2;
        const auto used = std::min<long long>(size, end - start);
        const auto channels = track->NChannels();
        AudioWindows audio(*track, nullptr, size, end);
        PowerSpectrumWindow fft(size, static_cast<size_t>(used), window_type);
        std::vector<double> total(half);
        std::vector<float> power(half);
        size_t blocks = 0;
        const auto last = end - used;
        for (auto pos = start;; pos = std::min(last, pos + static_cast<long long>(half))) {
            audio.seek(pos);
            std::fill(power.begin(), power.end(), 0);
            for (size_t ch = 0; ch < channels; ++ch)
                fft.compute(audio.channel(ch), 1.0f / channels, power);
            for (size_t b = 0; b < half; ++b) total[b] += power[b];
            ++blocks;
            if (pos == last) break;
        }
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        rapidjson::Value freqs(rapidjson::kArrayType), dbs(rapidjson::kArrayType);
        const double rate = track->GetRate();
        for (size_t b = 1; b < half; ++b) {
            const double p = total[b] / blocks;
            freqs.PushBack(b * rate / size, alloc);
            dbs.PushBack(p > 1e-14 ? 10.0 * std::log10(p) : -140.0, alloc);
        }
        doc.AddMember("sampleRate", rate, alloc);
        doc.AddMember("fftSize", static_cast<int>(size), alloc);
        doc.AddMember("freqs", freqs, alloc);
        doc.AddMember("db", dbs, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}
