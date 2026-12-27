// One offline operation per process keeps plug-ins and AU3's singleton project
// off the WebView thread. The host owns a private job directory and all names.
#include "audacity_engine.h"
#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

#include <cmath>
#include <cstdio>
#include <set>
#include <memory>
#include <stdexcept>

namespace {
void check(bool ok, const char* fallback) {
    if (!ok) {
        const char* error = au_engine_last_error();
        throw std::runtime_error(error && *error ? error : fallback);
    }
}

QJsonDocument take(char* json) {
    std::unique_ptr<char, decltype(&au_engine_free_string)> ptr(json, au_engine_free_string);
    check(ptr != nullptr, "Missing engine response");
    auto doc = QJsonDocument::fromJson(ptr.get());
    check(!doc.isNull(), "Invalid engine response");
    return doc;
}

QByteArray file(const QString& leaf) {
    return QDir::current().absoluteFilePath(leaf).toUtf8();
}

// The editor provides rendered 48 kHz tracks plus ordered, disjoint cuts.
// Split on the exact frame boundaries. Only remove declared silent gaps.
void restoreClips(const QJsonObject& track, const QJsonArray& clips) {
    if (clips.isEmpty()) return;
    constexpr double rate = 48000;
    const auto id = track["id"].toInteger();
    const auto source = track["clips"].toArray();
    if (source.size() != 1) throw std::runtime_error("Expected one rendered clip");
    const auto length = std::llround(source.first().toObject()["end"].toDouble()*rate);
    qint64 cursor = 0;
    std::set<qint64> gaps, cuts;
    for (const auto& entry : clips) {
        const auto at = entry.toObject()["at"].toInteger(-1);
        const auto frames = entry.toObject()["frames"].toInteger(-1);
        if (at < cursor || at >= length || frames <= 0 || frames > length-at)
            throw std::runtime_error("Invalid clip layout");
        if (at > cursor) gaps.insert(cursor);
        if (at > 0) cuts.insert(at);
        cursor = at+frames;
        if (cursor < length) cuts.insert(cursor);
    }
    if (cursor != length) throw std::runtime_error("Incomplete clip layout");
    for (auto cut : cuts)
        check(au_clip_split_at(id, cut/rate), "Cannot split the rendered track");
    if (gaps.empty()) return;
    const auto state = take(au_state_snapshot_json()).object();
    for (const auto& row : state["tracks"].toArray()) {
        if (row.toObject()["id"].toInteger() != id) continue;
        for (const auto& c : row.toObject()["clips"].toArray()) {
            const auto clip = c.toObject();
            if (gaps.erase(std::llround(clip["start"].toDouble()*rate)))
                check(au_clip_delete(id, clip["id"].toInteger(), false), "Cannot restore a gap");
        }
    }
    if (!gaps.empty()) throw std::runtime_error("Could not match a clip boundary");
}

QJsonDocument run(const QJsonObject& request) {
    const auto op = request["op"].toString();
    const auto plugin = op == "denoise" ? QByteArray("builtin:Noise Reduction") : request["plugin"].toString().toUtf8();
    if (op == "effects") return take(au_effects_list_json());
    if (op == "parameters") return take(au_effect_get_params_json(plugin.constData()));
    if (op == "formats") return take(au_export_formats_json());
    // Jobs have separate projects. Learn the print inside this process, then
    // remove its audio before importing the actual selection for rendering.
    if (op == "denoise") {
        check(au_import_file(file("noise.wav"), -1, 0), "Cannot read the noise print");
        const auto noise = take(au_state_snapshot_json()).object();
        const auto rows = noise["tracks"].toArray();
        check(rows.size() == 1 && rows.first().toObject()["kind"] == "wave", "Expected one noise print");
        const auto id = rows.first().toObject()["id"].toInteger();
        check(au_noise_reduction_capture_profile_targeted(id, 0, noise["duration"].toDouble()),
              "Choose a longer sample of background noise");
        check(au_track_delete(id), "Cannot remove the noise print track");
    }
    const auto stems = request["tracks"].toArray();
    if (op == "project") {
        check(au_project_open_version(file(request["extension"] == "aup4" ? "input.aup4" : "input.aup3"), false),
              "Cannot open this project");
    } else if (op == "save" && !stems.isEmpty()) {
        for (qsizetype i = 0; i < stems.size(); ++i) {
            const auto stem = stems.at(i).toObject();
            const auto path = file(QString("track-%1.wav").arg(i));
            const auto name = stem["name"].toString().toUtf8();
            const char* paths[] = {path.constData()};
            const char* names[] = {name.constData()};
            check(au_import_stems(paths, names, 1, 0), "Track import failed");
        }
    } else {
        const auto ext = request["extension"].toString("wav").toLower();
        if (!QStringList{"wav","aiff","aif","flac","ogg","oga","opus","mp3","mp2","wv","m4a","wma","mp4","aac","caf"}.contains(ext))
            throw std::runtime_error("Unsupported audio file");
        check(au_import_file(file("input." + ext), -1, 0), "Could not import audio");
    }
    const auto snapshot = take(au_state_snapshot_json()).object();
    QJsonArray tracks;
    for (const auto& entry : snapshot["tracks"].toArray())
        if (entry.toObject()["kind"] == "wave") tracks.append(entry);
    check(!tracks.isEmpty(), "No audio tracks");
    const auto first = tracks.at(0).toObject();
    const auto channels = first["channels"].toInt(2);
    if (op == "save") {
        for (qsizetype i = 0; i < stems.size(); ++i) {
            const auto t = stems.at(i).toObject();
            const auto id = tracks.at(i).toObject()["id"].toInteger();
            restoreClips(tracks.at(i).toObject(), t["clips"].toArray());
            check(au_track_set_gain_db(id, t["gain"].toDouble()) && au_track_set_pan(id, t["pan"].toDouble())
                  && au_track_set_solo(id, t["solo"].toBool()) && au_track_set_mute(id, t["mute"].toBool()),
                  "Could not set track mix");
        }
        for (const auto& marker : request["markers"].toArray()) {
            const auto label = marker.toObject();
            const auto name = label["title"].toString().toUtf8();
            check(au_label_add(-1, label["t0"].toDouble(), label["t1"].toDouble(), name.constData()) >= 0,
                  "Cannot save project marker");
        }
        check(au_project_save_as(file("output.aup3")), "Cannot save project");
        return QJsonDocument(snapshot);
    }
    const char* precision = request["float32"].toBool() ? R"({"float32":true})" : nullptr;
    // File imports can contain several synchronized channels or streams.
    // Reuse the project renderer so they stay editable instead of being
    // summed by the ordinary "convert" job used for previews and mixdowns.
    if (op == "import" || (op == "project" && request["separate"].toBool())) {
        QJsonArray markers;
        for (const auto& row : snapshot["tracks"].toArray())
            for (const auto& label : row.toObject()["labels"].toArray()) markers.append(label);

        // A limiter or compressor on the sum cannot be reproduced by
        // applying it to each isolated track. Offer the intact stereo mix
        // before changing any controls on this disposable copy.
        const auto rack = snapshot["masterRack"].toObject();
        QJsonArray effects;
        if (rack["active"].toBool()) {
            for (const auto& entry : rack["slots"].toArray()) {
                const auto effect = entry.toObject();
                if (effect["active"].toBool()) effects.append(effect["name"]);
            }
        }
        const auto mode = request["masterMode"].toString();
        if (!effects.isEmpty() && mode == "ask")
            return QJsonDocument(QJsonObject{{"tracks", QJsonArray{}}, {"masterEffects", effects}});
        if (mode == "mix") {
            check(au_export_audio(file("track-0.wav"), "WAV", 48000, 2, false, 0, 0, precision),
                  "Cannot render master mix");
            const QJsonObject mix{{"name", "Master mix"}, {"gainDb", 0}, {"pan", 0},
                                  {"mute", false}, {"solo", false}};
            return QJsonDocument(QJsonObject{{"tracks", QJsonArray{mix}}, {"markers", markers}});
        }
        if (!effects.isEmpty())
            check(au_rtfx_set_rack_active(-1, false), "Cannot bypass master effects");
        // Work on the disposable project copy only. Preserve gain, pan and
        // mute/solo as editable controls instead of baking them into the PCM.
        QJsonArray exported;
        for (const auto& entry : tracks) {
            const auto id = entry.toObject()["id"].toInteger();
            check(au_track_set_selected(id, false) && au_track_set_mute(id, false)
                  && au_track_set_solo(id, false) && au_track_set_gain_db(id, 0)
                  && au_track_set_pan(id, 0), "Cannot isolate project track");
        }
        for (const auto& entry : tracks) {
            const auto t = entry.toObject();
            if (t["clips"].toArray().isEmpty()) continue;
            const auto id = t["id"].toInteger();
            const auto path = file(QString("track-%1.wav").arg(exported.size()));
            check(au_track_set_selected(id, true)
                  && au_export_audio_ex(path, "WAV", 48000, t["channels"].toInt(2), false, true, 0, 0, precision)
                  && au_track_set_selected(id, false), "Cannot render project track");
            exported.append(entry);
        }
        check(!exported.isEmpty(), "Project contains no audio clips");
        return QJsonDocument(QJsonObject{{"tracks",exported}, {"markers",markers}});
    }
    if (op == "loudness") return take(au_analyze_loudness_json(0, snapshot["duration"].toDouble(), false));
    if (op == "clipping") return take(au_track_clipping_json(first["id"].toInteger(), 0, 0));
    if (op == "effect" || op == "denoise") {
        auto params = QJsonDocument(request["params"].toObject()).toJson(QJsonDocument::Compact);
        check(au_effect_apply_targeted(plugin.constData(), first["id"].toInteger(),
              request["t0"].toDouble(), request["t1"].toDouble(snapshot["duration"].toDouble()),
              request["low"].toDouble(-1), request["high"].toDouble(-1),
              params == "{}" ? nullptr : params.constData()), "Effect could not be applied");
    } else if (op != "convert" && op != "project") {
        throw std::runtime_error("Unknown engine operation");
    }
    const auto format = request["format"].toString("WAV").toUpper();
    if (!QStringList{"WAV","FLAC","MP3","AIFF","OGG","OPUS","MP2","WAVPACK"}.contains(format))
        throw std::runtime_error("Unsupported export format");
    const auto out = file("output." + format.toLower());
    const auto depth = QJsonDocument(QJsonObject{{"bitDepth", request["bitDepth"]}}).toJson(QJsonDocument::Compact);
    check(au_export_audio(out, format.toUtf8(), 48000, tracks.size() > 1 ? 2 : channels,
                          false, 0, 0, request.contains("bitDepth") ? depth.constData() : precision), "Audio export failed");
    return take(au_state_snapshot_json());
}
}

int main(int argc, char** argv) {
    QCoreApplication app(argc, argv);
    QFile input("request.json");
    if (!input.open(QIODevice::ReadOnly)) return 2;
    const auto request = QJsonDocument::fromJson(input.readAll());
    if (!request.isObject()) return 2;
    const auto share = QDir(app.applicationDirPath()).absoluteFilePath("share").toUtf8();
    qputenv("STUDIO_JOB_DATA", file("session"));
    int status = 0;
    try {
        check(au_engine_init(share), "Engine could not start");
        const auto data = run(request.object()).toJson(QJsonDocument::Compact);
        QFile result("response.json");
        check(result.open(QIODevice::WriteOnly) && result.write(data) == data.size() && result.flush(),
              "Cannot write the engine response");
    } catch (const std::exception& error) {
        QFile message("error.txt");
        if (message.open(QIODevice::WriteOnly)) message.write(error.what());
        std::fprintf(stderr, "%s\n", error.what());
        status = 1;
    }
    au_engine_shutdown();
    return status;
}
