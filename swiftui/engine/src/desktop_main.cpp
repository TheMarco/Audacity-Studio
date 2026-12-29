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
#include <algorithm>
#include <memory>
#include <vector>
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

// Transfer marker types in one edit. A clip anchor which cannot survive a
// rendered layout becomes a pinned cue at its current timeline position.
void restoreMarkers(const QJsonArray& markers, const QJsonArray& tracks) {
    if (markers.isEmpty()) return;
    std::vector<QByteArray> titles;
    std::vector<AUCue> cues;
    std::vector<AUCueBinding> bindings;
    titles.reserve(markers.size());
    for (const auto& entry : markers) {
        const auto m = entry.toObject();
        titles.push_back(m["title"].toString().toUtf8());
        cues.push_back({m["t0"].toDouble(), m["t1"].toDouble(), titles.back().constData(), m["kind"].toInt()});
        const auto index = m["anchorTrack"].toInt(-1);
        const auto id = index >= 0 && index < tracks.size() ? tracks.at(index).toObject()["id"].toInteger(-1) : -1;
        bindings.push_back({id, m["pinned"].toBool() || m.contains("anchor")});
    }
    check(au_label_add_set_bound("Markers", cues.data(), bindings.data(), static_cast<int>(cues.size())),
          "Cannot restore project markers");
}

bool activeRack(const QJsonObject& rack) {
    if (!rack["active"].toBool()) return false;
    for (const auto& item : rack["slots"].toArray())
        if (item.toObject()["active"].toBool()) return true;
    return false;
}

QJsonDocument run(const QJsonObject& request) {
    const auto op = request["op"].toString();
    const auto plugin = op == "denoise" ? QByteArray("builtin:Noise Reduction") : request["plugin"].toString().toUtf8();
    if (op == "review") {
        QFile input("input.f32");
        if (!input.open(QIODevice::ReadOnly) || input.size()<=0 || input.size()%4 || input.size()>536870912)
            throw std::runtime_error("Invalid review buffer");
        const auto bytes=input.size();
        std::vector<float> samples(static_cast<size_t>(bytes/4));
        if (input.read(reinterpret_cast<char*>(samples.data()),bytes)!=bytes)
            throw std::runtime_error("Incomplete review buffer");
        auto result=take(au_audio_review(QJsonDocument(request).toJson(QJsonDocument::Compact).constData(),
                                        samples.data(),static_cast<int>(samples.size())));
        if (result.object().contains("error")) throw std::runtime_error(result.object()["error"].toString().toStdString());
        if (request["action"]!="scan" && request["action"]!="fit") {
            QFile output("output.f32");
            if (!output.open(QIODevice::WriteOnly) || output.write(reinterpret_cast<const char*>(samples.data()),bytes)!=bytes ||
                !output.flush()) throw std::runtime_error("Could not write the review buffer.");
        }
        return result;
    }
    if (op == "measure" || op == "match") {
        const auto ext = request["extension"].toString("wav").toLower();
        if (!QStringList{"wav","flac","mp3","ogg","oga","opus","aif","aiff","caf","au","w64"}.contains(ext))
            throw std::runtime_error("Unsupported measurement source");
        const auto input = file("input." + ext), output = file("output.wav");
        return take(au_measure_audio_json(input.constData(), op == "match" ? output.constData() : nullptr,
                                         request["target"].toDouble(-16), request["ceiling"].toDouble(-1)));
    }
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
        const auto grid = request["grid"].toObject();
        if (grid["mode"] == "musical") {
            check(au_project_set_tempo(grid["bpm"].toDouble()) &&
                  au_project_set_time_signature(grid["beats"].toInt(), grid["unit"].toInt()),
                  "Could not set project tempo");
        }
        for (qsizetype i = 0; i < stems.size(); ++i) {
            const auto stem = stems.at(i).toObject();
            const auto path = file(QString("track-%1.wav").arg(i));
            const auto name = stem["name"].toString().toUtf8();
            if (stem["empty"].toBool()) {
                const auto count = stem["channels"].toInt();
                check((count == 1 || count == 2) && au_track_add_wave(name.constData(), count, 48000) >= 0,
                      "Could not create an empty lane");
                continue;
            }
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
            if (t.contains("color")) check(au_track_set_color(id, t["color"].toInt()), "Cannot set track color");
            if (t.contains("extraTail"))
                check(au_track_set_tail(id,t["extraTail"].toDouble(-1)), "Cannot set track tail");
            if (!t["clips"].toArray().isEmpty())
                check(au_restore_rendered_layout(id, QJsonDocument(t["clips"].toArray()).toJson(QJsonDocument::Compact)),
                      "Cannot restore clip layout");
            check(au_track_set_gain_db(id, t["gain"].toDouble()) && au_track_set_pan(id, t["pan"].toDouble())
                  && au_track_set_solo(id, t["solo"].toBool()) && au_track_set_mute(id, t["mute"].toBool()),
                  "Could not set track mix");
        }
        // A duck is a timeline multiplier, distinct from the baked clip
        // fades. Source indexes refer to the ordered strips in this job.
        for (qsizetype i = 0; i < stems.size(); ++i) {
            auto plan = stems.at(i).toObject()["duck"].toObject();
            if (plan.isEmpty()) continue;
            const auto id = tracks.at(i).toObject()["id"].toInteger();
            std::vector<AUGainPoint> points;
            for (const auto& entry : plan.take("points").toArray()) {
                const auto pair = entry.toArray();
                check(pair.size()==2 && pair[0].isDouble() && pair[1].isDouble(), "Invalid dip");
                points.push_back({pair[0].toDouble(), pair[1].toDouble()});
            }
            QJsonArray ids;
            for (const auto& index : plan.take("sourceIndexes").toArray()) {
                auto source = index.toInt(-1);
                check(source>=0 && source<tracks.size() && source!=i, "A speech track is missing");
                ids.append(tracks.at(source).toObject()["id"]);
            }
            plan.remove("sourceIds");
            if (!ids.isEmpty()) plan["sourceIds"] = ids;
            check(!points.empty() && au_track_duck(id, points.data(), static_cast<int>(points.size()),
                  QJsonDocument(plan).toJson(QJsonDocument::Compact), 0, 0), "Could not restore the ducking curve");
        }
        restoreMarkers(request["markers"].toArray(), tracks);
        if (request.contains("buses")) {
            QJsonArray lanes;
            for (qsizetype i = 0; i < stems.size(); ++i) {
                const auto stem = stems[i].toObject();
                if (!stem.contains("route")) continue;
                lanes.append(QJsonObject{{"id", tracks[i].toObject()["id"]}, {"route", stem["route"]}});
            }
            const QJsonObject plan{{"buses", request["buses"]}, {"tracks", lanes}};
            check(au_mix_configure(QJsonDocument(plan).toJson(QJsonDocument::Compact), false, 0, 0),
                  "Cannot restore project routing");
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
        QJsonArray direct;
        for (const auto& entry : tracks) {
            const auto t = entry.toObject();
            if (t.contains("route"))
                direct.append(QJsonObject{{"id", t["id"]},
                    {"route", QJsonObject{{"output", 0}, {"sends", QJsonArray{}}}}});
        }
        if (!direct.isEmpty() || !snapshot["buses"].toString().isEmpty()) {
            // Keep sends, room returns and automation editable. Printing
            // them here would apply a bus twice or silence a muted bus.
            const QJsonObject plan{{"buses", QJsonArray{}}, {"tracks", direct}};
            check(au_mix_configure(QJsonDocument(plan).toJson(QJsonDocument::Compact), false, 0, 0),
                  "Could not isolate project buses");
        }
        for (const auto& entry : tracks) {
            const auto id = entry.toObject()["id"].toInteger();
            check(au_track_set_selected(id, false) && au_track_set_mute(id, false)
                  && au_track_set_solo(id, false) && au_track_set_gain_db(id, 0)
                  && au_track_set_pan(id, 0), "Cannot isolate project track");
        }
        for (const auto& entry : tracks) {
            auto t = entry.toObject();
            const auto clips = t["clips"].toArray();
            if (clips.isEmpty()) {
                if (op == "project") { t["empty"] = true; exported.append(t); }
                continue;
            }
            const auto id = t["id"].toInteger();
            const auto path = file(QString("track-%1.wav").arg(exported.size()));
            const bool editableMute = !t.contains("frozenUntil") && !activeRack(t["rack"].toObject());
            double end = t["frozenUntil"].toDouble(), audible = 0;
            for (const auto& item : clips) {
                const auto clip = item.toObject();
                end = std::max(end, clip["end"].toDouble());
                if (!clip["muted"].toBool()) audible = std::max(audible, clip["end"].toDouble());
            }
            if (!editableMute) {
                // Printing a rack includes its full decay. Transfer the time
                // as a setting only when its audio isn't already printed.
                const auto tail = t.take("extraTail").toDouble();
                if (audible>0 && !t.contains("frozenUntil")) end = std::max(end, audible+tail);
            }
            t["editableMute"] = editableMute;
            t["editableClipRack"] = editableMute;
            if (editableMute && t.contains("duckSettings")) {
                auto plan = QJsonDocument::fromJson(t["duckSettings"].toString().toUtf8()).object();
                if (plan["dips"].isArray() && plan["voices"].isArray()) {
                    plan["points"] = take(au_track_duck_points_json(id)).array();
                    t["duck"] = plan;
                    t.remove("duckSettings");
                }
            }
            check(au_track_set_selected(id, true)
                  && (editableMute ? au_export_editable_track(id, path, end, precision, t.contains("duck"))
                                   : au_export_audio_ex(path, "WAV", 48000, t["channels"].toInt(2), true, true, 0, end, precision))
                  && au_track_set_selected(id, false), "Cannot render project track");
            exported.append(t);
        }
        check(!exported.isEmpty(), "Project contains no audio tracks");
        return QJsonDocument(QJsonObject{{"tracks",exported}, {"markers",markers}, {"buses",snapshot["buses"]},
            {"tempo",snapshot["tempo"]}, {"beats",snapshot["timeSigUpper"]}, {"unit",snapshot["timeSigLower"]}});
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
    // File measurement and scratch-buffer DSP use neither the project nor
    // the plug-in registry. Scanning a folder should never rescan plug-ins.
    const auto op = request.object()["op"].toString();
    const bool projectJob = op != "review" && op != "measure" && op != "match";
    try {
        if (projectJob) check(au_engine_init(share), "Engine could not start");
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
    if (projectJob) au_engine_shutdown();
    return status;
}
