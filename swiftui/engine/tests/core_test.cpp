#include "au3-audio-io/PlaybackSchedule.h"
#include "au3-mixer/Envelope.h"
#include "au3-project-file-io/ProjectSerializer.h"
#include "au3-time-and-pitch/StaffPad/TimeAndPitch.h"
#include "au3-utility/BufferedStreamReader.h"
#include <wx/init.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iostream>
#include <string>

static bool checkSpliceGain() {
    // Cut a section out of a fade, then paste it back. The right clip now
    // starts at an internal jump in its (trimmed) sequence envelope.
    constexpr double rate = 48000;
    constexpr double start = 16435 / rate, end = 87320 / rate;
    Envelope gain(true, 1e-7, 4, 1);
    gain.SetTrackLen(2);
    gain.Insert(0., 0.2);
    gain.Insert(start, 0.6);
    gain.Insert(end, 0.16);
    gain.Insert(2., 0.06);
    gain.CollapseRegion(start, end, 1 / rate);
    gain.SetOffset((87320 - 16435) / rate);
    double continuous[3]{}, restarted[2]{};
    gain.GetValues(continuous, 3, end - 1 / rate, 1 / rate);
    gain.GetValues(restarted, 2, end, 1 / rate);
    if (std::abs(continuous[0] - 0.6) > 5e-5 || std::abs(continuous[1] - 0.16) > 1e-8
        || std::abs(restarted[0] - continuous[1]) > 1e-8 || std::abs(restarted[1] - continuous[2]) > 1e-8) {
        std::cerr << "Gain changed on the first frame after a splice: " << restarted[0] << '\n';
        return false;
    }
    // A cut near the end of a fade must keep the remaining low-level
    // automation. An absolute tolerance of 0.001 erases this 18 dB change.
    Envelope tail(true, 1e-7, 4, 1);
    tail.SetTrackLen(2);
    tail.Insert(0., 0.0008);
    tail.Insert(0.5, 0.0008);
    tail.Insert(1.5, 0.0001);
    tail.Insert(2., 0.0001);
    tail.CollapseRegion(0.5, 1.5, 1 / rate);
    if (std::abs(tail.GetValue(0.25) - 0.0008) > 1e-9 || std::abs(tail.GetValue(0.75) - 0.0001) > 1e-9) {
        std::cerr << "Cut changed quiet material outside the selection\n";
        return false;
    }
    return true;
}

// Reproduce both growth cases from Audacity's TimeQueue tests (388afe3bc4).
// Check every timestamp, since the very last one can be right even after a skip.
static bool checkTimeQueue(size_t warmup, size_t batchSize) {
    constexpr double rate = 48000;
    PlaybackSchedule schedule{};
    schedule.mT1 = 100;
    schedule.GetPolicy().Initialize(schedule, rate);
    auto& queue = schedule.mTimeQueue;
    queue.Init(10);
    queue.Prime(0);
    auto produce = [&](size_t grains) {
        const size_t frames = grains * TimeQueueGrainSize;
        queue.Producer(schedule, {frames, frames, frames});
    };
    size_t consumed = 0;
    auto consume = [&] {
        const double actual = queue.Consumer(TimeQueueGrainSize, rate);
        const double expected = ++consumed * TimeQueueGrainSize / rate;
        if (std::abs(actual - expected) < 1e-9) return true;
        std::cerr << "Playback queue, batch " << batchSize << " expected " << expected
                  << "s, got " << actual << "s\n";
        return false;
    };
    if (warmup) {
        produce(warmup);
        for (size_t i = 0; i < warmup; ++i) if (!consume()) return false;
    }
    for (size_t i = 0; i < 30; i += batchSize) produce(batchSize);
    for (size_t i = 0; i < 30; ++i) if (!consume()) return false;
    return true;
}

// Reversing a stretch or passing through unity must not cancel overlapping
// FFT frames. A 440 Hz sine keeps a predictable level across these changes.
static bool checkStretchLevel() {
    constexpr int block = 256;
    staffpad::TimeAndPitch processor(4096);
    processor.setup(1, block);
    float input[block], output[block];
    const float* in = input;
    float* out = output;
    int sample = 0, windows = 0;
    double minRms = 1.0;
    for (double ratio : {1.25, 0.8, 1.0, 1.25, 1.0, 0.8}) {
        processor.setTimeStretchAndPitchFactor(ratio, 1.0);
        for (int i = 0; i < 80; ++i) {
            for (auto& value : input)
                value = std::sin(2 * std::acos(-1.0) * 440 * sample++ / 48000);
            processor.feedAudio(&in, block);
            while (processor.getNumAvailableOutputSamples() >= block) {
                processor.retrieveAudio(&out, block);
                if (++windows <= 32) continue; // skip the initial latency
                double energy = 0;
                for (float value : output) energy += value * value;
                if (!std::isfinite(energy)) return false;
                minRms = std::min(minRms, std::sqrt(energy / block));
            }
        }
    }
    std::cout << "Lowest 256-sample RMS across stretch changes: " << minRms << std::endl;
    return windows > 400 && minRms > 0.5;
}

// Minimal Windows AUP3 dictionary and document for <x>🎵</x>. Using the Mac
// writer here would exercise the UTF-32 path and miss the surrogate pair.
class WindowsDocument final : public BufferedStreamReader {
    static constexpr unsigned char bytes[] = {
        0, 2,                        // FT_CharSize, UTF-16
        15, 0, 0, 2, 0, 'x', 0,      // FT_Name
        1, 0, 0,                     // FT_StartTag
        11, 4, 0, 0, 0, 0x3c, 0xd8, 0xb5, 0xdf, // FT_Data, U+1F3B5
        2, 0, 0                      // FT_EndTag
    };
    size_t pos{};
    bool HasMoreData() const override { return pos < sizeof(bytes); }
    size_t ReadData(void* dst, size_t capacity) override {
        const size_t n = std::min(capacity, sizeof(bytes) - pos);
        std::memcpy(dst, bytes + pos, n);
        pos += n;
        return n;
    }
};

struct DocumentHandler final : XMLTagHandler {
    std::string content;
    bool HandleXMLTag(const std::string_view& tag, const AttributesList&) override { return tag == "x"; }
    XMLTagHandler* HandleXMLChild(const std::string_view&) override { return nullptr; }
    void HandleXMLContent(const std::string_view& value) override { content = value; }
};

int main() {
    wxInitializer wx;
    if (!wx.IsOk()) return 1;
    bool ok = checkTimeQueue(5, 1);
    ok = checkSpliceGain() && ok;
    ok = checkTimeQueue(0, 3) && ok;
    ok = checkStretchLevel() && ok;
    WindowsDocument doc;
    DocumentHandler handler;
    if (!ProjectSerializer::Decode(doc, &handler) || handler.content != "🎵") {
        std::cerr << "Failed to decode UTF-16 project text\n";
        return 1;
    }
    return ok ? 0 : 1;
}
