#include "loudness_bs1770.h"
#include "scope_buffer.h"

#include <chrono>
#include <cstdlib>
#include <iostream>
#include <thread>

using namespace au_studio;
using namespace std::chrono;

namespace {
void check(bool ok, const char* message) {
    if (!ok) {
        std::cerr << "Meter check failed: " << message << std::endl;
        std::abort();
    }
}

void testRestart() {
    ScopeBuffer buffer;
    uint64_t cursor = 0;
    std::vector<float> l, r;
    float input[] = {1, 2, 3, 4, 5, 6};
    buffer.push(input, 2, 1);
    check(buffer.drain(cursor, l, r) == 2 && l == r && l.back() == 2, "mono");
    buffer.reset();
    check(buffer.latest(l.data(), r.data(), 2) == 0, "reset keeps old frames out of scope");
    buffer.push(input, 3, 2);
    check(buffer.drain(cursor, l, r) == 3 && l.front() == 1 && r.back() == 6, "quick restart");
    check(buffer.drain(cursor, l, r) == 0, "no duplicate frames");

    // Half a second without a UI poll at the highest supported rate.
    std::vector<float> delayed(192000, 0.25f);
    for (size_t i = 0; i < delayed.size(); i += 960) buffer.push(delayed.data() + i, 960, 1);
    check(buffer.drain(cursor, l, r) == delayed.size() && l == delayed && r == delayed,
          "delayed poll keeps every frame");
    const auto before = cursor;
    std::vector<float> large(ScopeBuffer::capacity + 37);
    for (size_t i = 0; i < large.size(); ++i) large[i] = static_cast<float>(i);
    buffer.push(large.data(), large.size(), 1);
    check(buffer.drain(cursor, l, r) == ScopeBuffer::capacity && l.front() == 37
          && r.back() == large.back() && cursor == before + large.size(), "oversized callback");
}

void testShortClips() {
    constexpr int rate = 48000;
    LoudnessMeterBS1770 meter(rate);
    std::vector<float> tone(rate / 2);
    for (size_t i = 0; i < tone.size(); ++i)
        tone[i] = 0.25f * std::sin(2 * LoudnessMeterBS1770::kPi * 1000 * i / rate);
    for (int ms : {50, 100, 199, 250, 399, 400, 500}) {
        meter.reset(rate);
        meter.processStereo(tone.data(), tone.data(), rate * ms / 1000);
        meter.finishOffline();
        const auto m = meter.metrics();
        check(m.hasSignal && std::abs(m.integratedLufs + 12.04f) < 0.15f
              && std::abs(m.truePeakMax + 12.04f) < 0.15f, "short tone level");
    }
    meter.reset(rate);
    meter.finishOffline();
    check(!meter.metrics().hasSignal, "silence after reset");
}

// Repeatable, asymmetric stereo pairs let us detect both channel tears and
// partially overwritten windows independently of how the OS schedules reads.
float sample(uint64_t frame) {
    return (static_cast<int>(frame % 65521) - 32760) / 65536.0f;
}

void testReaders(int secondsToRun) {
    constexpr uint64_t rate = 192000;
    constexpr size_t block = 960;
    const auto total = secondsToRun ? rate * secondsToRun : rate * 50;
    ScopeBuffer buffer;
    std::atomic<bool> finished{false};
    std::thread writer([&] {
        float data[block * 2];
        auto next = steady_clock::now();
        for (uint64_t pos = 0; pos < total; pos += block) {
            for (size_t i = 0; i < block; ++i) {
                const auto v = sample(pos + i);
                data[2 * i] = v;
                data[2 * i + 1] = 0.25f - v;
            }
            buffer.push(data, block, 2);
            if (secondsToRun) {
                // A suspended audio device does not replay minutes of
                // missed callbacks in a burst when the computer wakes up.
                constexpr auto period = microseconds(block * 1000000 / rate);
                const auto now = steady_clock::now();
                if (now > next + period) next = now;
                next += period;
                std::this_thread::sleep_until(next);
            } else if (pos % (block * 32) == 0) std::this_thread::sleep_for(microseconds(50));
        }
        finished.store(true);
    });
    std::vector<float> l, r;
    float left[256], right[256];
    uint64_t cursor = 0, skipped = 0, report = 0;
    LoudnessMeterBS1770 meter(rate);
    for (;;) {
        const auto done = finished.load();
        const auto before = cursor;
        const auto n = buffer.drain(cursor, l, r);
        check(cursor >= before + n, "monotonic cursor");
        skipped += cursor - before - n;
        for (size_t i = 0; i < n; ++i) {
            const auto v = sample(cursor - n + i);
            check(l[i] == v && r[i] == 0.25f - v, "continuous stereo read");
        }
        const auto count = buffer.latest(left, right, 256);
        for (size_t i = 0; i < count; ++i)
            check(right[i] == 0.25f - left[i], "stereo snapshot");
        if (secondsToRun && n) {
            meter.processStereo(l.data(), r.data(), n);
            const auto m = meter.metrics();
            if (cursor > rate * 4) check(m.hasSignal && std::isfinite(m.integratedLufs), "live levels");
            if (cursor >= report) {
                std::cout << "frames=" << cursor << " skipped=" << skipped
                          << " LUFS=" << m.integratedLufs << " peak=" << m.truePeakMax << std::endl;
                report = cursor + rate * 300;
            }
        }
        if (done) break;
        if (secondsToRun) std::this_thread::sleep_for(milliseconds(16));
    }
    writer.join();
    check(cursor == total && skipped < total, "final position");
    if (secondsToRun) check(skipped == 0, "real-time consumer fell behind");
    std::cout << "PASS frames=" << cursor << " skipped=" << skipped << std::endl;
}
} // namespace

int main(int argc, char** argv) {
    testRestart();
    testShortClips();
    testReaders(argc > 1 ? std::max(0, std::atoi(argv[1])) : 0);
}
