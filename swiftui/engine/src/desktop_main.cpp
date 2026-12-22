// One offline operation per process keeps plug-ins and AU3's singleton project
// off the WebView thread. The host owns a private job directory and all names.
#include "audacity_engine.h"
#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

#include <cstdio>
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

QJsonDocument run(const QJsonObject& request) {
    const auto op = request["op"].toString();
    const auto plugin = request["plugin"].toString().toUtf8();
    if (op == "effects") return take(au_effects_list_json());
    if (op == "parameters") return take(au_effect_get_params_json(plugin.constData()));
    if (op == "formats") return take(au_export_formats_json());
    if (op == "project") {
        check(au_project_open_version(file("input.aup3"), false), "Cannot open this project");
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
        check(au_project_save_as(file("output.aup3")), "Cannot save project");
        return QJsonDocument(snapshot);
    }
    if (op == "loudness") return take(au_analyze_loudness_json(0, snapshot["duration"].toDouble(), false));
    if (op == "effect") {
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
    check(au_export_audio(out, format.toUtf8(), 48000, tracks.size() > 1 ? 2 : channels,
                          false, 0, 0, nullptr), "Audio export failed");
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
