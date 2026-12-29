#include "engine_internal.h"
#include "au3-wave-track/WaveTrack.h"
#include "au3-wave-track/WaveClip.h"
#include <climits>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QTemporaryFile>
#include <sndfile.h>
#include <array>
#include <cfloat>
#include <cmath>
#include <memory>
#include <stdexcept>

using namespace au_studio;

namespace {
constexpr int block = 16384;
struct ChannelStats {
    float minimum = FLT_MAX, maximum = -FLT_MAX, peak = -1;
    double sum = 0, power = 0;
    qint64 minAt = 0, maxAt = 0, peakAt = 0, clipped = 0;
    void push(float x, qint64 i) {
        if (!std::isfinite(x)) throw std::runtime_error("Audio contains an invalid sample.");
        if (x < minimum) { minimum = x; minAt = i; }
        if (x > maximum) { maximum = x; maxAt = i; }
        if (std::abs(x) > peak) { peak = std::abs(x); peakAt = i; }
        if (std::abs(x) >= 1.0f) ++clipped;
        power += static_cast<double>(x) * x;
        sum += x;
    }
    QJsonObject json(qint64 n) const {
        return {{"minimum",minimum},{"maximum",maximum},{"peak",peak},{"minAt",minAt},{"maxAt",maxAt},
                {"peakAt",peakAt},{"rms",std::sqrt(power/n)},{"dc",sum/n},{"clipped",clipped}};
    }
};
struct Analysis {
    int rate, channels;
    qint64 frames = 0;
    ChannelStats stats[2];
    LoudnessMeterBS1770 meter;
    Analysis(int rate, int channels) : rate(rate), channels(channels), meter(rate) {
        if (channels < 1 || channels > 2 || rate < 8000 || rate > 384000)
            throw std::runtime_error("Choose mono or stereo audio between 8 and 384 kHz.");
    }
    void push(float* left, float* right, int count) {
        if (channels == 1) std::fill_n(right, count, 0.0f); // One channel contributes to BS.1770 energy.
        for (int i = 0; i < count; ++i) {
            stats[0].push(left[i], frames + i);
            if (channels == 2) stats[1].push(right[i], frames + i);
        }
        frames += count;
        meter.processStereo(left, right, count);
    }
    QJsonObject finish(const QString& format) {
        if (!frames) throw std::runtime_error("There is no audio to measure.");
        meter.finishOffline();
        const auto m = meter.metrics();
        QJsonArray data;
        for (int i = 0; i < channels; ++i) data.append(stats[i].json(frames));
        const bool shortFile = frames * 10 < rate * 4;
        return {{"format",format},{"rate",rate},{"channels",channels},{"frames",frames},{"stats",data},
                {"lufs",m.integratedLufs},{"truePeak",m.truePeakMax},{"signal",m.hasSignal},
                {"warning",shortFile ? "Under 400 ms" : !m.hasSignal || m.integratedLufs <= -70 ? "Silent or below gate" : ""}};
    }
};
using AudioFile = std::unique_ptr<SNDFILE, decltype(&sf_close)>;
AudioFile openAudio(const QString& path, int mode, SF_INFO& info) {
#ifdef _WIN32
    auto* f = sf_wchar_open(path.toStdWString().c_str(), mode, &info);
#else
    auto* f = sf_open(path.toUtf8().constData(), mode, &info);
#endif
    if (!f) throw std::runtime_error(mode == SFM_READ ? "Cannot decode this audio file." : "Cannot write the matched copy.");
    return AudioFile(f, sf_close);
}
QString describe(int format) {
    SF_FORMAT_INFO major{}, sub{};
    major.format = format & SF_FORMAT_TYPEMASK;
    sub.format = format & SF_FORMAT_SUBMASK;
    sf_command(nullptr, SFC_GET_FORMAT_INFO, &major, sizeof(major));
    sf_command(nullptr, SFC_GET_FORMAT_INFO, &sub, sizeof(sub));
    return QString::fromUtf8(major.name ? major.name : "Audio") + " · " + QString::fromUtf8(sub.name ? sub.name : "PCM");
}
QJsonObject scan(const QString& path) {
    SF_INFO info{};
    auto file = openAudio(path, SFM_READ, info);
    Analysis result(info.samplerate, info.channels);
    std::vector<float> raw(block*2), left(block), right(block);
    for (;;) {
        const auto n = sf_readf_float(file.get(), raw.data(), block);
        if (n <= 0) break;
        for (int i = 0; i < n; ++i) {
            left[i] = raw[i*info.channels];
            if (info.channels == 2) right[i] = raw[i*2+1];
        }
        result.push(left.data(), right.data(), static_cast<int>(n));
    }
    if (sf_error(file.get()) || (info.frames > 0 && info.frames != result.frames))
        throw std::runtime_error("Audio ended before the expected sample count.");
    return result.finish(describe(info.format));
}
void writeCopy(const QString& path, const QString& temp, double gain, qint64 frames, int channels, int rate) {
    SF_INFO info{};
    auto input = openAudio(path, SFM_READ, info);
    if (info.channels != channels || info.samplerate != rate || info.frames != frames)
        throw std::runtime_error("The source changed after scanning.");
    SF_INFO out{};
    out.samplerate = rate;
    out.channels = channels;
    out.format = SF_FORMAT_WAV | SF_FORMAT_PCM_24;
    if (frames*channels*3 > 0xffffffffLL - 4096) throw std::runtime_error("This copy exceeds 4 GB.");
    auto output = openAudio(temp, SFM_WRITE, out);
    std::vector<float> samples(block*channels);
    while (frames > 0) {
        const auto n = sf_readf_float(input.get(), samples.data(), block);
        if (n <= 0 || n > frames) throw std::runtime_error("Source audio changed or could not be read.");
        for (int i=0; i<n*channels; ++i) {
            const double value = gain*samples[i];
            if (!std::isfinite(value) || std::abs(value)>1.0) throw std::runtime_error("The level would clip. Lower the true peak limit.");
            samples[i] = static_cast<float>(value);
        }
        if (sf_writef_float(output.get(), samples.data(), n) != n) throw std::runtime_error("Write failed. Check available space.");
        frames -= n;
    }
    if (sf_close(output.release()) != 0) throw std::runtime_error("Could not finish the audio file.");
}
char* encoded(const QJsonObject& object) {
    return dupCString(QJsonDocument(object).toJson(QJsonDocument::Compact).toStdString());
}
}

char* au_measure_audio_json(const char* source, const char* destination, double target, double ceiling) {
    try {
        if (!source || !*source) throw std::runtime_error("Choose an audio source.");
        const auto path = QString::fromUtf8(source);
        auto result = scan(path);
        if (!destination || !*destination || !result["warning"].toString().isEmpty()) return encoded(result);
        if (!std::isfinite(target) || !std::isfinite(ceiling) || target > -5 || target < -60 || ceiling > 0 || ceiling < -30)
            throw std::runtime_error("Check target loudness and peak limit.");
        const auto finalPath = QString::fromUtf8(destination);
        if (QFileInfo::exists(finalPath)) throw std::runtime_error("The output already exists. Choose a new name.");
        QTemporaryFile tmp(finalPath + ".XXXXXX");
        if (!tmp.open()) throw std::runtime_error("Choose a writable destination with enough space.");
        tmp.close();
        const auto gain = std::min(target - result["lufs"].toDouble(), ceiling - 0.005 - result["truePeak"].toDouble());
        writeCopy(path, tmp.fileName(), std::pow(10.0, gain/20), result["frames"].toInteger(),
                  result["channels"].toInt(), result["rate"].toInt());
        auto actual = scan(tmp.fileName());
        if (actual["frames"] != result["frames"]) throw std::runtime_error("The saved copy has an unexpected length.");
        actual["sourceLufs"] = result["lufs"];
        actual["gain"] = gain;
        if (actual["truePeak"].toDouble() > ceiling + .01)
            actual["warning"] = "True peak exceeds limit";
        else if (std::abs(actual["lufs"].toDouble() - target) > .2)
            actual["warning"] = "Target missed at peak limit";
        if (!tmp.rename(finalPath)) throw std::runtime_error("Cannot save this copy. Check the name and space.");
        tmp.setAutoRemove(false);
        actual["written"] = true;
        return encoded(actual);
    } AU_CATCH_ALL_RET(nullptr)
}

char* au_clip_statistics_json(int64_t trackId, int64_t clipId, int first, int frames) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* track = st.findWaveTrack(trackId);
        if (!track || first < 0 || frames <= 0 || first > INT_MAX - frames) return nullptr;
        Analysis result(static_cast<int>(track->GetRate()), static_cast<int>(track->NChannels()));
        std::vector<float> left(block), right(block);
        for (int at = 0; at < frames;) {
            const int n = std::min(block, frames - at);
            if (au_clip_edit_range(trackId, clipId, first + at, left.data(), right.data(), n) != n)
                throw std::runtime_error("Cannot read this clip range.");
            result.push(left.data(), right.data(), n);
            at += n;
        }
        return encoded(result.finish("Raw clip"));
    } AU_CATCH_ALL_RET(nullptr)
}


char* au_track_statistics_json(int64_t trackId, double begin, double end) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* track = st.findWaveTrack(trackId);
        if (!track || !std::isfinite(begin) || !std::isfinite(end) || begin < 0 || end <= begin || end > 86400*7)
            throw std::runtime_error("Select a valid time range.");
        const auto rate = track->GetRate();
        const auto first = std::llround(begin*rate), last = std::llround(end*rate);
        Analysis result(static_cast<int>(rate), static_cast<int>(track->NChannels()));
        std::vector<float> left(block), right(block);
        auto silence = [&](qint64 n) {
            std::fill(left.begin(),left.end(),0);
            std::fill(right.begin(),right.end(),0);
            while (n > 0) {
                const int take = static_cast<int>(std::min<qint64>(n,block));
                result.push(left.data(), right.data(), take);
                n -= take;
            }
        };
        // Intervals are not necessarily stored in timeline order.
        std::vector<std::shared_ptr<WaveClip>> clips;
        for (const auto& c : track->Intervals()) if (c) clips.push_back(c);
        std::sort(clips.begin(),clips.end(),[](const auto& a, const auto& b) {
            return a->GetPlayStartSample() < b->GetPlayStartSample();
        });
        auto cursor = first;
        for (const auto& c : clips) {
            const auto start = c->GetPlayStartSample().as_long_long();
            const auto limit = std::min(last, c->GetPlayEndSample().as_long_long());
            if (cursor >= limit || start >= last) continue;
            if (cursor < start) { silence(start-cursor); cursor = start; }
            while (cursor < limit) {
                int n = static_cast<int>(std::min<qint64>(block, limit - cursor));
                if (cursor-start > INT_MAX ||
                    au_clip_edit_range(trackId, c->GetId(), static_cast<int>(cursor-start), left.data(), right.data(), n) != n)
                    throw std::runtime_error("Could not read all selected samples.");
                result.push(left.data(), right.data(), n);
                cursor += n;
            }
        }
        if (cursor < last) silence(last-cursor);
        return encoded(result.finish("Raw track"));
    } AU_CATCH_ALL_RET(nullptr)
}
