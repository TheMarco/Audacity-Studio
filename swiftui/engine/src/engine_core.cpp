#include "engine_internal.h"
#include "engine_edit.h"

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QSaveFile>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTemporaryFile>
#include <QTextBoundaryFinder>
#include <QUuid>
#include <QtEndian>
#include <sqlite3.h>
#include <sndfile.h>

// Required static registration for SQLite sample blocks (mirrors au3wrap/internal/au3project.cpp)
#include "au3-project-file-io/SqliteSampleBlock.cpp"

#include "au3-audio-devices/AudioIOBase.h"
#include "au3-audio-devices/DeviceManager.h"
#include "au3-audio-io/AudioIO.h"
#include "au3-audio-io/ProjectAudioIO.h"
#include "au3-files/FileNames.h"
#include "au3-import-export/Export.h"
#include "au3-import-export/ExportPlugin.h"
#include "au3-import-export/ExportPluginRegistry.h"
#include "au3-import-export/ExportProgressUI.h"
#include "au3-import-export/ExportUtils.h"
#include "au3-import-export/Import.h"
#include "au3-import-export/ImportPlugin.h"
#include "au3-import-export/ImportProgressListener.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/MixerOptions.h"
#include "au3-module-manager/ModuleManager.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-preferences/Prefs.h"
#include "au3-project-file-io/ProjectFileIO.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-project-history/UndoManager.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-realtime-effects/RealtimeEffectList.h"
#include "au3-realtime-effects/RealtimeEffectState.h"
#include "au3-realtime-effects/SavedMasterEffectList.h"
#include "au3-stretching-sequence/TempoChange.h"
#include "au3-tags/Tags.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-utility/MemoryX.h"
#include "au3-wave-track/WaveTrack.h"
#include "au3-wave-track/WaveTrackUtilities.h"

#include "mod-ffmpeg/FFmpeg.h"
#ifdef __APPLE__
#include "engine_native_import.h"
#include "mod-ffmpeg/lib-ffmpeg-support/FFmpegFunctions.h"
#include <sys/stat.h>
#endif
#include "RegisterExportPlugins.h"
#include "RegisterImportPlugins.h"

#include <wx/init.h>
#include <wx/log.h>
#include <wx/textfile.h>

#include <cerrno>
#include <charconv>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <locale>
#include <sstream>
#include <thread>
#include <filesystem>
#include <string_view>
#include <tuple>

namespace au_studio {

static std::thread::id g_mainThreadId;

EngineState& EngineState::get() {
    static EngineState instance;
    return instance;
}

thread_local std::string EngineState::lastError;

void EngineState::setError(const std::string& msg) {
    lastError = msg;
}

Track* EngineState::findTrack(int64_t trackId) {
    if (!project) return nullptr;
    auto& list = TrackList::Get(*project);
    for (Track* t : list) {
        if (static_cast<int64_t>(t->GetId()) == trackId) {
            return t;
        }
    }
    return nullptr;
}

WaveTrack* EngineState::findWaveTrack(int64_t trackId) {
    return dynamic_cast<WaveTrack*>(findTrack(trackId));
}

LabelTrack* EngineState::findLabelTrack(int64_t trackId) {
    return dynamic_cast<LabelTrack*>(findTrack(trackId));
}

std::shared_ptr<WaveClip> EngineState::findClip(WaveTrack* track, int64_t clipId) {
    if (!track) return nullptr;
    for (auto clip : track->Intervals()) {
        if (clip && clip->GetId() == clipId) {
            return clip;
        }
    }
    return nullptr;
}

// Store positions in original source seconds. A split initially shares the
// source key. Give the half holding the marked sample its own identity
// before trimming the other half can expose the same source sample.
// If the sample was removed, keep a visible pinned cue at the last position.
static void followCues(TrackList& tracks) {
    std::unordered_map<std::string, std::vector<WaveClip*>> sources;
    bool indexed = false;
    for (auto* lane : tracks.Any<LabelTrack>()) {
        bool moved = false;
        for (int i = 0; i < lane->GetNumLabels(); ++i) {
            const auto& current = *lane->GetLabel(i);
            if (current.cue.source.empty()) continue;
            if (!indexed) {
                for (auto* track : tracks.Any<WaveTrack>()) {
                    for (auto c : track->Intervals()) if (!c->CueSource().empty())
                        sources[wxToUtf8(c->CueSource())].push_back(c.get());
                }
                indexed = true;
            }
            auto item = current;
            auto& cue = item.cue;
            const auto& parts = sources[wxToUtf8(cue.source)];
            WaveClip* owner = nullptr;
            for (auto* clip : parts) {
                const double scale = clip->GetStretchRatio();
                double at = clip->GetSequenceStartTime() + cue.offset * scale;
                const double eps = 0.49 / clip->GetRate();
                if (!std::isfinite(at) || !std::isfinite(cue.duration) || cue.duration < 0 ||
                    at < clip->GetPlayStartTime() - eps || at >= clip->GetPlayEndTime() - eps) continue;
                at = std::max(at, clip->GetPlayStartTime());
                // Older projects may already contain overlapping source
                // ranges. Prefer the clip at the marker's saved position.
                const bool matches = std::abs(at - current.getT0()) <= eps;
                if (owner && !matches) continue;
                item.selectedRegion.setTimes(at, std::min(at + cue.duration * scale, clip->GetPlayEndTime()));
                owner = clip;
                if (matches) break;
            }
            if (!owner) { cue.source.clear(); cue.pinned = true; }
            else if (parts.size() > 1) {
                if (owner->CueSource() == cue.source)
                    owner->SetCueSource(utf8ToWx(QUuid::createUuid().toString().toStdString()));
                cue.source = owner->CueSource();
            }
            if (owner && cue.source == current.cue.source &&
                item.getT0() == current.getT0() && item.getT1() == current.getT1()) continue;
            lane->SetLabel(i, item);
            moved = true;
        }
        if (moved) lane->SortLabels();
    }
}

// ChannelGroup::GetEndTime is nonvirtual. The track list sees dry
// intervals only, while a cached effect tail can extend past them.
static double timelineEnd(const TrackList& tracks,const OutputEnds& routed) {
    double end = tracks.GetEndTime();
    for (const auto& item:routed) end=std::max(end,item.second);
    for (auto* lane: tracks.Any<const WaveTrack>())
        if (lane->StudioRender() || lane->StudioTail()>0) end=std::max(end,lane->StudioOutputEnd());
    return end;
}

double studioEndTime(const TrackList& tracks) {
    return timelineEnd(tracks,routedOutputEnds(tracks));
}

void EngineState::pushUndo(const std::string& description, const std::string& shortDesc) {
    if (!project) return;
    clipReader.reset();
    // A mid-take snapshot would save only the already flushed blocks.
    if (recordingTake) {
        recordingTake->pendingEdits = true;
        return;
    }
    for (auto* track : TrackList::Get(*project).Any<WaveTrack>()) track->CheckStudioRender();
    followCues(TrackList::Get(*project));
    // Commit the edit to undo history before writing recovery data. Otherwise
    // a failed autosave leaves modified audio in a supposedly clean project.
    ProjectHistory::Get(*project).PushState(
        TranslatableString::untranslatable(description.c_str()),
        TranslatableString::untranslatable(shortDesc.c_str()),
        UndoPush::NOAUTOSAVE
    );
    resetRecoveryTimer(true);
    flushPendingRecovery();
}

void EngineState::markDirty() {
    if (!project) return;
    auto& undo = UndoManager::Get(*project);
    if (!undo.UnsavedChanges()) undo.MarkUnsaved();
    ProjectHistory::Get(*project).SetDirty(true);
}

void EngineState::collapseSelectionAt(double t) {
    double clamped = std::max(0.0, std::isfinite(t) ? t : 0.0);
    selT0 = clamped;
    selT1 = clamped;
    selF0 = -1.0;
    selF1 = -1.0;
    playheadFallback = clamped;
    if (project) {
        auto& vi = ViewInfo::Get(*project);
        vi.selectedRegion.setTimes(clamped, clamped);
        vi.selectedRegion.setFrequencies(-1.0, -1.0);
    }
    ++transportGeneration;
}

void EngineState::syncSelectionFromViewInfo() {
    if (!project) return;
    syncMasterGain();
    const auto& vi = ViewInfo::Get(*project);
    double t0 = std::max(0.0, vi.selectedRegion.t0());
    double t1 = std::max(t0, vi.selectedRegion.t1());
    selT0 = t0;
    selT1 = t1;
    selF0 = vi.selectedRegion.f0();
    selF1 = vi.selectedRegion.f1();
    double trackEnd = studioEndTime(TrackList::Get(*project));
    if (playheadFallback > trackEnd && trackEnd > 0.0 && selT1 <= selT0) {
        playheadFallback = t0;
    }
    ++transportGeneration;
}

// ============================================================================
// EngineBasicUI Implementation
// ============================================================================

namespace {
class HeadlessProgressDialog final : public BasicUI::ProgressDialog {
public:
    BasicUI::ProgressResult Poll(unsigned long long, unsigned long long, const TranslatableString&) override {
        return BasicUI::ProgressResult::Success;
    }
    bool Cancelled() const override { return false; }
    void SetMessage(const TranslatableString&) override {}
    void SetDialogTitle(const TranslatableString&) override {}
    void Reinit() override {}
};

class HeadlessGenericProgress final : public BasicUI::GenericProgressDialog {
public:
    BasicUI::ProgressResult Pulse() override { return BasicUI::ProgressResult::Success; }
};
} // namespace

void EngineBasicUI::DoCallAfter(const BasicUI::Action& action) {
    std::lock_guard<std::mutex> lock(m_actionMutex);
    m_pendingActions.push_back(action);
}

void EngineBasicUI::DoYield() {
    drainDeferredActions();
}

void EngineBasicUI::drainDeferredActions() {
    std::deque<BasicUI::Action> batch;
    {
        std::lock_guard<std::mutex> lock(m_actionMutex);
        batch.swap(m_pendingActions);
    }
    for (auto& act : batch) {
        if (act) act();
    }
}

void EngineBasicUI::DoShowErrorDialog(const BasicUI::WindowPlacement&, const TranslatableString& dlogTitle,
                                      const TranslatableString& message, const ManualPageID&,
                                      const BasicUI::ErrorDialogOptions&) {
    std::string combined = dlogTitle.translated().toStdString();
    std::string msg = message.translated().toStdString();
    if (!combined.empty() && !msg.empty()) combined += ": ";
    combined += msg;
    EngineState::get().setError(combined);
}

BasicUI::MessageBoxResult EngineBasicUI::DoMessageBox(const TranslatableString& message, BasicUI::MessageBoxOptions options) {
    std::string text = message.translated().toStdString();
    if (!text.empty()) {
        appendEffectMessage(text);
    }
    if (options.buttonStyle == BasicUI::Button::YesNo) {
        return options.yesOrOkDefaultButton ? BasicUI::MessageBoxResult::Yes : BasicUI::MessageBoxResult::No;
    }
    return BasicUI::MessageBoxResult::Ok;
}

std::unique_ptr<BasicUI::ProgressDialog> EngineBasicUI::DoMakeProgress(
    const TranslatableString&, const TranslatableString&, unsigned, const TranslatableString&) {
    return std::make_unique<HeadlessProgressDialog>();
}

std::unique_ptr<BasicUI::GenericProgressDialog> EngineBasicUI::DoMakeGenericProgress(
    const BasicUI::WindowPlacement&, const TranslatableString&, const TranslatableString&, int) {
    return std::make_unique<HeadlessGenericProgress>();
}

int EngineBasicUI::DoMultiDialog(const TranslatableString&, const TranslatableString&, const TranslatableStrings&,
                                 const ManualPageID&, const TranslatableString&, bool) {
    return 0;
}

bool EngineBasicUI::DoOpenInDefaultBrowser(const wxString&) { return false; }
std::unique_ptr<BasicUI::WindowPlacement> EngineBasicUI::DoFindFocus() { return std::make_unique<BasicUI::WindowPlacement>(); }
void EngineBasicUI::DoSetFocus(const BasicUI::WindowPlacement&) {}
bool EngineBasicUI::IsUiThread() const { return std::this_thread::get_id() == g_mainThreadId; }

// ============================================================================
// EngineSettings Implementation (JSON file persisted in ~/Library/Application Support/AudacityStudio)
// ============================================================================

EngineSettings::EngineSettings(const std::string& filePath) : m_filePath(filePath) {
    loadFromDisk();
}

EngineSettings::~EngineSettings() {
    Flush();
}

void EngineSettings::loadFromDisk() {
    std::ifstream in(m_filePath);
    if (!in.is_open()) return;
    std::stringstream ss;
    ss << in.rdbuf();
    importJson(ss.str());
}

std::string EngineSettings::fullKey(const wxString& key) const {
    std::string k = wxToUtf8(key);
    if (!k.empty() && k[0] == '/') return k;
    std::string prefix;
    for (const auto& g : m_groupStack) {
        if (!g.empty()) {
            if (g[0] != '/') prefix += "/";
            prefix += g;
        }
    }
    if (prefix.empty() || prefix.back() != '/') prefix += "/";
    return prefix + k;
}

wxString EngineSettings::GetGroup() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    std::string prefix;
    for (const auto& g : m_groupStack) {
        if (!g.empty()) {
            if (g[0] != '/') prefix += "/";
            prefix += g;
        }
    }
    return utf8ToWx(prefix);
}

wxArrayString EngineSettings::GetChildGroups() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    wxArrayString result;
    std::string base;
    for (const auto& g : m_groupStack) {
        if (!g.empty()) {
            if (g[0] != '/') base += "/";
            base += g;
        }
    }
    if (base.empty() || base.back() != '/') base += "/";
    std::set<std::string> seen;
    for (const auto& [k, _] : m_entries) {
        if (k.rfind(base, 0) == 0) {
            auto rest = k.substr(base.size());
            auto slash = rest.find('/');
            if (slash != std::string::npos) {
                auto sub = rest.substr(0, slash);
                if (seen.insert(sub).second) result.Add(utf8ToWx(sub));
            }
        }
    }
    return result;
}

wxArrayString EngineSettings::GetChildKeys() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    wxArrayString result;
    std::string base;
    for (const auto& g : m_groupStack) {
        if (!g.empty()) {
            if (g[0] != '/') base += "/";
            base += g;
        }
    }
    if (base.empty() || base.back() != '/') base += "/";
    for (const auto& [k, _] : m_entries) {
        if (k.rfind(base, 0) == 0) {
            auto rest = k.substr(base.size());
            if (rest.find('/') == std::string::npos) {
                result.Add(utf8ToWx(rest));
            }
        }
    }
    return result;
}

bool EngineSettings::HasEntry(const wxString& key) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    return m_entries.count(fullKey(key)) > 0;
}

bool EngineSettings::HasGroup(const wxString& key) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    std::string prefix = fullKey(key);
    if (!prefix.empty() && prefix.back() != '/') prefix += "/";
    for (const auto& [k, _] : m_entries) {
        if (k.rfind(prefix, 0) == 0) return true;
    }
    return false;
}

bool EngineSettings::Remove(const wxString& key) {
    std::lock_guard<std::mutex> lock(m_mutex);
    std::string fk = fullKey(key);
    bool removed = m_entries.erase(fk) > 0;
    std::string prefix = fk + "/";
    for (auto it = m_entries.begin(); it != m_entries.end(); ) {
        if (it->first.rfind(prefix, 0) == 0) {
            it = m_entries.erase(it);
            removed = true;
        } else {
            ++it;
        }
    }
    return removed;
}

void EngineSettings::Clear() {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries.clear();
}

bool EngineSettings::Read(const wxString& key, bool* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    *value = (it->second == "1" || it->second == "true" || it->second == "True");
    return true;
}

bool EngineSettings::Read(const wxString& key, int* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    try { *value = std::stoi(it->second); return true; } catch (...) { return false; }
}

bool EngineSettings::Read(const wxString& key, long* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    try { *value = std::stol(it->second); return true; } catch (...) { return false; }
}

bool EngineSettings::Read(const wxString& key, long long* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    try { *value = std::stoll(it->second); return true; } catch (...) { return false; }
}

bool EngineSettings::Read(const wxString& key, double* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    double result{};
    std::istringstream input(it->second);
    input.imbue(std::locale::classic());
    if (!(input >> result) || !input.eof() || !std::isfinite(result)) return false;
    *value = result;
    return true;
}

bool EngineSettings::Read(const wxString& key, wxString* value) const {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(fullKey(key));
    if (it == m_entries.end()) return false;
    *value = utf8ToWx(it->second);
    return true;
}

bool EngineSettings::Write(const wxString& key, bool value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = value ? "1" : "0";
    return true;
}
bool EngineSettings::Write(const wxString& key, int value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = std::to_string(value);
    return true;
}
bool EngineSettings::Write(const wxString& key, long value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = std::to_string(value);
    return true;
}
bool EngineSettings::Write(const wxString& key, long long value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = std::to_string(value);
    return true;
}
static std::string preferenceNumber(double value) {
    char text[64];
    auto [end, error] = std::to_chars(text, text + sizeof(text), value);
    return std::string(text, end);
}

bool EngineSettings::Write(const wxString& key, double value) {
    if (!std::isfinite(value)) return false;
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = preferenceNumber(value);
    return true;
}
bool EngineSettings::Write(const wxString& key, const wxString& value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_entries[fullKey(key)] = wxToUtf8(value);
    return true;
}

void EngineSettings::DoBeginGroup(const wxString& prefix) {
    std::lock_guard<std::mutex> lock(m_mutex);
    m_groupStack.push_back(wxToUtf8(prefix));
}

void EngineSettings::DoEndGroup() noexcept {
    std::lock_guard<std::mutex> lock(m_mutex);
    if (!m_groupStack.empty()) m_groupStack.pop_back();
}

static std::string serializePreferences(const std::map<std::string, std::string>& entries) {
    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();
    for (const auto& [k, v] : entries) {
        doc.AddMember(jsonStr(k, alloc), jsonStr(v, alloc), alloc);
    }
    rapidjson::StringBuffer sb;
    rapidjson::Writer<rapidjson::StringBuffer> w(sb);
    doc.Accept(w);
    return std::string(sb.GetString(), sb.GetSize());
}

std::string EngineSettings::exportAllJson() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    return serializePreferences(m_entries);
}

bool EngineSettings::importJson(const std::string& json, bool persist) {
    if (json.empty()) return false;
    rapidjson::Document doc;
    doc.Parse<rapidjson::kParseValidateEncodingFlag | rapidjson::kParseFullPrecisionFlag>(json.c_str());
    if (doc.HasParseError() || !doc.IsObject()) return false;
    return applyEntries(doc, persist);
}

bool EngineSettings::applyEntries(const rapidjson::Value& doc, bool persist) {
    std::lock_guard<std::mutex> lock(m_mutex);
    auto next = m_entries;
    for (auto it = doc.MemberBegin(); it != doc.MemberEnd(); ++it) {
        const std::string key(it->name.GetString());
        const auto& value = it->value;
        if (key.empty() || key.size() != it->name.GetStringLength()) return false;
        if (value.IsString() && std::strlen(value.GetString()) == value.GetStringLength())
            next[key] = value.GetString();
        else if (value.IsBool()) next[key] = value.GetBool() ? "1" : "0";
        else if (value.IsInt64()) next[key] = std::to_string(value.GetInt64());
        else if (value.IsUint64()) next[key] = std::to_string(value.GetUint64());
        else if (value.IsDouble() && std::isfinite(value.GetDouble()))
            next[key] = preferenceNumber(value.GetDouble());
        else return false;
    }
    if (persist && !saveEntries(next)) return false;
    m_entries.swap(next);
    return true;
}

bool EngineSettings::saveEntries(const std::map<std::string, std::string>& entries) const {
    if (m_filePath.empty()) return true;
    const auto json = serializePreferences(entries);
    QSaveFile out(QString::fromStdString(m_filePath));
    const auto size = static_cast<qint64>(json.size());
    return out.open(QIODevice::WriteOnly) && out.write(json.data(), size) == size && out.commit();
}

bool EngineSettings::Flush() noexcept {
    try {
        std::lock_guard<std::mutex> lock(m_mutex);
        return saveEntries(m_entries);
    } catch (...) {
        return false;
    }
}

// ============================================================================
// Project Helpers
// ============================================================================

static bool sameFile(const std::string& first, const std::string& second) {
    if (first.empty() || second.empty()) return false;
    std::error_code error;
    return std::filesystem::equivalent(std::filesystem::u8path(first),
                                       std::filesystem::u8path(second), error);
}

std::string uniqueExportPath(std::set<std::string>& usedLowerNames, const std::string& rawStem,
                                    const std::string& dir, const std::string& ext) {
    auto safe = QString::fromStdString(rawStem).normalized(QString::NormalizationForm_C);
    safe.replace(QRegularExpression(R"([\\/:<>"|?*\p{Cc}])"), "_");
    safe.remove(QRegularExpression(R"(^[.\s]+|[.\s]+$)"));
    // A label may be an entire transcript line. Reserve space for the
    // extension and collision suffix, and never split a composed character.
    const auto maxBytes = 255 - static_cast<qsizetype>(ext.size()) - 1;
    const auto encoded = safe.toUtf8();
    for (int index = 1;; ++index) {
        const QString suffix = index == 1 ? QString{} : "_" + QString::number(index);
        const auto budget = maxBytes - suffix.size();
        auto stem = safe;
        if (encoded.size() > budget) {
            QTextBoundaryFinder boundaries(QTextBoundaryFinder::Grapheme, safe);
            qsizetype keep = 0;
            for (auto end = boundaries.toNextBoundary(); end > 0 && end <= budget; end = boundaries.toNextBoundary()) {
                if (safe.left(end).toUtf8().size() > budget) break;
                keep = end;
            }
            stem.truncate(keep);
            stem.remove(QRegularExpression(R"([.\s]+$)"));
        }
        if (stem.isEmpty()) stem = "Export";
        const auto candidate = stem + suffix;
        const auto path = dir + "/" + candidate.toStdString() + "." + ext;
        const QFileInfo info(QString::fromStdString(path));
        if (!info.exists() && !info.isSymLink() && usedLowerNames.insert(candidate.toCaseFolded().toStdString()).second)
            return path;
    }
}

static bool validExportDestination(const char* path) {
    auto& st = EngineState::get();
    const auto& active = st.currentProjectPath;
    for (const auto& doc : st.documents) {
        if (!doc.path.empty() && (sameFile(doc.path, path) || sameFile(doc.path + "-wal", path)
                || sameFile(doc.path + "-shm", path) || sameFile(doc.path + "-journal", path))) {
            st.setError("Choose a destination outside the open project databases.");
            return false;
        }
    }
    QFileInfo file(QString::fromUtf8(path));
    if (file.fileName().isEmpty() || file.isSymLink() || (file.exists() && !file.isFile())
        || sameFile(active, path) || (!active.empty() && (sameFile(active + "-wal", path)
        || sameFile(active + "-shm", path) || sameFile(active + "-journal", path)))) {
        EngineState::get().setError("Choose a regular output file outside the active project database.");
        return false;
    }
    return true;
}

// A render may take minutes. The save panel confirmed replacing the file as
// it was then, not an edit, replacement or deletion made while rendering.
static auto exportRevision(const QFileInfo& file) {
#ifdef __APPLE__
    struct stat info{};
    const bool exists = lstat(QFile::encodeName(file.filePath()).constData(), &info) == 0;
    return std::make_tuple(exists, info.st_dev, info.st_ino, info.st_size,
                           info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec,
                           info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec);
#else
    return std::make_tuple(file.exists(), file.isSymLink(), file.size(),
                           file.lastModified(), file.metadataChangeTime(), file.birthTime());
#endif
}

// Render beside the destination, preserving the extension used by codecs.
// Only replace the original after the writer has finished and closed the file.
template<typename Write>
static bool writeExport(const char* path, Write write) {
    if (!validExportDestination(path)) return false;
    const QFileInfo destination(QString::fromUtf8(path));
    const bool replacing = destination.exists();
    const auto original = exportRevision(destination);
    QTemporaryDir staging(destination.absolutePath() + "/.audacity-export-XXXXXX");
    if (!staging.isValid()) {
        EngineState::get().setError("Cannot create temporary export file: " + staging.errorString().toStdString());
        return false;
    }
    const auto staged = staging.filePath(destination.fileName()).toStdString();
    try {
        if (!write(utf8ToWx(staged))) return false;
    } catch (const ExportException& e) {
        EngineState::get().setError(wxToUtf8(e.What()));
        return false;
    } catch (const ExportErrorException& e) {
        EngineState::get().setError(e.GetMessage().translated().toStdString());
        return false;
    } catch (const ExportDiskFullError&) {
        EngineState::get().setError("Not enough disk space to export audio");
        return false;
    }
    if (exportRevision(QFileInfo(destination.filePath())) != original) {
        EngineState::get().setError("The destination changed during export. Choose a new name and try again.");
        return false;
    }
    if (!replacing) {
        // QFile::rename refuses to overwrite a file that just appeared.
        QFile rendered(QString::fromStdString(staged));
        if (rendered.rename(destination.filePath())) return true;
        EngineState::get().setError("Could not install exported file: " + rendered.errorString().toStdString());
        return false;
    }
    if (std::rename(staged.c_str(), path) != 0) {
        EngineState::get().setError("Could not install exported file: " + std::string(std::strerror(errno)));
        return false;
    }
    return true;
}

void EngineState::clearClipboard() {
    clipboardTracks.clear();
    if (clipboardProject) {
        ProjectFileIO::Get(*clipboardProject).CloseProject();
        clipboardProject.reset();
    }
}

void EngineState::detachClipboard() {
    if (clipboardProject || clipboardTracks.empty()) return;
    // Plain track clones retain references to SQLite blocks in their source
    // project. Copy once into a separate temporary DB before closing it,
    // avoiding writes to any unrelated project the user opens next.
    auto storage = AudacityProject::Create();
    auto& io = ProjectFileIO::Get(*storage);
    auto cleanup = finally([&] { if (storage) io.CloseProject(); });
    if (!io.OpenProject()) throw std::runtime_error("Could not preserve audio clipboard");
    auto& factory = WaveTrackFactory::Get(*storage);
    std::vector<Track::Holder> detached;
    for (const auto& holder : clipboardTracks) {
        const auto& source = static_cast<const WaveTrack&>(*holder);
        auto copy = factory.Create(source.NChannels(), source.GetSampleFormat(), source.GetRate());
        copy->SetName(source.GetName());
        if (const auto& tempo = GetProjectTempo(source)) DoProjectTempoChange(*copy, *tempo);
        for (const auto& clip : source.Intervals())
            copy->InsertInterval(WaveClip::NewSharedFrom(*clip, factory.GetSampleBlockFactory(), true, false), false);
        detached.push_back(std::move(copy));
    }
    clipboardTracks = std::move(detached);
    clipboardProject = std::move(storage);
}

void closeProject(EngineState& state) {
    if (!state.project) return;
    state.clipReader.reset();
    auto& project = *state.project;
    auto& io = ProjectFileIO::Get(project);
    auto& saved = savedTracks(project);
    if (saved) {
        for (auto* track : saved->Any<WaveTrack>()) WaveTrackUtilities::CloseLock(*track);
        io.Compact({saved.get()});
        // A cancelled compaction can leave an autosave that references
        // blocks about to be discarded even when the project looks clean.
        if (!io.WasCompacted()) io.AutoSaveDelete();
    }
    // SetBypass must run after compaction and before releasing any blocks.
    io.SetBypass();
    UndoManager::Get(project).ClearStates();
    TrackList::Get(project).Clear();
    saved.reset();
    io.CloseProject();
    state.project.reset();
    state.projectLock.reset();
}

void EngineState::exchangeDocument(Document& doc) {
    using std::swap;
    swap(documentId, doc.id);
    swap(project, doc.project);
    swap(projectLock, doc.lock);
    swap(currentProjectPath, doc.path);
    swap(nextColorIndex, doc.nextColor);
    swap(selT0, doc.t0);
    swap(selT1, doc.t1);
    swap(selF0, doc.f0);
    swap(selF1, doc.f1);
    swap(playbackSpeed, doc.speed);
    swap(loopEnabled, doc.loop);
    swap(loopStart, doc.start);
    swap(loopEnd, doc.end);
    swap(playheadFallback, doc.cursor);
}

void EngineState::prepareDocumentChange() {
    stopStreamAndReset(*this);
    detachClipboard();
    clipReader.reset();
    if (project && UndoManager::Get(*project).UnsavedChanges()) {
        resetRecoveryTimer(true);
        flushPendingRecovery();
    }
}

static void activateProject(EngineState& state, std::shared_ptr<AudacityProject>& candidate,
                     const std::string& path, bool keep = false) {
    if (keep) {
        state.prepareDocumentChange();
        state.documents.emplace_back();
        state.exchangeDocument(state.documents.back());
        state.documentId = ++state.lastDocumentId;
    } else {
        stopStreamAndReset(state);
        state.detachClipboard();
        closeProject(state);
    }
    state.project = std::move(candidate);

    // Attach our real-time meters to the project
    if (state.playbackMeter) {
        ProjectAudioIO::Get(*state.project).SetPlaybackMeter(state.playbackMeter);
    }
    if (state.captureMeter) {
        ProjectAudioIO::Get(*state.project).SetCaptureMeter(state.captureMeter);
    }

    state.currentProjectPath = path;
    state.syncMasterGain();
    state.nextColorIndex = static_cast<int>(TrackList::Get(*state.project).Size() % 10);
    state.selT0 = 0.0;
    state.selT1 = 0.0;
    state.selF0 = -1.0;
    state.selF1 = -1.0;
    state.loopEnabled = false;
    state.loopStart = 0.0;
    state.loopEnd = 0.0;
    state.playbackSpeed = 1.0;
    state.playheadFallback = 0.0;
    ProjectAudioIO::Get(*state.project).SetPlaySpeed(1.0);
    auto& vi = ViewInfo::Get(*state.project);
    vi.selectedRegion.setTimes(0.0, 0.0);
    vi.selectedRegion.setFrequencies(-1.0, -1.0);
    vi.playRegion.SetTimes(0.0, 0.0);
    vi.playRegion.SetActive(false);
    ++state.transportGeneration;
}

void ensureProjectOpen(EngineState& state, double sampleRate, bool keep) {
    auto candidate = AudacityProject::Create();
    auto& io = ProjectFileIO::Get(*candidate);
    auto cleanup = finally([&] { if (candidate) io.CloseProject(); });
    ProjectRate::Get(*candidate).SetRate(sampleRate > 0 ? sampleRate : 44100.0);
    if (!io.OpenProject()) throw std::runtime_error("Could not create project database");
    initializeTrackTempo(*candidate);
    ProjectHistory::Get(*candidate).InitialState();
    activateProject(state, candidate, {}, keep);
}

// ============================================================================
// Headless Import/Export Delegates
// ============================================================================

namespace {
class HeadlessImportProgress final : public ImportProgressListener {
public:
    bool OnImportFileOpened(ImportFileHandle& handle) override {
        if (handle.GetStreamCount() > 0) {
            handle.SetStreamUsage(0, true);
        }
        return true;
    }
    void OnImportProgress(double) override {}
    void OnImportResult(ImportResult r) override { lastResult = r; }
    ImportResult lastResult = ImportResult::Success;
};

class HeadlessExportDelegate final : public ExportProcessorDelegate {
public:
    bool IsCancelled() const override { return false; }
    bool IsStopped() const override { return false; }
    void SetStatusString(const TranslatableString&) override {}
    void OnProgress(double) override {}
};

// Suppress noisy wxLog stderr spam in GUI app
class SilentWxLog final : public wxLog {
protected:
    void DoLogTextAtLevel(wxLogLevel, const wxString&) override {}
};
} // namespace

} // namespace au_studio

// ============================================================================
// C API Implementation — Lifecycle, Devices, Project, Import/Export, History, Prefs
// ============================================================================

using namespace au_studio;

// Public definitions inherit C linkage from audacity_engine.h.
// Keep file-local helpers with C++ return types outside that linkage.
int au_engine_abi_version(void) {
    return 1;
}

const char* au_engine_last_error(void) {
    return EngineState::get().lastError.c_str();
}

void au_engine_free_string(char* str) {
    std::free(str);
}

bool au_engine_init(const char* resources_dir) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (st.initialized) return true;

    g_mainThreadId = std::this_thread::get_id();

    try {
        installStudioInserts();
        installStudioRouting();
        // Initialize wxBase
        wxInitialize();
        wxLog::SetActiveTarget(new SilentWxLog());

        // Initialize QtCore (NON-GUI! Zero conflict with NSApplication/SwiftUI)
        if (!QCoreApplication::instance()) {
            st.qtApp = std::make_unique<QCoreApplication>(st.qtArgc, st.qtArgv);
        }

        // Set up data & resource directories
        QString appSupport = qEnvironmentVariable("STUDIO_JOB_DATA");
        if (appSupport.isEmpty()) appSupport = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
        if (appSupport.isEmpty()) {
#ifdef __APPLE__
            appSupport = QDir::homePath() + "/Library/Application Support/AudacityStudio";
#else
            appSupport = QDir::homePath() + "/.audacity-studio";
#endif
        }
        else appSupport += "/AudacityStudio";
        QDir().mkpath(appSupport);
        QDir().mkpath(appSupport + "/SessionData");
        st.dataDir = appSupport.toStdString();

        if (resources_dir && resources_dir[0]) {
            st.resourcesDir = resources_dir;
        }

        // Configure AU3 search paths so Nyquist finds nyquist-runtime & nyquist-plug-ins
        FilePaths searchPaths;
        if (!st.resourcesDir.empty()) {
            searchPaths.push_back(utf8ToWx(st.resourcesDir));
            searchPaths.push_back(utf8ToWx(st.resourcesDir + "/nyquist-runtime"));
            searchPaths.push_back(utf8ToWx(st.resourcesDir + "/nyquist-plug-ins"));
            // Also point XLISPPATH for libnyquist
            if (!qEnvironmentVariableIsSet("XLISPPATH"))
                qputenv("XLISPPATH", QByteArray::fromStdString(st.resourcesDir + "/nyquist-runtime"));
        }
        searchPaths.push_back(utf8ToWx(st.dataDir));
        FileNames::SetAudacityPathList(searchPaths);

        // Initialize preferences
        auto settings = std::make_unique<EngineSettings>(st.dataDir + "/preferences.json");
        st.settingsRaw = settings.get();
        InitPreferences(std::move(settings));

        // Configure temp session directory for SQLite project DB
        gPrefs->Write(wxT("/Directories/TempDir"), utf8ToWx(st.dataDir + "/SessionData"));
        gPrefs->Flush();

        // Install headless BasicUI services
        st.basicUI = std::make_unique<EngineBasicUI>();
        BasicUI::Install(st.basicUI.get());

        // Initialize SQLite for .aup3/.aup4 projects
        if (!ProjectFileIO::InitializeSQL()) {
            st.setError("Failed to initialize AU3 SQLite sample storage");
            return false;
        }

        // Initialize FFmpeg dynamic loader (picks up Homebrew ffmpeg automatically if present!)
        FFmpegStartup();

        // Register & initialize AU3 ModuleManager, Importer, Exporter (WAV/AIFF/FLAC/MP3/OGG/Opus/MP2/WavPack/FFmpeg)
        ModuleManager::Get().Initialize();
        RegisterImportPlugins();
        RegisterExportPlugins();
        Importer::Get().Initialize();
        ExportPluginRegistry::Get().Initialize();

        // Initialize PortAudio / CoreAudio engine + real-time meters
        st.playbackMeter = std::make_shared<EngineMeterSender>();
        st.captureMeter = std::make_shared<EngineMeterSender>();
        AudioIO::Init();
        // Register ALL Built-in Effects + scan AudioUnit, VST3 & Nyquist plugins
        initializePluginProviders(st);
        registerAllBuiltinAndExternalEffects(st);

        // Open default empty 48 kHz project ready for Multitrack/Waveform editing
        ensureProjectOpen(st, 48000.0);

        st.initialized = true;
        st.lastError.clear();
        return true;
    } catch (const std::exception& e) {
        st.setError(std::string("au_engine_init failed: ") + e.what());
        return false;
    } catch (...) {
        st.setError("au_engine_init failed with unknown exception");
        return false;
    }
}

void au_engine_shutdown(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.initialized) return;

        finishRecordingAndStop(st);
        st.clearClipboard();
        closeProject(st);
        while (!st.documents.empty()) {
            st.exchangeDocument(st.documents.back());
            st.documents.pop_back();
            closeProject(st);
        }
        st.effects.clear();
        st.effectOrder.clear();
        st.noiseReductionEffect.reset();

        AudioIO::Deinit();
        shutdownPluginProviders();
        BasicUI::Install(nullptr);
        st.basicUI.reset();
        st.qtApp.reset();
        st.initialized = false;
    } AU_CATCH_ALL_VOID()
}

void au_engine_pump_events(void) {
    try {
        auto& st = EngineState::get();
        if (!st.initialized) return;
        if (st.basicUI) st.basicUI->drainDeferredActions();
        if (QCoreApplication::instance()) {
            QCoreApplication::processEvents();
        }
        std::unique_lock<std::recursive_mutex> lock(st.apiMutex, std::try_to_lock);
        if (lock.owns_lock()) st.flushPendingRecovery();
    } AU_CATCH_ALL_VOID()
}

// ============================================================================
// Audio Hardware & Devices
// ============================================================================

char* au_devices_list_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();

        rapidjson::Value outputs(rapidjson::kArrayType);
        rapidjson::Value inputs(rapidjson::kArrayType);
        rapidjson::Value hosts(rapidjson::kArrayType);
        std::set<std::string> hostSet;

        auto* dm = DeviceManager::Instance();
        if (dm) {
            for (const auto& m : dm->GetOutputDeviceMaps()) {
                rapidjson::Value obj(rapidjson::kObjectType);
                std::string h = wxToUtf8(m.hostString);
                hostSet.insert(h);
                obj.AddMember("index", m.deviceIndex, alloc);
                obj.AddMember("name", jsonStr(wxToUtf8(m.deviceString), alloc), alloc);
                obj.AddMember("host", jsonStr(h, alloc), alloc);
                obj.AddMember("channels", m.numChannels, alloc);
                outputs.PushBack(obj, alloc);
            }
            for (const auto& m : dm->GetInputDeviceMaps()) {
                rapidjson::Value obj(rapidjson::kObjectType);
                std::string h = wxToUtf8(m.hostString);
                hostSet.insert(h);
                obj.AddMember("index", m.deviceIndex, alloc);
                obj.AddMember("name", jsonStr(wxToUtf8(m.deviceString), alloc), alloc);
                obj.AddMember("host", jsonStr(h, alloc), alloc);
                obj.AddMember("channels", m.numChannels, alloc);
                inputs.PushBack(obj, alloc);
            }
        }
        for (const auto& h : hostSet) {
            hosts.PushBack(jsonStr(h, alloc), alloc);
        }

        doc.AddMember("hosts", hosts, alloc);
        doc.AddMember("outputs", outputs, alloc);
        doc.AddMember("inputs", inputs, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{\"hosts\":[],\"outputs\":[],\"inputs\":[]}"))
}

char* au_devices_get_config_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        wxString host = wxT("Core Audio"), playDev, recDev;
        double latencyMs = 100.0;
        double latencyCorr = -130.0;
        bool automatic = true;
        int recChannels = 2;
        if (gPrefs) {
            gPrefs->Read(wxT("/AudioIO/Host"), &host);
            gPrefs->Read(wxT("/AudioIO/PlaybackDevice"), &playDev);
            gPrefs->Read(wxT("/AudioIO/RecordingDevice"), &recDev);
            gPrefs->Read(wxT("/AudioIO/LatencyDuration"), &latencyMs);
            if (!gPrefs->Read(wxT("/AudioIO/LatencyCompensation"), &latencyCorr))
                gPrefs->Read(wxT("/AudioIO/LatencyCorrection"), &latencyCorr); // older Studio builds
            gPrefs->Read(wxT("/AudioIO/AutomaticLatencyCompensation"), &automatic);
            gPrefs->Read(wxT("/AudioIO/RecordChannels"), &recChannels);
        }
        doc.AddMember("host", jsonStr(wxToUtf8(host), alloc), alloc);
        doc.AddMember("playbackDevice", jsonStr(wxToUtf8(playDev), alloc), alloc);
        doc.AddMember("recordingDevice", jsonStr(wxToUtf8(recDev), alloc), alloc);
        doc.AddMember("latencyMs", std::clamp(latencyMs, 10.0, 500.0), alloc);
        doc.AddMember("latencyCorrectionMs", std::clamp(latencyCorr, -500.0, 500.0), alloc);
        doc.AddMember("automaticLatencyCompensation", automatic, alloc);
        doc.AddMember("recordChannels", std::clamp(recChannels, 1, 2), alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

static bool canChangeDevices(EngineState& st) {
    auto* aio = AudioIO::Get();
    if (aio && (aio->IsBusy() || aio->IsMonitoring() || aio->IsStreamActive())) {
        st.setError("Stop playback, recording or input monitoring before changing audio devices.");
        return false;
    }
    return true;
}

bool au_devices_set_config_json(const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!json || !st.settingsRaw || !canChangeDevices(st)) return false;

        rapidjson::Document doc;
        doc.Parse<rapidjson::kParseValidateEncodingFlag>(json);
        rapidjson::Document prefs(rapidjson::kObjectType);
        const auto accept = [&](const char* field, const char* key, auto check) {
            if (!doc.HasMember(field)) return true;
            auto& value = doc[field];
            if (!check(value)) return false;
            prefs.AddMember(rapidjson::StringRef(key), value, prefs.GetAllocator());
            return true;
        };
        const auto text = [](const auto& v) { return v.IsString(); };
        const auto flag = [](const auto& v) { return v.IsBool(); };
        const auto range = [](double lo, double hi) {
            return [=](const auto& v) { return v.IsNumber() && v.GetDouble() >= lo && v.GetDouble() <= hi; };
        };
        if (doc.HasParseError() || !doc.IsObject()
            || !accept("host", "/AudioIO/Host", text)
            || !accept("playbackDevice", "/AudioIO/PlaybackDevice", text)
            || !accept("recordingDevice", "/AudioIO/RecordingDevice", text)
            || !accept("latencyMs", "/AudioIO/LatencyDuration", range(10, 500))
            || !accept("latencyCorrectionMs", "/AudioIO/LatencyCompensation", range(-500, 500))
            || !accept("automaticLatencyCompensation", "/AudioIO/AutomaticLatencyCompensation", flag)
            || !accept("recordChannels", "/AudioIO/RecordChannels", [](const auto& v) {
                return v.IsInt() && (v.GetInt() == 1 || v.GetInt() == 2);
            })
            || !accept("recordOverdub", "/Studio/RecordOverdub", flag)
            || !accept("recordNewTrack", "/Studio/RecordNewTrack", flag)
            || prefs.ObjectEmpty()) {
            st.setError("Invalid audio device configuration.");
            return false;
        }
        if (!st.settingsRaw->applyEntries(prefs, true)) {
            st.setError("Cannot save audio settings. Check the Application Support folder.");
            return false;
        }

        if (auto* aio = AudioIO::Get()) {
            aio->HandleDeviceChange();
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_devices_rescan(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!canChangeDevices(st)) return false;
        if (auto* dm = DeviceManager::Instance()) {
            dm->Rescan();
            if (auto* aio = AudioIO::Get()) aio->HandleDeviceChange();
            return true;
        }
        st.setError("Audio device manager unavailable.");
        return false;
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Project & State Snapshot
// ============================================================================

int64_t au_document_current() {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        return st.project ? st.documentId : 0;
    } AU_CATCH_ALL_RET(0)
}

int64_t au_document_new(double rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !validSampleRate(rate)) return 0;
        requireStoppedRecording(st);
        ensureProjectOpen(st, rate, true);
        au_loudness_reset();
        return st.documentId;
    } AU_CATCH_ALL_RET(0)
}

bool au_document_activate(int64_t document, bool discard) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto it = std::find_if(st.documents.begin(), st.documents.end(),
                               [=](const auto& doc) { return doc.id == document; });
        if (it == st.documents.end()) {
            st.setError("That document is no longer open.");
            return false;
        }
        st.prepareDocumentChange();
        if (discard) closeProject(st);
        st.exchangeDocument(*it);
        if (discard) st.documents.erase(it);
        st.syncMasterGain();
        ++st.transportGeneration;
        au_loudness_reset();
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_new(double sample_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        requireStoppedRecording(st);
        if (sample_rate != 0 && !validSampleRate(sample_rate)) {
            st.setError("Invalid project sample rate");
            return false;
        }
        ensureProjectOpen(st, sample_rate > 0 ? sample_rate : 48000.0);
        au_loudness_reset();
        return true;
    } AU_CATCH_ALL_RET(false)
}

static constexpr int unreadableAudioStorage = -2;

enum class ProjectAccess { Open, SaveAs };

static std::unique_ptr<QLockFile> reserveProject(EngineState& st, const char* path, ProjectAccess access) {
    for (const auto& doc : st.documents) {
        if (sameFile(doc.path, path)) {
            st.setError("That project is open in another tab.");
            return {};
        }
    }
    QFileInfo target(QString::fromUtf8(path));
    if (target.isSymLink() && target.exists()) target.setFile(target.canonicalFilePath());
    // Leave room for Qt's stale-lock cleanup suffix on long project names.
    // Keep the same convention in the desktop project exporter.
    auto base = target.fileName();
    if (base.toUtf8().size() > 230)
        base = QString::fromLatin1(QCryptographicHash::hash(base.toUtf8(), QCryptographicHash::Sha256).toHex());
    const auto name = target.absoluteDir().filePath("." + base + ".studio-lock");
    auto lock = std::make_unique<QLockFile>(name);
    // A recording session can legitimately last for hours. Let Qt use the
    // owner's process identity to recognize a lock left by a crashed editor.
    lock->setStaleLockTime(0);
    const auto busy = "This project is open in another editor. Close it there or use a different filename.";
    if (!lock->tryLock(0)) {
        st.setError(lock->error() == QLockFile::LockFailedError ? busy :
                    "Cannot reserve this project for editing. Check the folder permissions and available space.");
        return {};
    }
    if (access == ProjectAccess::SaveAs) {
        // A sync or move may leave the old project's SQLite files behind.
        // Moving a new database onto them can replay unrelated sample pages
        // on its first open, even though Save reports success. Check before
        // opening any writable connection or moving an existing destination.
        const auto file = target.absoluteFilePath();
        const QFileInfo wal(file + "-wal");
        if (QFileInfo::exists(file + "-journal") || wal.size() > 0
            || (!target.exists() && (wal.exists() || QFileInfo::exists(file + "-shm")))) {
            st.setError("This name has project recovery files. Save As with a new name and keep the recovery files intact.");
            return {};
        }
    }
    // Older editors don't create the Studio lock. Check for an active WAL
    // client before adopting an existing database or moving it aside. Use a
    // short-lived connection so the engine's checkpoint thread can still run.
    if (target.exists() && QFileInfo::exists(target.absoluteFilePath() + "-shm")) {
        sqlite3* db = nullptr;
        auto close = finally([&] { sqlite3_close(db); });
        auto rc = sqlite3_open_v2(target.absoluteFilePath().toUtf8().constData(), &db, SQLITE_OPEN_READWRITE, nullptr);
        if (rc == SQLITE_OK)
            rc = sqlite3_exec(db, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; ROLLBACK;", nullptr, nullptr, nullptr);
        if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) {
            st.setError(busy);
            return {};
        }
    }
    return lock;
}

// Opening a saved document while ignoring a pending autosave is destructive:
// project compaction can subsequently purge the autosave's sample blocks.
// Snapshot SQLite (including committed WAL pages) before AU3 can modify it.
static int projectVersions(const char* path, QTemporaryFile* copy, bool asCopy = false) {
    if (!path || !*path) return -1;
    sqlite3* source = nullptr;
    const auto rc = sqlite3_open_v2(path, &source, SQLITE_OPEN_READONLY, nullptr);
    auto closeSource = finally([&] { sqlite3_close(source); });
    if (rc != SQLITE_OK) return -1;
    sqlite3_stmt* stmt = nullptr;
    auto finalize = finally([&] { sqlite3_finalize(stmt); });
    if (sqlite3_prepare_v2(source, "SELECT EXISTS(SELECT 1 FROM autosave WHERE id=1),"
                           "EXISTS(SELECT 1 FROM project WHERE id=1)", -1, &stmt, nullptr) != SQLITE_OK
        || sqlite3_step(stmt) != SQLITE_ROW) return -1;
    if (copy) {
        // A block's declared sample count can be intact even when the pages
        // containing its audio are missing. Check the audio table on the same
        // read-only snapshot before AU3 can adopt or compact the project.
        // Skip this for the separate recovery-options query.
        sqlite3_stmt* check = nullptr;
        auto finish = finally([&] { sqlite3_finalize(check); });
        if (sqlite3_prepare_v2(source, "PRAGMA main.quick_check(sampleblocks)", -1, &check, nullptr)
            != SQLITE_OK) return -1;
        const auto status = sqlite3_step(check);
        if (status == SQLITE_CORRUPT) return unreadableAudioStorage;
        if (status != SQLITE_ROW) return -1;
        const auto* result = reinterpret_cast<const char*>(sqlite3_column_text(check, 0));
        if (!result || sqlite3_stricmp(result, "ok") != 0) return unreadableAudioStorage;
    }
    const bool autosaved = sqlite3_column_int(stmt, 0);
    const bool saved = sqlite3_column_int(stmt, 1);
    if (!autosaved && !asCopy) return 0;
    if (asCopy && !saved) return -1;
    const int versions = saved ? 2 : 1;
    if (!copy) return versions;
    if (!copy->open()) return -1;
    copy->close();
    sqlite3* dest = nullptr;
    auto closeDest = finally([&] { sqlite3_close(dest); });
    if (sqlite3_open_v2(copy->fileName().toUtf8().constData(), &dest, SQLITE_OPEN_READWRITE, nullptr)
        != SQLITE_OK) return -1;
    auto* backup = sqlite3_backup_init(dest, "main", source, "main");
    if (!backup) return -1;
    const auto result = sqlite3_backup_step(backup, -1);
    if (sqlite3_backup_finish(backup) != SQLITE_OK || result != SQLITE_DONE) return -1;
    return versions;
}

int au_project_recovery_options(const char* path) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (sameFile(st.currentProjectPath, path ? path : "")) return 0;
        return projectVersions(path, nullptr);
    } AU_CATCH_ALL_RET(-1)
}

bool au_project_open(const char* path) {
    return au_project_open_version(path, true);
}

static bool openVersion(const char* path, bool use_autosave, bool asCopy) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!path || !path[0]) return false;
    try {
        requireStoppedRecording(st);
        if (sameFile(st.currentProjectPath, path)) {
            st.setError("This project is already open");
            return false;
        }
        const QFileInfo info(QString::fromUtf8(path));
        if (!info.isFile() || info.size() <= 0) {
            st.setError("Project file is missing or empty: " + std::string(path));
            return false;
        }
        QTemporaryFile copy(QString::fromStdString(st.dataDir) + "/SessionData/Recovered-XXXXXX.aup4unsaved");
        for (const auto& doc : st.documents) {
            if (sameFile(doc.path, path)) {
                st.setError("That project is open in another tab.");
                return false;
            }
        }
        const int versions = projectVersions(path, &copy, asCopy);
        if (versions == unreadableAudioStorage) {
            st.setError("The project’s audio data is incomplete or damaged. Open an intact copy of the project.");
            return false;
        }
        if (versions < 0) {
            st.setError("Could not read or copy the project. Check the file, available disk space and whether it is open elsewhere.");
            return false;
        }
        if (versions == 1 && !use_autosave) {
            st.setError("This project has an autosave only.");
            return false;
        }
        const bool recovering = versions > 0;
        // Recovery opens a private copy. It never writes back to the source.
        auto reservation = recovering ? nullptr : reserveProject(st, path, ProjectAccess::Open);
        if (!recovering && !reservation) return false;
        const auto source = recovering ? copy.fileName().toStdString() : std::string(path);
        auto candidate = AudacityProject::Create();
        auto& io = ProjectFileIO::Get(*candidate);
        auto cleanup = finally([&] {
            if (candidate) {
                io.SetBypass();
                io.CloseProject();
            }
        });
        ProjectRate::Get(*candidate).SetRate(48000.0);
        auto conn = io.LoadProject(utf8ToWx(source), !recovering || !use_autosave);
        if (!conn || (io.IsTemporary() && !recovering)) {
            st.setError(conn ? "File does not contain a saved project" : io.GetLastError().translated().toStdString());
            return false;
        }
        auto& tracks = TrackList::Get(*candidate);
        // Sequence can detect and shorten a damaged channel during decoding.
        // Stop before stereo repair splits the track or before close can
        // compact the file around a partially recovered timeline.
        for (const auto* track : tracks) {
            if (const auto error = track->GetErrorOpening()) {
                st.setError(error->translated().toStdString() + " Open an intact copy of the project.");
                return false;
            }
        }
        for (auto* track : tracks) track->LinkConsistencyFix();
        initializeTrackTempo(*candidate);
        if (recovering) io.MarkTemporary();
        else savedTracks(*candidate) = tracks.Duplicate();
        for (auto* track : tracks.Any<WaveTrack>()) WaveTrackUtilities::Sanitize(*track);
        ProjectHistory::Get(*candidate).InitialState();
        conn->Commit();
        activateProject(st, candidate, recovering ? std::string{} : std::string(path));
        st.projectLock = std::move(reservation);
        au_loudness_reset();
        if (recovering) {
            // The live AU3 connection now owns the temporary database.
            copy.setAutoRemove(false);
            st.markDirty();
        }
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_open_version(const char* path, bool use_autosave) {
    return openVersion(path, use_autosave, false);
}

bool au_document_open_copy(const char* path) {
    return openVersion(path, false, true);
}

bool au_document_snapshot(const char* path, bool allAudio, int64_t reusable) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path || !*path) return false;
        requireStoppedRecording(st);
        if (QFileInfo::exists(QString::fromUtf8(path)) || !validExportDestination(path)) {
            st.setError("Choose a new filename for the copy.");
            return false;
        }
        auto reservation = reserveProject(st, path, ProjectAccess::SaveAs);
        if (!reservation) return false;
        auto& io = ProjectFileIO::Get(*st.project);
        bool ok;
        if (allAudio) ok = io.SaveCopy(utf8ToWx(path));
        else {
            if (reusable >= 0 && !st.findWaveTrack(reusable)) {
                st.setError("The selected intro track is no longer in the project.");
                return false;
            }
            auto settings = templateSettings(*st.project);
            auto setup = TrackList::Get(*st.project).Duplicate();
            for (auto* track : setup->Any<WaveTrack>()) {
                if (reusable >= 0 && track->GetId() == TrackId(reusable)) continue;
                track->SetStudioRender({});
                track->SetStudioTail(0);
                track->SetDuck({});
                if (!track->StudioRoute().empty()) {
                    auto route = QJsonDocument::fromJson(QByteArray::fromStdString(wxToUtf8(track->StudioRoute()))).object();
                    for (auto field : {"pan", "trim", "space"}) route.insert(field, QJsonArray{});
                    track->SetStudioRoute(utf8ToWx(QJsonDocument(route).toJson(QJsonDocument::Compact).toStdString()));
                }
                std::vector<std::shared_ptr<WaveClip>> clips;
                for (auto clip : track->Intervals()) clips.push_back(clip);
                for (auto& clip : clips) track->RemoveInterval(clip);
            }
            // Keep production markers. Transcript text belongs to the old episode.
            for (auto* lane : setup->Any<LabelTrack>())
                for (int i = lane->GetNumLabels(); i-- > 0; )
                    if (lane->GetLabel(i)->cue.kind == 3) lane->DeleteLabel(i);
            followCues(*setup);
            ok = io.SaveTemplate(utf8ToWx(path), *setup, *settings);
        }
        if (!ok) st.setError("Unable to store the document copy. Check available space.");
        return ok;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_save(void) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || st.currentProjectPath.empty()) {
        st.setError("No project file path set; use Save As");
        return false;
    }
    return au_project_save_as(st.currentProjectPath.c_str());
}

bool au_project_save_as(const char* path) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || !path || !path[0]) return false;
    try {
        if (!st.hasPendingRecording()) requireStoppedRecording(st);
        auto& project = *st.project;
        auto& io = ProjectFileIO::Get(project);
        const bool inPlace = st.currentProjectPath == path || sameFile(st.currentProjectPath, path);
        auto reservation = inPlace ? nullptr : reserveProject(st, path, ProjectAccess::SaveAs);
        if (!inPlace && !reservation) return false;
        const auto destination = inPlace ? io.GetFileName() : utf8ToWx(path);
        if (st.hasPendingRecording()) finishRecordingAndStop(st);
        auto& saved = savedTracks(project);
        auto current = TrackList::Get(project).Duplicate();
        SavedMasterEffectList::Get(project).UpdateCopy();
        std::optional<ProjectFileIO::BackupProject> backup;
        if (destination != io.GetFileName() && wxFileExists(destination)) {
            backup.emplace(io, destination);
            if (!backup->IsOk()) {
                st.setError("Could not back up the existing project before replacing it");
                return false;
            }
        }
        bool ok = false;
        // A second storage error can prevent moving a failed first save back
        // to its temporary path. Never restore over a live database, or delete
        // the prior project just because the destination is still open.
        auto protectBackup = finally([&] {
            if (backup && !ok && (io.GetFileName() == destination || !io.HasConnection())) {
                const auto safety = backup->Keep();
                st.setError("Save failed. Your previous project is preserved at " + wxToUtf8(safety) +
                            ". Try Save As with a new filename.");
            }
        });
        ok = io.SaveProject(destination, saved.get());
        if (ok) {
            if (backup) backup->Discard();
            if (reservation) st.projectLock = std::move(reservation);
            st.currentProjectPath = wxToUtf8(destination);
            saved = std::move(current);
            auto& history = ProjectHistory::Get(project);
            history.ModifyState(false);
            auto& undo = UndoManager::Get(project);
            undo.StateSaved();
            undo.StopConsolidating();
            history.SetDirty(false);
            st.resetRecoveryTimer();
        } else {
            auto reason = io.GetLastError().translated().toStdString();
            if (reason.empty()) reason = "Could not save this project.";
            // SQLite briefly appends -journal while attaching a new database.
            // The name might fit on its own, but fail with that suffix.
            if (!inPlace && QFileInfo(QString::fromUtf8(path)).fileName().toUtf8().size() > 247)
                reason += " Try a shorter project name to leave room for the database journal.";
            st.setError(reason);
        }
        return ok;
    } AU_CATCH_ALL_RET(false)
}

char* au_project_info_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        double rate = st.project ? ProjectRate::Get(*st.project).GetRate() : 48000.0;
        double bpm = st.project ? ProjectTimeSignature::Get(*st.project).GetTempo() : 120.0;
        int upper = st.project ? ProjectTimeSignature::Get(*st.project).GetUpperTimeSignature() : 4;
        int lower = st.project ? ProjectTimeSignature::Get(*st.project).GetLowerTimeSignature() : 4;
        double endTime = st.project ? studioEndTime(TrackList::Get(*st.project)) : 0.0;
        bool dirty = st.project ? ProjectHistory::Get(*st.project).GetDirty() : false;

        doc.AddMember("path", jsonStr(st.currentProjectPath, alloc), alloc);
        doc.AddMember("sampleRate", rate, alloc);
        doc.AddMember("tempo", bpm, alloc);
        doc.AddMember("timeSigUpper", upper, alloc);
        doc.AddMember("timeSigLower", lower, alloc);
        doc.AddMember("duration", endTime, alloc);
        doc.AddMember("dirty", dirty, alloc);
        doc.AddMember("masterGainDb", st.masterGainDb(), alloc);
        doc.AddMember("hasNoiseProfile", st.hasNoiseProfile, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_project_set_picture(const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || st.recordingTake || !json || std::strlen(json) > 8192) return false;
        if (st.picture() == json) return true;
        if (*json) {
            rapidjson::Document d;
            if (d.Parse<rapidjson::kParseValidateEncodingFlag>(json).HasParseError() || !d.IsObject())
                return false;
        }
        st.setPicture(json);
        st.pushUndo(*json ? "Changed Reference Picture" : "Removed Reference Picture", "Picture");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_set_rate(double sample_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !validSampleRate(sample_rate)) return false;
        if (ProjectRate::Get(*st.project).GetRate() == sample_rate) return true;
        stopStreamAndReset(st);
        ProjectRate::Get(*st.project).SetRate(sample_rate);
        st.pushUndo("Changed Project Sample Rate", "Sample Rate");
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_set_tempo(double bpm) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !std::isfinite(bpm) || bpm < 20.0 || bpm > 400.0) return false;
        if (ProjectTimeSignature::Get(*st.project).GetTempo() == bpm) return true;
        stopStreamAndReset(st);
        ProjectTimeSignature::Get(*st.project).SetTempo(bpm);
        for (Track* t : TrackList::Get(*st.project)) {
            DoProjectTempoChange(*t, bpm);
        }
        st.pushUndo("Changed Project Tempo", "Tempo");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_set_time_signature(int upper, int lower) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || upper <= 0 || lower <= 0) return false;
        auto& ts = ProjectTimeSignature::Get(*st.project);
        if (ts.GetUpperTimeSignature() == upper && ts.GetLowerTimeSignature() == lower) return true;
        ts.SetUpperTimeSignature(upper);
        ts.SetLowerTimeSignature(lower);
        st.pushUndo("Changed Time Signature", "Time Signature");
        return true;
    } AU_CATCH_ALL_RET(false)
}

static rapidjson::Value serializeRealtimeRack(const RealtimeEffectList& list, rapidjson::Document::AllocatorType& alloc) {
    rapidjson::Value rack(rapidjson::kObjectType);
    rack.AddMember("active", list.IsActive(), alloc);
    rapidjson::Value slotArr(rapidjson::kArrayType);
    for (size_t i = 0; i < list.GetStatesCount(); ++i) {
        auto state = list.GetStateAt(i);
        if (!state) continue;
        rapidjson::Value slot(rapidjson::kObjectType);
        std::string pid = wxToUtf8(state->GetID());
        auto* eff = state->GetEffect();
        std::string name = eff ? eff->GetName().translated().toStdString() : pid;
        slot.AddMember("index", static_cast<int>(i), alloc);
        slot.AddMember("pluginId", jsonStr(pid, alloc), alloc);
        slot.AddMember("name", jsonStr(name, alloc), alloc);
        slot.AddMember("active", state->GetSettings().extra.GetActive(), alloc);
        slotArr.PushBack(slot, alloc);
    }
    rack.AddMember("slots", slotArr, alloc);
    return rack;
}

char* au_state_snapshot_json(void) {
    try {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();

    if (!st.project) {
        doc.AddMember("tracks", rapidjson::Value(rapidjson::kArrayType), alloc);
        return jsonToCString(doc);
    }

    auto& tracks = TrackList::Get(*st.project);
    auto& ts = ProjectTimeSignature::Get(*st.project);

    doc.AddMember("path", jsonStr(st.currentProjectPath, alloc), alloc);
    doc.AddMember("sampleRate", ProjectRate::Get(*st.project).GetRate(), alloc);
    doc.AddMember("tempo", ts.GetTempo(), alloc);
    doc.AddMember("timeSigUpper", ts.GetUpperTimeSignature(), alloc);
    doc.AddMember("timeSigLower", ts.GetLowerTimeSignature(), alloc);
    const auto outputEnds=routedOutputEnds(tracks);
    doc.AddMember("duration", timelineEnd(tracks,outputEnds), alloc);
    doc.AddMember("buses", jsonStr(projectBuses(*st.project), alloc), alloc);
    doc.AddMember("picture", jsonStr(st.picture(), alloc), alloc);
    doc.AddMember("masterGainDb", st.masterGainDb(), alloc);
    doc.AddMember("hasNoiseProfile", st.hasNoiseProfile, alloc);
    doc.AddMember("dirty", ProjectHistory::Get(*st.project).GetDirty(), alloc);

    // Selection
    rapidjson::Value sel(rapidjson::kObjectType);
    sel.AddMember("t0", st.selT0, alloc);
    sel.AddMember("t1", st.selT1, alloc);
    sel.AddMember("f0", st.selF0, alloc);
    sel.AddMember("f1", st.selF1, alloc);
    doc.AddMember("selection", sel, alloc);

    // Master Realtime Effects Rack
    doc.AddMember("masterRack", serializeRealtimeRack(RealtimeEffectList::Get(*st.project), alloc), alloc);

    // Tracks
    rapidjson::Value trackArr(rapidjson::kArrayType);
    int orderIdx = 0;
    for (Track* track : tracks) {
        int64_t tid = static_cast<int64_t>(track->GetId());
        const int color = trackColor(*track, orderIdx);
        rapidjson::Value tObj(rapidjson::kObjectType);
        tObj.AddMember("id", tid, alloc);
        tObj.AddMember("index", orderIdx++, alloc);
        tObj.AddMember("name", jsonStr(wxToUtf8(track->GetName()), alloc), alloc);
        tObj.AddMember("selected", track->GetSelected(), alloc);
        tObj.AddMember("colorIndex", color, alloc);

        if (auto* wt = dynamic_cast<WaveTrack*>(track)) {
            tObj.AddMember("kind", jsonStr("wave", alloc), alloc);
            tObj.AddMember("channels", static_cast<int>(wt->NChannels()), alloc);
            tObj.AddMember("sampleRate", wt->GetRate(), alloc);
            tObj.AddMember("gainDb", linearToDb(wt->GetVolume()), alloc);
            tObj.AddMember("pan", wt->GetPan(), alloc);
            if (!wt->StudioRoute().empty())
                tObj.AddMember("route", jsonStr(wxToUtf8(wt->StudioRoute()), alloc), alloc);
            if (wt->StudioRender())
                tObj.AddMember("frozenUntil", wt->StudioRender()->GetPlayEndTime(), alloc);
            if (wt->StudioTail()>0) tObj.AddMember("extraTail", wt->StudioTail(), alloc);
            if (const auto pos=outputEnds.find(tid);pos!=outputEnds.end())
                tObj.AddMember("routedEnd",pos->second,alloc);
            if (!wt->StudioVoiceKey().empty())
                tObj.AddMember("voiceKey", jsonStr(wxToUtf8(wt->StudioVoiceKey()), alloc), alloc);
            if (!wt->GetDuck().points.empty())
                tObj.AddMember("duckSettings", jsonStr(wxToUtf8(wt->GetDuck().settings), alloc), alloc);
            tObj.AddMember("mute", wt->GetMute(), alloc);
            tObj.AddMember("solo", wt->GetSolo(), alloc);
            tObj.AddMember("rack", serializeRealtimeRack(RealtimeEffectList::Get(*wt), alloc), alloc);

            rapidjson::Value clipsArr(rapidjson::kArrayType);
            for (const auto& clip : wt->Intervals()) {
                if (!clip) continue;
                int64_t cid = clip->GetId();
                int cColor = clip->GetColorIndex() > 0 ? (clip->GetColorIndex() - 1) % 10 : color;
                rapidjson::Value cObj(rapidjson::kObjectType);
                cObj.AddMember("id", cid, alloc);
                cObj.AddMember("name", jsonStr(wxToUtf8(clip->GetName()), alloc), alloc);
                cObj.AddMember("start", clip->GetPlayStartTime(), alloc);
                cObj.AddMember("end", clip->GetPlayEndTime(), alloc);
                cObj.AddMember("duration", clip->GetPlayDuration(), alloc);
                cObj.AddMember("seqStart", clip->GetSequenceStartTime(), alloc);
                cObj.AddMember("seqEnd", clip->GetSequenceEndTime(), alloc);
                cObj.AddMember("trimLeft", clip->GetTrimLeft(), alloc);
                cObj.AddMember("trimRight", clip->GetTrimRight(), alloc);
                cObj.AddMember("stretchRatio", clip->GetStretchRatio(), alloc);
                cObj.AddMember("centShift", clip->GetCentShift(), alloc);
                cObj.AddMember("colorIndex", cColor, alloc);
                cObj.AddMember("inheritsTrackColor", clip->GetColorIndex() <= 0, alloc);
                if (!clip->CueSource().empty())
                    cObj.AddMember("cueSource", jsonStr(wxToUtf8(clip->CueSource()), alloc), alloc);
                if (!clip->GetSourceName().empty())
                    cObj.AddMember("sourceName", jsonStr(wxToUtf8(clip->GetSourceName()), alloc), alloc);
                if (clip->TransitionShape() >= 0) cObj.AddMember("transitionShape", clip->TransitionShape(), alloc);
                cObj.AddMember("muted", clip->IsClipMuted(), alloc);
                cObj.AddMember("timeLocked", clip->IsTimeLocked(), alloc);
                if (!clip->StudioTakes().empty())
                    cObj.AddMember("takeFolders", static_cast<int>(clip->StudioTakes().size()), alloc);
                if (!clip->GetStudioRack().empty())
                    cObj.AddMember("clipRack", jsonStr(wxToUtf8(clip->GetStudioRack()), alloc), alloc);
                if (clip->IsLoopCell()) cObj.AddMember("loopCell", true, alloc);
                cObj.AddMember("groupId", clip->GetGroupId(), alloc);
                cObj.AddMember("version", clip->GetVersion(), alloc);

                // Automation Envelope control points
                rapidjson::Value envArr(rapidjson::kArrayType);
                const auto& env = clip->GetEnvelope();
                if (env.GetNumberOfPoints()) {
                    cObj.AddMember("envelopeStartGain", env.GetValue(clip->GetPlayStartTime()), alloc);
                    cObj.AddMember("envelopeEndGain", env.GetValue(clip->GetPlayEndTime()), alloc);
                    cObj.AddMember("envelopeExponential", env.GetExponential(), alloc);
                }
                for (size_t pi = 0; pi < env.GetNumberOfPoints(); ++pi) {
                    const auto& pt = env[pi];
                    rapidjson::Value pObj(rapidjson::kObjectType);
                    pObj.AddMember("index", static_cast<int>(pi), alloc);
                    pObj.AddMember("t", pt.GetT() + env.GetOffset(), alloc);
                    pObj.AddMember("val", pt.GetVal(), alloc);
                    envArr.PushBack(pObj, alloc);
                }
                cObj.AddMember("envelope", envArr, alloc);
                clipsArr.PushBack(cObj, alloc);
            }
            tObj.AddMember("clips", clipsArr, alloc);
        } else if (auto* lt = dynamic_cast<LabelTrack*>(track)) {
            tObj.AddMember("kind", jsonStr("label", alloc), alloc);
            rapidjson::Value labelsArr(rapidjson::kArrayType);
            for (int li = 0; li < lt->GetNumLabels(); ++li) {
                const auto* lbl = lt->GetLabel(li);
                if (!lbl) continue;
                rapidjson::Value lObj(rapidjson::kObjectType);
                lObj.AddMember("id", lbl->GetId(), alloc);
                lObj.AddMember("t0", lbl->getT0(), alloc);
                lObj.AddMember("t1", lbl->getT1(), alloc);
                lObj.AddMember("title", jsonStr(wxToUtf8(lbl->title), alloc), alloc);
                if (!lbl->cue.source.empty())
                    lObj.AddMember("cueSource", jsonStr(wxToUtf8(lbl->cue.source), alloc), alloc);
                lObj.AddMember("cueKind", lbl->cue.kind, alloc);
                lObj.AddMember("cueMode", !lbl->cue.source.empty() ? 2 : lbl->cue.pinned ? 1 : 0, alloc);
                labelsArr.PushBack(lObj, alloc);
            }
            tObj.AddMember("labels", labelsArr, alloc);
        } else {
            tObj.AddMember("kind", jsonStr("other", alloc), alloc);
        }
        trackArr.PushBack(tObj, alloc);
    }
    doc.AddMember("tracks", trackArr, alloc);

    // Undo / Redo History summary (0-based indices matching AU3 UndoManager::GetCurrentState / SetStateTo!)
    auto& um = UndoManager::Get(*st.project);
    doc.AddMember("canUndo", um.UndoAvailable(), alloc);
    doc.AddMember("canRedo", um.RedoAvailable(), alloc);
    doc.AddMember("historyIndex", static_cast<int>(um.GetCurrentState()), alloc);
    rapidjson::Value histArr(rapidjson::kArrayType);
    for (unsigned int hi = 0; hi < um.GetNumStates(); ++hi) {
        TranslatableString shortDesc;
        um.GetShortDescription(hi, &shortDesc);
        rapidjson::Value hObj(rapidjson::kObjectType);
        hObj.AddMember("index", static_cast<int>(hi), alloc);
        hObj.AddMember("label", jsonStr(shortDesc.translated().toStdString(), alloc), alloc);
        histArr.PushBack(hObj, alloc);
    }
    doc.AddMember("history", histArr, alloc);

    return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{\"tracks\":[]}"))
}

// ============================================================================
// Import & Export (ALL AU3 Formats)
// ============================================================================

// Xing/Info can declare the byte count of the MPEG audio alone. Skip the
// leading ID3v2 tag (possibly containing a large picture) before comparing.
// Never estimate a VBR file's length from its first frame's bitrate.
static bool incompleteMp3(QFile& file, const QByteArray& header) {
    qint64 offset = 0;
    if (header.startsWith("ID3")) {
        for (int i = 6; i < 10; ++i) {
            if (header[i] & 0x80) return false;
            offset = (offset << 7) | header[i];
        }
        offset += 10;
        if (header[3] == 4 && (header[5] & 0x10)) offset += 10;
    }
    if (!file.seek(offset)) return false;
    const auto frame = file.read(52);
    if (frame.size() < 52 || quint8(frame[0]) != 0xff || (frame[1] & 0xe6) != 0xe2) return false;
    const bool v1 = (frame[1] & 0x18) == 0x18;
    const bool mono = (frame[3] & 0xc0) == 0xc0;
    const int pos = 4 + (v1 ? (mono ? 17 : 32) : (mono ? 9 : 17));
    const auto label = frame.mid(pos, 4);
    if (label != "Xing" && label != "Info") return false;
    const auto flags = qFromBigEndian<quint32>(frame.constData() + pos + 4);
    if (!(flags & 2)) return false;
    const auto size = qFromBigEndian<quint32>(frame.constData() + pos + ((flags & 1) ? 12 : 8));
    if (size == 0xffffffff || size <= file.size() - offset || size == file.size()) return false;
    // A trailing ID3v1 tag indicates a completed, possibly retagged file.
    return !file.seek(file.size() - 128) || file.read(3) != "TAG";
}

// Some readers return a successful import of the available prefix of a
// partial download. Check explicit audio lengths *after* the reader has
// handled cloud placeholders and before attaching any tracks to the project.
static bool incompleteAudio(const char* path, const TrackHolders& tracks) {
    QFile file(QString::fromUtf8(path));
    if (!file.open(QIODevice::ReadOnly)) return false;
    const auto header = file.read(42);
    if (header.size() < 12) return false;
    const auto bytes = file.size();
    if (header.startsWith("ID3") || quint8(header[0]) == 0xff)
        return incompleteMp3(file, header);
    if (header.startsWith("fLaC") && header.size() == 42 && (header[4] & 0x7f) == 0
        && header.mid(5, 3) == QByteArray("\0\0\x22", 3)) {
        // STREAMINFO encodes the sample rate and total frames in one field.
        // A zero frame count means the encoder did not know the duration.
        const auto info = qFromBigEndian<quint64>(header.constData() + 18);
        const auto expected = static_cast<long long>(info & 0xfffffffffULL);
        for (const auto& tr : tracks) {
            const auto wave = std::dynamic_pointer_cast<WaveTrack>(tr);
            if (!wave || wave->GetRate() != (info >> 44)) continue;
            long long frames = 0;
            for (const auto& clip : wave->Intervals()) frames += clip->GetVisibleSampleCount().as_long_long();
            if (frames < expected) return true;
        }
        return false;
    }
    if (header.startsWith("OggS")) {
        // A page has a 27-byte header, up to 255 lacing values, and at
        // most 255 bytes per segment. Only inspect the same logical stream.
        constexpr auto maxPage = 27 + 255 * 256;
        if (!file.seek(std::max<qint64>(0, bytes - maxPage))) return false;
        const auto tail = file.read(maxPage);
        const auto pos = tail.lastIndexOf("OggS");
        if (pos < 0 || pos + 27 > tail.size() || tail[pos + 4] != 0
            || tail.mid(pos + 14, 4) != header.mid(14, 4)) return false;
        const auto segments = static_cast<quint8>(tail[pos + 26]);
        auto end = pos + 27 + segments;
        if (end > tail.size()) return true;
        for (int i = 0; i < segments; ++i) end += static_cast<quint8>(tail[pos + 27 + i]);
        return end > tail.size();
    }

    const auto type = header.mid(8, 4);
    const bool rf64 = (header.startsWith("RF64") || header.startsWith("BW64"))
        && type == "WAVE" && header.size() >= 36 && header.mid(12, 4) == "ds64"
        && qFromLittleEndian<quint32>(header.constData() + 16) >= 28;
    const bool wav = (header.startsWith("RIFF") || rf64) && type == "WAVE";
    const bool aiff = header.startsWith("FORM") && (type == "AIFF" || type == "AIFC");
    const auto first = header.mid(4, 4);
    const bool mp4 = first == "ftyp" || first == "mdat" || first == "moov" || first == "wide";
    if (!wav && !aiff && !mp4) return false;
    // Skip metadata without reading it. A missing final pad byte, a partial
    // tag or an unknown streaming size is not evidence of missing audio.
    const auto payload = wav ? "data" : aiff ? "SSND" : "mdat";
    qint64 pos = mp4 ? 0 : 12;
    for (int i = 0; i < 4096 && pos <= bytes - 8; ++i) {
        if (!file.seek(pos)) break;
        const auto chunk = file.read(16);
        if (chunk.size() < 8) break;
        const auto tag = chunk.mid(mp4 ? 4 : 0, 4);
        const auto p = chunk.constData() + (mp4 ? 0 : 4);
        quint64 size = wav ? qFromLittleEndian<quint32>(p) : qFromBigEndian<quint32>(p);
        if (mp4) {
            if (size == 1 && chunk.size() == 16) size = qFromBigEndian<quint64>(p + 8);
            if (size < 8) break; // Includes size zero, which extends to EOF.
        } else {
            // RF64 uses a placeholder even for a finalized take. ds64
            // carries the data length, excluding the chunk header and pad.
            if (rf64 && tag == payload && size == 0xffffffff) {
                const auto data = qFromLittleEndian<quint64>(header.constData() + 28);
                return data != ~quint64(0) && data > static_cast<quint64>(bytes - pos - 8);
            }
            if (size == 0xffffffff || size == 0x7fffffff) break;
            size += 8;
        }
        if (size > static_cast<quint64>(bytes - pos)) return tag == payload;
        pos += static_cast<qint64>(size) + (!mp4 && (size & 1));
    }
    return false;
}

static bool decodeAudioFile(AudacityProject& project, const char* path, TrackHolders& tracks,
                            Tags& tags, std::string& reason) {
    auto& factory = WaveTrackFactory::Get(project);
    const auto wxPath = utf8ToWx(path);
    const auto name = wxToUtf8(wxFileName(wxPath).GetFullName());
    const auto complete = [&] {
        if (!incompleteAudio(path, tracks)) return true;
        reason = "Incomplete audio in “" + name + "”. Download it again or export a WAV or AIFF from the original.";
        return false;
    };
#ifdef __APPLE__
    auto native = readNativeAudio(path, factory, tags);
    if (!native.tracks.empty()) {
        for (auto& track : native.tracks) tracks.push_back(std::move(track));
        return complete();
    }
    if (native.result == NativeImport::ReadFailed) {
        reason = "Couldn’t read all of “" + name + "”. Download it again or export a WAV or AIFF from the original.";
        return false;
    }
#endif
    // Keep the registered AU3 readers available for other codecs, including
    // files with a misleading extension and multichannel FFmpeg imports.
    TranslatableString errMsg;
    HeadlessImportProgress progress;
    std::optional<LibFileFormats::AcidizerTags> acidTags;
    if (Importer::Get().Import(project, wxPath, &progress, &factory, tracks, &tags, acidTags, errMsg)
        && !tracks.empty()) return complete();

#ifdef __APPLE__
    // AU3 can infer a missing FFmpeg library from the suffix alone. Prefer
    // the evidence from the file and decoder when giving recovery advice.
    if (native.result == NativeImport::Unreadable) {
        reason = "No readable audio in “" + name + "”. Download it again or export a WAV or AIFF from the original.";
        return false;
    }
    if (native.result == NativeImport::Unsupported) {
        reason = "Unsupported audio format in “" + name + "”. ";
        reason += FFmpegFunctions::Load() ? "Export a WAV or AIFF from the original."
                                          : "Install compatible FFmpeg and restart Studio, or export a WAV or AIFF.";
        return false;
    }
#endif
    reason = errMsg.isEmpty() ? "Failed to import audio file" : errMsg.translated().toStdString();
    return false;
}

bool au_import_file(const char* path, int64_t target_track_id, double insert_time) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || !path || !path[0]) return false;

    try {
        requireStoppedRecording(st);
        auto* target = target_track_id >= 0 ? st.findWaveTrack(target_track_id) : nullptr;
        if ((target_track_id >= 0 && !target) || !std::isfinite(insert_time) || insert_time < 0) {
            st.setError("Invalid destination track or insertion time");
            return false;
        }
        TrackHolders newTracks;
        Tags tags;
        std::string reason;
        if (!decodeAudioFile(*st.project, path, newTracks, tags, reason)) {
            st.setError(reason);
            return false;
        }

        auto& trackList = TrackList::Get(*st.project);
        wxFileName fn(utf8ToWx(path));
        wxString baseName = fn.GetName();

        // A multichannel import may produce several parallel tracks. Preserve
        // them as separate tracks, just as for a channel-count mismatch.
        if (newTracks.size() != 1) target = nullptr;
        size_t imported = 0;
        for (auto& tr : newTracks) {
            auto wt = std::dynamic_pointer_cast<WaveTrack>(tr);
            if (!wt) continue;
            if (target && target->NChannels() != wt->NChannels()) target = nullptr;
            if (target && wt->GetRate() != target->GetRate()) {
                wt->Resample(static_cast<int>(target->GetRate()));
            }
            if (insert_time > 0.0) {
                wt->MoveTo(insert_time);
            }
            auto name = baseName;
            if (newTracks.size() > 1) name += wxString::Format(wxT(" · %d"), int(imported + 1));
            for (auto clip : wt->Intervals()) {
                if (clip && clip->GetName().empty()) clip->SetName(name);
                if (clip) clip->SetSourceName(fn.GetFullName());
            }
            if (target) {
                for (const auto& clip : wt->Intervals()) {
                    double offset = 0.0;
                    if (!target->CanInsertClip(*clip, offset, 0.0)) {
                        st.setError("Imported audio would overlap an existing clip. Choose a gap or a new track.");
                        return false;
                    }
                }
                for (const auto& clip : wt->Intervals()) target->InsertInterval(clip, true);
            } else {
                wt->SetName(name);
                trackList.Add(wt);
            }
            ++imported;
        }
        if (!imported) {
            st.setError("File did not contain an audio track");
            return false;
        }
        if (Tags::Get(*st.project).IsEmpty() && !tags.IsEmpty())
            Tags::Set(*st.project, tags.Duplicate());
        st.pushUndo("Imported " + wxToUtf8(fn.GetFullName()), "Import");
        return true;
    } AU_CATCH_ALL_RET(false)
}

static bool importAudioSet(const char* const* paths, const char* const* names, int count,
                         int64_t target_id, double insert_time, bool sequence, double source_in, double source_out, bool stems) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || !paths || !names) return false;
    if (count < 1 || count > (stems ? 24 : 256) || !std::isfinite(insert_time) || insert_time < 0 || insert_time >= 86400
        || !std::isfinite(source_in) || !std::isfinite(source_out) || source_in < 0
        || (source_out != -1 && source_out <= source_in) || (count > 1 && (source_in != 0 || source_out != -1))) {
        st.setError("Choose 1 to 256 files and a valid insertion time or source range.");
        return false;
    }
    for (int i = 0; i < count; ++i) {
        if (!paths[i] || !paths[i][0] || !names[i] || !names[i][0]) {
            st.setError("Invalid stems import: every file needs a path and a name");
            return false;
        }
    }

    try {
        requireStoppedRecording(st);
        // Decode every file before attaching any track so a failure
        // leaves the project unchanged (no half-import).
        std::vector<std::pair<std::shared_ptr<WaveTrack>, std::string>> decoded;
        decoded.reserve(static_cast<size_t>(count));
        for (int i = 0; i < count; ++i) {
            TrackHolders holders;
            Tags tags;
            std::string reason;
            bool ok = decodeAudioFile(*st.project, paths[i], holders, tags, reason);
            auto wt = (ok && holders.size() == 1)
                ? std::dynamic_pointer_cast<WaveTrack>(*holders.begin()) : nullptr;
            if (!wt || (wt->NChannels() != 1 && wt->NChannels() != 2)) {
                if (reason.empty()) reason = "Expected one mono or stereo track in “"
                    + wxToUtf8(wxFileName(utf8ToWx(paths[i])).GetFullName()) + "”.";
                st.setError((stems ? "Stem " : "Source ") + std::to_string(i + 1) + ": " + reason);
                return false;
            }
            for (const auto& clip : wt->Intervals()) {
                clip->SetName(utf8ToWx(names[i]));
                clip->SetSourceName(wxFileName(utf8ToWx(paths[i])).GetFullName());
            }
            if (source_in > 0 || source_out >= 0) {
                const auto start = wt->SnapToSample(source_in);
                const auto end = source_out < 0 ? wt->GetEndTime()
                    : std::min(wt->GetEndTime(), wt->SnapToSample(source_out));
                if (end <= start || wt->GetNumClips() != 1) {
                    st.setError("Choose a nonempty range within one source clip.");
                    return false;
                }
                for (const auto& clip : wt->Intervals()) {
                    clip->TrimRightTo(end);
                    clip->TrimLeftTo(start);
                }
            }
            decoded.emplace_back(wt, names[i]);
        }

        auto& trackList = TrackList::Get(*st.project);
        auto* target = target_id < 0 ? nullptr : st.findWaveTrack(target_id);
        if (target_id >= 0 && !target) {
            st.setError("The destination track is no longer available.");
            return false;
        }
        double cursor = insert_time;
        auto* first = target ? target : decoded.front().first.get();
        size_t index = 0;
        for (auto& [wt, name] : decoded) {
            const bool toLane = sequence || (!index && target);
            if (toLane && wt->NChannels() != first->NChannels()) {
                st.setError("Channel counts differ. Stack the files on new tracks instead.");
                return false;
            }
            if (toLane && wt->GetRate() != first->GetRate())
                wt->Resample(static_cast<int>(first->GetRate()));
            wt->SetName(utf8ToWx(name));
            wt->MoveTo(wt->SnapToSample(cursor));
            if (wt->GetEndTime() > 86400 || wt->GetEndTime() <= wt->GetStartTime()) {
                st.setError("The imported audio exceeds the timeline or has no samples.");
                return false;
            }
            if (toLane && target) {
                for (const auto& clip : wt->Intervals()) {
                    double offset = 0.;
                    if (!target->CanInsertClip(*clip, offset, 0.)) {
                        st.setError("This range is occupied. Choose a different time or a new track.");
                        return false;
                    }
                }
            }
            if (sequence) cursor = wt->GetEndTime();
            ++index;
        }
        return applyTrackEdit(st, [&] {
            size_t i = 0;
            for (auto& [wt, name] : decoded) {
                if ((!i && target) || (i && sequence)) {
                    for (const auto& clip : wt->Intervals()) first->InsertInterval(clip, true);
                } else trackList.Add(wt);
                ++i;
            }
            if (stems) st.pushUndo("Imported " + std::to_string(count) + (count == 1 ? " stem" : " stems"), "Import Stems");
            else st.pushUndo("Imported " + std::to_string(count) + (count == 1 ? " source" : " sources"), "Import");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_import_stems(const char* const* paths, const char* const* names, int count, double insert_time) {
    return importAudioSet(paths, names, count, -1, insert_time, false, 0, -1, true);
}

bool au_import_audio_set(const char* const* paths, const char* const* names, int count,
                         int64_t target_id, double insert_time, bool sequence, double source_in, double source_out) {
    return importAudioSet(paths, names, count, target_id, insert_time, sequence, source_in, source_out, false);
}

bool au_import_raw(const char* path, int channels, double sample_rate, int encoding_bits,
                   bool is_float, bool big_endian, int64_t byte_offset) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        requireStoppedRecording(st);
        if (!st.project || !path || channels < 1 || channels > 2 || !validSampleRate(sample_rate) || byte_offset < 0) {
            st.setError("Invalid raw import parameters");
            return false;
        }
        int bytesPerSample = encoding_bits / 8;
        if (bytesPerSample < 1 || bytesPerSample > 4 || encoding_bits % 8 != 0 || (is_float && encoding_bits != 32)) {
            st.setError("Unsupported raw encoding bit depth");
            return false;
        }

        std::ifstream f(path, std::ios::binary);
        if (!f.is_open()) {
            st.setError("Could not open raw file");
            return false;
        }
        if (byte_offset > 0) {
            f.seekg(static_cast<std::streamoff>(byte_offset), std::ios::beg);
            if (!f.good()) {
                st.setError("Byte offset exceeds raw file size");
                return false;
            }
        }

        auto& factory = WaveTrackFactory::Get(*st.project);
        auto wt = factory.Create(static_cast<size_t>(channels), floatSample, sample_rate);
        wxFileName fn(utf8ToWx(path));
        wt->SetName(fn.GetName());

        constexpr size_t kChunkFrames = 65536;
        const size_t frameBytes = static_cast<size_t>(bytesPerSample) * static_cast<size_t>(channels);
        std::vector<uint8_t> rawBuf(kChunkFrames * frameBytes);
        std::vector<std::vector<float>> chBufs(static_cast<size_t>(channels), std::vector<float>(kChunkFrames));

        size_t totalFramesRead = 0;
        while (f.good()) {
            f.read(reinterpret_cast<char*>(rawBuf.data()), static_cast<std::streamsize>(rawBuf.size()));
            const size_t bytesRead = static_cast<size_t>(f.gcount());
            const size_t frames = bytesRead / frameBytes;
            if (frames == 0) break;

            for (size_t i = 0; i < frames; ++i) {
                for (int c = 0; c < channels; ++c) {
                    const uint8_t* p = rawBuf.data() + (i * static_cast<size_t>(channels) + static_cast<size_t>(c)) * static_cast<size_t>(bytesPerSample);
                    float s = 0.0f;
                    if (is_float && bytesPerSample == 4) {
                        uint32_t u = big_endian
                            ? (uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | uint32_t(p[3]))
                            : (uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24);
                        std::memcpy(&s, &u, 4);
                        if (!std::isfinite(s)) s = 0.0f;
                    } else if (!is_float && bytesPerSample == 4) {
                        int32_t v = big_endian
                            ? static_cast<int32_t>(uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | uint32_t(p[3]))
                            : static_cast<int32_t>(uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24);
                        s = static_cast<float>(static_cast<double>(v) / 2147483648.0);
                    } else if (bytesPerSample == 2) {
                        int16_t v = big_endian ? int16_t((p[0] << 8) | p[1]) : int16_t(p[0] | (p[1] << 8));
                        s = static_cast<float>(v) / 32768.0f;
                    } else if (bytesPerSample == 3) {
                        int32_t v = big_endian ? ((p[0] << 16) | (p[1] << 8) | p[2]) : (p[0] | (p[1] << 8) | (p[2] << 16));
                        if (v & 0x800000) v |= ~0xFFFFFF;
                        s = static_cast<float>(v) / 8388608.0f;
                    } else if (bytesPerSample == 1) {
                        s = (static_cast<float>(p[0]) - 128.0f) / 128.0f;
                    }
                    chBufs[static_cast<size_t>(c)][i] = s;
                }
            }
            for (int c = 0; c < channels; ++c) {
                wt->Append(static_cast<size_t>(c), reinterpret_cast<constSamplePtr>(chBufs[static_cast<size_t>(c)].data()), floatSample, frames);
            }
            totalFramesRead += frames;
        }

        if (f.bad()) {
            st.setError("Failed while reading raw audio");
            return false;
        }
        if (totalFramesRead == 0) {
            st.setError("Raw file contains 0 audio frames");
            return false;
        }

        wt->Flush();
        TrackList::Get(*st.project).Add(wt);
        st.pushUndo("Imported Raw Data", "Import Raw");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_import_labels(const char* path) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path) return false;
        wxTextFile tf;
        wxString wxPath = utf8ToWx(path);
        if (!tf.Open(wxPath)) {
            st.setError("Failed to open label file");
            return false;
        }
        auto& list = TrackList::Get(*st.project);
        auto lt = LabelTrack::CreatePtr(list);
        lt->SetName(wxFileName(wxPath).GetName());
        lt->Import(tf, LabelTrack::FormatForFileName(wxPath));
        if (!lt->GetNumLabels()) {
            st.setError("No readable markers in this file");
            return false;
        }
        list.Add(lt);
        st.pushUndo("Imported Labels", "Import Labels");
        return true;
    } AU_CATCH_ALL_RET(false)
}

static std::string defaultExportExtension(const FormatInfo& info) {
    if (!info.extensions.empty() && !info.extensions.front().empty()) return wxToUtf8(info.extensions.front());
    // The custom FFmpeg exporter defaults to a Matroska audio container.
    return info.format == wxT("FFMPEG") ? "mka" : wxToUtf8(info.format.Lower());
}

char* au_export_formats_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

        rapidjson::Document doc;
        doc.SetArray();
        auto& alloc = doc.GetAllocator();

        std::set<wxString> seen;
        for (auto [plugin, formatIndex] : ExportPluginRegistry::Get()) {
            if (!plugin) continue;
            auto info = plugin->GetFormatInfo(formatIndex);
            if (!info.available) continue;
            // FindFormat can only address the first entry with a given ID.
            if (!seen.insert(info.format).second) continue;
            rapidjson::Value obj(rapidjson::kObjectType);
            obj.AddMember("formatId", jsonStr(wxToUtf8(info.format), alloc), alloc);
            obj.AddMember("description", jsonStr(info.description.translated().toStdString(), alloc), alloc);
            obj.AddMember("maxChannels", static_cast<int>(info.maxChannels), alloc);
            rapidjson::Value exts(rapidjson::kArrayType);
            for (const auto& ext : info.extensions) {
                if (!ext.empty()) exts.PushBack(jsonStr(wxToUtf8(ext), alloc), alloc);
            }
            if (exts.Empty()) exts.PushBack(jsonStr(defaultExportExtension(info), alloc), alloc);
            obj.AddMember("extensions", exts, alloc);
            rapidjson::Value rates(rapidjson::kArrayType);
            if (auto editor = plugin->CreateOptionsEditor(formatIndex, nullptr)) {
                for (const int rate : editor->GetSampleRateList()) rates.PushBack(rate, alloc);
            }
            obj.AddMember("sampleRates", rates, alloc);
            doc.PushBack(obj, alloc);
        }
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("[]"))
}

static double audibleExportEnd(const TrackList& tracks, bool selectedOnly) {
    double end = 0.0;
    const auto routed=routedOutputEnds(tracks);
    for (const auto* track : ExportUtils::FindExportWaveTracks(tracks, selectedOnly)) {
        const auto pos=routed.find(static_cast<int64_t>(track->GetId()));
        end = std::max(end,pos!=routed.end()?pos->second:track->StudioOutputEnd());
    }
    return end;
}

static bool doExportRange(AudacityProject& project, const char* path, const char* format_id,
                          double sample_rate, int channels, bool use_time_range, bool selected_tracks_only,
                          double t0, double t1, const char* options) {
    auto& reg = ExportPluginRegistry::Get();
    auto [plugin, fmtIdx] = reg.FindFormat(utf8ToWx(format_id && format_id[0] ? format_id : "WAV"));
    if (!plugin) {
        EngineState::get().setError("Export format not found");
        return false;
    }

    auto& tracks = TrackList::Get(project);
    if (ExportUtils::FindExportWaveTracks(tracks, selected_tracks_only).empty()) {
        EngineState::get().setError(selected_tracks_only ? "No audible tracks selected" : "No audible tracks to export");
        return false;
    }
    double start = use_time_range ? std::max(0.0, t0) : 0.0;
    double end = use_time_range ? t1 : audibleExportEnd(tracks, selected_tracks_only);
    if (!use_time_range && end <= 0) {
        EngineState::get().setError("No audible clips to export. Unmute a clip or select a time range to export silence.");
        return false;
    }
    if ((use_time_range && !std::isfinite(t0)) || !std::isfinite(end) || end <= start) {
        EngineState::get().setError("Nothing to export (empty timeline)");
        return false;
    }

    double rate = sample_rate == 0 ? ProjectRate::Get(project).GetRate() : sample_rate;
    unsigned ch = static_cast<unsigned>(channels == 0 ? 2 : channels);
    if (!validSampleRate(rate) || ch > plugin->GetFormatInfo(fmtIdx).maxChannels
        || (ch > 2 && RealtimeEffectList::Get(project).GetStatesCount() != 0)) {
        EngineState::get().setError("Invalid export sample rate or channel count");
        return false;
    }
    const auto format = plugin->GetFormatInfo(fmtIdx).format;
    const bool pcm = format == "WAV" || format == "AIFF";
    // The headless PCM editor starts at the first libsndfile encoding,
    // which is signed 8-bit for AIFF. Select the delivery depth explicitly.
    int depth = pcm ? 16 : 0;
    rapidjson::Document opts;
    if (options && *options && !opts.Parse(options).HasParseError() && opts.IsObject()) {
        if (opts.HasMember("bitDepth")) {
            const auto& value = opts["bitDepth"];
            depth = value.IsInt() ? value.GetInt() : 0;
            if ((!pcm && format != "FLAC") || (depth != 16 && depth != 24 && !(pcm && depth == 32))) {
                EngineState::get().setError("Unsupported bit depth for the selected export format");
                return false;
            }
        } else if (format == "WAV" && opts.HasMember("float32") && opts["float32"].IsBool() && opts["float32"].GetBool()) {
            // Existing desktop intermediate renders request floating point this way.
            depth = 32;
        }
    }
    auto editor = plugin->CreateOptionsEditor(fmtIdx, nullptr);
    ExportProcessor::Parameters params;
    if (depth && !editor) {
        EngineState::get().setError("Cannot set the requested export bit depth");
        return false;
    }
    if (editor) {
        const auto rates = editor->GetSampleRateList();
        if (!rates.empty() && std::find(rates.begin(), rates.end(), rate) == rates.end()) {
            if (sample_rate != 0) {
                std::string message = "Unsupported sample rate. Available rates in Hz";
                for (const int value : rates) message += " " + std::to_string(value);
                EngineState::get().setError(message);
                return false;
            }
            rate = *std::min_element(rates.begin(), rates.end(), [rate](int a, int b) {
                return std::abs(rate - a) < std::abs(rate - b);
            });
        }
        if (format == "FLAC" && depth) {
            const auto config = R"({"level":5,"bit_depth":)" + std::to_string(depth) + "}";
            if (!plugin->ParseConfig(fmtIdx, config, params)) {
                EngineState::get().setError("Cannot set the requested FLAC bit depth");
                return false;
            }
        } else {
            const int encoding = depth == 32 ? SF_FORMAT_FLOAT : depth == 24 ? SF_FORMAT_PCM_24 : SF_FORMAT_PCM_16;
            if (pcm && !editor->SetValue(format == "WAV" ? SF_FORMAT_WAV : SF_FORMAT_AIFF, encoding)) {
                EngineState::get().setError("Cannot set the requested PCM bit depth");
                return false;
            }
            params = ExportUtils::ParametersFromEditor(*editor);
        }
    }

    return writeExport(path, [&](const wxString& staged) {
        ExportTaskBuilder builder;
        builder.SetFileName(wxFileName(staged))
               .SetPlugin(plugin, fmtIdx)
               .SetParameters(std::move(params))
               .SetRange(start, end, selected_tracks_only)
               .SetSampleRate(rate)
               .SetNumChannels(ch)
               .SetTags(&Tags::Get(project));
        auto task = builder.Build(project);
        HeadlessExportDelegate delegate;
        auto future = task.get_future();
        task(delegate);
        if (future.get() != ExportResult::Success) {
            EngineState::get().setError("Export failed");
            return false;
        }
        return true;
    });
}

bool au_export_audio_ex(const char* path, const char* format_id, double sample_rate, int channels,
                        bool use_time_range, bool selected_tracks_only, double t0, double t1, const char* options) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path || !path[0]) return false;
        requireStoppedRecording(st);
        return doExportRange(*st.project, path, format_id, sample_rate, channels,
                             use_time_range, selected_tracks_only, t0, t1, options);
    } AU_CATCH_ALL_RET(false)
}

bool au_export_audio(const char* path, const char* format_id, double sample_rate, int channels,
                     bool selection_only, double t0, double t1, const char* options_json) {
    // Time-selection export exports ALL unmuted tracks within [t0, t1] (never silently drops unselected tracks!)
    return au_export_audio_ex(path, format_id, sample_rate, channels,
                              selection_only, false, t0, t1, options_json);
}

bool au_export_track(int64_t id, const char* path, const char* format_id, double sample_rate, int channels,
                     bool use_time_range, double t0, double t1, const char* options) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path || !path[0]) return false;
        requireStoppedRecording(st);
        auto* track = st.findWaveTrack(id);
        if (!track || track->GetEndTime() <= track->GetStartTime()) {
            st.setError("Choose a non-empty audio track.");
            return false;
        }
        struct Restore {
            WaveTrack& track;
            bool muted, solo;
            std::vector<std::pair<Track*, bool>> selection;
            ~Restore() {
                track.SetMute(muted);
                track.SetSolo(solo);
                for (auto [t, selected] : selection) t->SetSelected(selected);
            }
        } restore{*track, track->GetMute(), track->GetSolo(), {}};
        for (Track* t : TrackList::Get(*st.project)) {
            restore.selection.emplace_back(t, t->GetSelected());
            t->SetSelected(t == track);
        }
        track->SetMute(false);
        track->SetSolo(true);
        return doExportRange(*st.project, path, format_id, sample_rate, channels, true, true,
            use_time_range ? t0 : track->GetStartTime(), use_time_range ? t1 : track->GetEndTime(), options);
    } AU_CATCH_ALL_RET(false)
}

bool au_export_multiple_by_tracks(const char* dir_path, const char* format_id, double sample_rate, const char* options) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !dir_path || !dir_path[0]) return false;
        requireStoppedRecording(st);

        auto& tracks = TrackList::Get(*st.project);
        std::vector<std::pair<Track*, bool>> savedSel;
        for (Track* t : tracks) savedSel.emplace_back(t, t->GetSelected());
        struct RestoreTrackSel {
            std::vector<std::pair<Track*, bool>>& saved;
            ~RestoreTrackSel() { for (auto& [t, s] : saved) if (t) t->SetSelected(s); }
        } restoreGuard{ savedSel };

        std::string ext = "wav";
        auto [plugin, fmtIdx] = ExportPluginRegistry::Get().FindFormat(utf8ToWx(format_id ? format_id : "WAV"));
        if (plugin) {
            ext = defaultExportExtension(plugin->GetFormatInfo(fmtIdx));
        }

        std::set<std::string> usedNames;
        bool allOk = true;
        int exported = 0;
        int idx = 1;
        for (const auto* wt : ExportUtils::FindExportWaveTracks(tracks, false)) {
            double wtStart = wt->GetStartTime();
            double wtEnd = wt->GetEndTime();
            if (wtEnd <= wtStart) { ++idx; continue; }
            for (Track* t : tracks) t->SetSelected(t == wt);
            std::string rawName = wxToUtf8(wt->GetName());
            if (rawName.empty()) rawName = "Track_" + std::to_string(idx);
            std::string outPath = uniqueExportPath(usedNames, rawName, dir_path, ext);
            if (!doExportRange(*st.project, outPath.c_str(), format_id, sample_rate, static_cast<int>(wt->NChannels()),
                               true, true, wtStart, wtEnd, options)) {
                allOk = false;
            } else {
                ++exported;
            }
            ++idx;
        }
        if (exported == 0 && allOk) {
            st.setError("No audible, non-empty audio tracks to export");
            return false;
        }
        return allOk;
    } AU_CATCH_ALL_RET(false)
}

bool au_export_multiple_by_labels(const char* dir_path, const char* format_id, double sample_rate, const char* options) {
    return au_export_multiple_by_labels_ex(dir_path, format_id, sample_rate, 2, options);
}

bool au_export_multiple_by_labels_ex(const char* dir_path, const char* format_id, double sample_rate, int channels, const char* options) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !dir_path || !dir_path[0]) return false;
        requireStoppedRecording(st);

        auto& tracks = TrackList::Get(*st.project);
        std::string ext = "wav";
        auto [plugin, fmtIdx] = ExportPluginRegistry::Get().FindFormat(utf8ToWx(format_id ? format_id : "WAV"));
        if (plugin) {
            ext = defaultExportExtension(plugin->GetFormatInfo(fmtIdx));
        }

        LabelTrack* lt = nullptr;
        for (LabelTrack* cand : tracks.Any<LabelTrack>()) {
            if (cand->GetNumLabels() > 0) { lt = cand; break; }
        }
        if (!lt || lt->GetNumLabels() == 0) {
            st.setError("No markers/labels found to split export");
            return false;
        }

        const double endAll = audibleExportEnd(tracks, false);
        std::set<std::string> usedNames;
        bool allOk = true;
        int exported = 0;
        for (int i = 0; i < lt->GetNumLabels(); ++i) {
            const auto* lbl = lt->GetLabel(i);
            if (!lbl) continue;
            double t0 = std::max(0.0, lbl->getT0());
            double t1 = lbl->getT1();
            if (t1 <= t0) {
                // Co-located point markers share a range through the next
                // distinct start. A zero-length range would silently skip one.
                t1 = endAll;
                for (int j = i + 1; j < lt->GetNumLabels(); ++j) {
                    const auto* next = lt->GetLabel(j);
                    if (next && next->getT0() > t0) {
                        t1 = std::min(endAll, next->getT0());
                        break;
                    }
                }
            }
            if (t1 <= t0) continue;
            std::string rawName = wxToUtf8(lbl->title);
            if (rawName.empty()) rawName = "Marker_" + std::to_string(i + 1);
            std::string outPath = uniqueExportPath(usedNames, rawName, dir_path, ext);
            // Export ALL unmuted tracks in each marker range (selected_tracks_only = false!)
            if (!doExportRange(*st.project, outPath.c_str(), format_id, sample_rate, channels, true, false, t0, t1, options)) {
                allOk = false;
            } else {
                ++exported;
            }
        }
        if (exported == 0 && allOk) {
            st.setError("No valid marker time ranges to export");
            return false;
        }
        return allOk;
    } AU_CATCH_ALL_RET(false)
}

bool au_export_labels(int64_t label_track_id, const char* path) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path) return false;
        LabelTrack* lt = st.findLabelTrack(label_track_id);
        if (!lt && label_track_id == -1) {
            for (LabelTrack* cand : TrackList::Get(*st.project).Any<LabelTrack>()) { lt = cand; break; }
        }
        if (!lt) {
            st.setError("No marker track to export");
            return false;
        }
        return writeExport(path, [&](const wxString& staged) {
            wxTextFile tf;
            if (tf.Create(staged)) {
                lt->Export(tf, LabelTrack::FormatForFileName(staged));
                if (tf.Write() && tf.Close()) return true;
            }
            st.setError("Failed to write label file");
            return false;
        });
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Metadata Tags
// ============================================================================

char* au_tags_get_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        if (st.project) {
            auto& tags = Tags::Get(*st.project);
            for (const auto& pair : tags.GetRange()) {
                doc.AddMember(jsonStr(wxToUtf8(pair.first), alloc), jsonStr(wxToUtf8(pair.second), alloc), alloc);
            }
        }
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_tags_set_json(const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !json) return false;
        rapidjson::Document doc;
        doc.Parse<rapidjson::kParseValidateEncodingFlag>(json);
        if (doc.HasParseError() || !doc.IsObject()) {
            st.setError("Expected a metadata object");
            return false;
        }
        // Undo states share the project's Tags instance. Publish a replacement
        // only once the entire edit is valid, leaving earlier states intact.
        const auto& original = Tags::Get(*st.project);
        auto tags = original.Duplicate();
        tags->Clear();
        for (auto it = doc.MemberBegin(); it != doc.MemberEnd(); ++it) {
            const auto name = utf8ToWx(it->name.GetString());
            if (name.empty() || !name.IsAscii() || tags->HasTag(name)
                || name.size() != it->name.GetStringLength() || !it->value.IsString()
                || std::strlen(it->value.GetString()) != it->value.GetStringLength()) {
                st.setError("Metadata needs unique ASCII field names and text values");
                return false;
            }
            tags->SetTag(name, utf8ToWx(it->value.GetString()));
        }
        if (*tags == original) return true;
        Tags::Set(*st.project, tags);
        st.pushUndo("Edited Metadata Tags", "Metadata");
        return true;
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Undo / Redo History (0-based indices matching AU3 UndoManager!)
// ============================================================================

bool au_history_undo(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        stopStreamAndReset(st);
        auto& um = UndoManager::Get(*st.project);
        if (!um.UndoAvailable()) return false;
        unsigned int cur = um.GetCurrentState();
        if (cur > 0) {
            st.restoreHistory(cur - 1);
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

bool au_history_redo(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project) return false;
        stopStreamAndReset(st);
        auto& um = UndoManager::Get(*st.project);
        if (!um.RedoAvailable()) return false;
        unsigned int cur = um.GetCurrentState();
        if (cur + 1 < um.GetNumStates()) {
            st.restoreHistory(cur + 1);
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

bool au_history_jump_to(int state_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || state_index < 0) return false;
        stopStreamAndReset(st);
        auto& um = UndoManager::Get(*st.project);
        if (static_cast<unsigned int>(state_index) >= um.GetNumStates()) return false;
        st.restoreHistory(static_cast<unsigned int>(state_index));
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_history_poll_fast(AUHistorySnapshot* out_snapshot) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !out_snapshot) return false;
        auto& um = UndoManager::Get(*st.project);
        *out_snapshot = {static_cast<int32_t>(um.GetCurrentState()), static_cast<int32_t>(um.GetNumStates()),
                         um.UndoAvailable(), um.RedoAvailable(), ProjectHistory::Get(*st.project).GetDirty()};
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_history_list_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        rapidjson::Document doc;
        doc.SetObject();
        auto& alloc = doc.GetAllocator();
        rapidjson::Value arr(rapidjson::kArrayType);
        int cur = 0;
        if (st.project) {
            auto& um = UndoManager::Get(*st.project);
            cur = static_cast<int>(um.GetCurrentState());
            for (unsigned int i = 0; i < um.GetNumStates(); ++i) {
                TranslatableString shortDesc;
                um.GetShortDescription(i, &shortDesc);
                rapidjson::Value item(rapidjson::kObjectType);
                item.AddMember("index", static_cast<int>(i), alloc);
                item.AddMember("label", jsonStr(shortDesc.translated().toStdString(), alloc), alloc);
                arr.PushBack(item, alloc);
            }
        }
        doc.AddMember("current", cur, alloc);
        doc.AddMember("states", arr, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{\"current\":0,\"states\":[]}"))
}

// ============================================================================
// Preferences
// ============================================================================

char* au_prefs_get_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.settingsRaw) return dupCString("{}");
        return dupCString(st.settingsRaw->exportAllJson());
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_prefs_set_json(const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.settingsRaw || !json) return false;
        bool ok = st.settingsRaw->importJson(json, true);
        if (!ok) st.setError("Could not save preferences. Check the values and Application Support folder.");
        return ok;
    } AU_CATCH_ALL_RET(false)
}
