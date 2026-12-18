#include "engine_internal.h"

#include <QDir>
#include <QStandardPaths>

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
#include "au3-stretching-sequence/TempoChange.h"
#include "au3-tags/Tags.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-wave-track/WaveTrack.h"

#include "mod-ffmpeg/FFmpeg.h"
#include "RegisterExportPlugins.h"
#include "RegisterImportPlugins.h"

#include <wx/init.h>
#include <wx/log.h>
#include <wx/textfile.h>

#include <fstream>
#include <sstream>
#include <thread>
#include <sys/stat.h>

namespace au_studio {

static std::thread::id g_mainThreadId;

EngineState& EngineState::get() {
    static EngineState instance;
    return instance;
}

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

void EngineState::pushUndo(const std::string& description, const std::string& shortDesc) {
    if (!project) return;
    ProjectHistory::Get(*project).PushState(
        TranslatableString::untranslatable(description.c_str()),
        TranslatableString::untranslatable(shortDesc.c_str())
    );
}

void EngineState::markDirty() {
    if (!project) return;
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
    const auto& vi = ViewInfo::Get(*project);
    double t0 = std::max(0.0, vi.selectedRegion.t0());
    double t1 = std::max(t0, vi.selectedRegion.t1());
    selT0 = t0;
    selT1 = t1;
    selF0 = vi.selectedRegion.f0();
    selF1 = vi.selectedRegion.f1();
    double trackEnd = TrackList::Get(*project).GetEndTime();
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
        appendNyquistMessage(text);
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
    try { *value = std::stod(it->second); return true; } catch (...) { return false; }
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
bool EngineSettings::Write(const wxString& key, double value) {
    std::lock_guard<std::mutex> lock(m_mutex);
    std::ostringstream oss;
    oss << value;
    m_entries[fullKey(key)] = oss.str();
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

std::string EngineSettings::exportAllJson() const {
    std::lock_guard<std::mutex> lock(m_mutex);
    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();
    for (const auto& [k, v] : m_entries) {
        doc.AddMember(jsonStr(k, alloc), jsonStr(v, alloc), alloc);
    }
    rapidjson::StringBuffer sb;
    rapidjson::Writer<rapidjson::StringBuffer> w(sb);
    doc.Accept(w);
    return std::string(sb.GetString(), sb.GetSize());
}

bool EngineSettings::importJson(const std::string& json) {
    if (json.empty()) return false;
    rapidjson::Document doc;
    doc.Parse(json.c_str());
    if (doc.HasParseError() || !doc.IsObject()) return false;
    std::lock_guard<std::mutex> lock(m_mutex);
    for (auto it = doc.MemberBegin(); it != doc.MemberEnd(); ++it) {
        if (it->value.IsString()) {
            m_entries[it->name.GetString()] = it->value.GetString();
        } else if (it->value.IsBool()) {
            m_entries[it->name.GetString()] = it->value.GetBool() ? "1" : "0";
        } else if (it->value.IsNumber()) {
            std::ostringstream oss;
            oss << it->value.GetDouble();
            m_entries[it->name.GetString()] = oss.str();
        }
    }
    return true;
}

bool EngineSettings::Flush() noexcept {
    try {
        if (m_filePath.empty()) return true;
        std::string json = exportAllJson();
        std::ofstream out(m_filePath);
        if (!out.is_open()) return false;
        out << json;
        return true;
    } catch (...) {
        return false;
    }
}

// ============================================================================
// Project Helpers
// ============================================================================

void ensureProjectOpen(EngineState& state, double sampleRate) {
    stopStreamAndReset(state);
    if (state.project) {
        UndoManager::Get(*state.project).ClearStates();
        ProjectFileIO::Get(*state.project).CloseProject();
        state.project.reset();
    }
    state.project = AudacityProject::Create();
    ProjectRate::Get(*state.project).SetRate(sampleRate > 0 ? sampleRate : 44100.0);
    ProjectFileIO::Get(*state.project).OpenProject();
    ProjectHistory::Get(*state.project).InitialState();

    // Attach our real-time meters to the project
    if (state.playbackMeter) {
        ProjectAudioIO::Get(*state.project).SetPlaybackMeter(state.playbackMeter);
    }
    if (state.captureMeter) {
        ProjectAudioIO::Get(*state.project).SetCaptureMeter(state.captureMeter);
    }

    state.currentProjectPath.clear();
    state.trackColors.clear();
    state.clipColors.clear();
    state.nextColorIndex = 0;
    state.selT0 = 0.0;
    state.selT1 = 0.0;
    state.selF0 = -1.0;
    state.selF1 = -1.0;
    state.loopEnabled = false;
    state.loopStart = 0.0;
    state.loopEnd = 0.0;
    state.playbackSpeed = 1.0;
    state.playheadFallback = 0.0;
    state.pendingSeekTarget = -1.0;
    ProjectAudioIO::Get(*state.project).SetPlaySpeed(1.0);
    auto& vi = ViewInfo::Get(*state.project);
    vi.selectedRegion.setTimes(0.0, 0.0);
    vi.selectedRegion.setFrequencies(-1.0, -1.0);
    vi.playRegion.SetTimes(0.0, 0.0);
    vi.playRegion.SetActive(false);
    ++state.transportGeneration;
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

extern "C" {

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
        // Initialize wxBase
        wxInitialize();
        wxLog::SetActiveTarget(new SilentWxLog());

        // Initialize QtCore (NON-GUI! Zero conflict with NSApplication/SwiftUI)
        if (!QCoreApplication::instance()) {
            st.qtApp = std::make_unique<QCoreApplication>(st.qtArgc, st.qtArgv);
        }

        // Set up data & resource directories
        QString appSupport = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
        if (appSupport.isEmpty()) appSupport = QDir::homePath() + "/Library/Application Support/AudacityStudio";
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
            setenv("XLISPPATH", (st.resourcesDir + "/nyquist-runtime").c_str(), 0);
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
        // Ensure AudioIO output gain starts synchronized with Studio Master Bus (0.0 dB / 1.0f)
        st.masterGainDb = 0.0f;
        if (auto* aio = AudioIO::Get()) {
            int src = 0;
            float inVol = 1.0f, outVol = 1.0f;
            aio->GetMixer(&src, &inVol, &outVol);
            aio->SetMixer(src, inVol, 1.0f);
        }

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

        stopStreamAndReset(st);
        if (st.project) {
            UndoManager::Get(*st.project).ClearStates();
            ProjectFileIO::Get(*st.project).CloseProject();
            st.project.reset();
        }
        st.effects.clear();
        st.effectOrder.clear();
        st.noiseReductionEffect.reset();
        st.clipboardTracks.clear();
        st.recordingTracks.clear();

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
        int recChannels = 2;
        if (gPrefs) {
            gPrefs->Read(wxT("/AudioIO/Host"), &host);
            gPrefs->Read(wxT("/AudioIO/PlaybackDevice"), &playDev);
            gPrefs->Read(wxT("/AudioIO/RecordingDevice"), &recDev);
            gPrefs->Read(wxT("/AudioIO/LatencyDuration"), &latencyMs);
            gPrefs->Read(wxT("/AudioIO/LatencyCorrection"), &latencyCorr);
            gPrefs->Read(wxT("/AudioIO/RecordChannels"), &recChannels);
        }
        doc.AddMember("host", jsonStr(wxToUtf8(host), alloc), alloc);
        doc.AddMember("playbackDevice", jsonStr(wxToUtf8(playDev), alloc), alloc);
        doc.AddMember("recordingDevice", jsonStr(wxToUtf8(recDev), alloc), alloc);
        doc.AddMember("latencyMs", latencyMs, alloc);
        doc.AddMember("latencyCorrectionMs", latencyCorr, alloc);
        doc.AddMember("recordChannels", recChannels, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_devices_set_config_json(const char* json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!json || !gPrefs) return false;

        rapidjson::Document doc;
        doc.Parse(json);
        if (doc.HasParseError() || !doc.IsObject()) return false;

        if (doc.HasMember("host") && doc["host"].IsString())
            gPrefs->Write(wxT("/AudioIO/Host"), utf8ToWx(doc["host"].GetString()));
        if (doc.HasMember("playbackDevice") && doc["playbackDevice"].IsString())
            gPrefs->Write(wxT("/AudioIO/PlaybackDevice"), utf8ToWx(doc["playbackDevice"].GetString()));
        if (doc.HasMember("recordingDevice") && doc["recordingDevice"].IsString())
            gPrefs->Write(wxT("/AudioIO/RecordingDevice"), utf8ToWx(doc["recordingDevice"].GetString()));
        if (doc.HasMember("latencyMs") && doc["latencyMs"].IsNumber())
            gPrefs->Write(wxT("/AudioIO/LatencyDuration"), doc["latencyMs"].GetDouble());
        if (doc.HasMember("latencyCorrectionMs") && doc["latencyCorrectionMs"].IsNumber())
            gPrefs->Write(wxT("/AudioIO/LatencyCorrection"), doc["latencyCorrectionMs"].GetDouble());
        if (doc.HasMember("recordChannels") && doc["recordChannels"].IsInt())
            gPrefs->Write(wxT("/AudioIO/RecordChannels"), doc["recordChannels"].GetInt());
        gPrefs->Flush();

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
        if (auto* dm = DeviceManager::Instance()) {
            dm->Rescan();
            if (auto* aio = AudioIO::Get()) aio->HandleDeviceChange();
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Project & State Snapshot
// ============================================================================

bool au_project_new(double sample_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        ensureProjectOpen(st, sample_rate > 0 ? sample_rate : 48000.0);
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_open(const char* path) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!path || !path[0]) return false;
    wxString wxPath = utf8ToWx(path);
    if (!wxFileExists(wxPath)) {
        st.setError("Project file does not exist: " + std::string(path));
        return false;
    }
    try {
        // P0.9 FIX: Load & validate into a candidate project BEFORE touching the currently open session!
        auto candidate = AudacityProject::Create();
        ProjectRate::Get(*candidate).SetRate(48000.0);
        ProjectFileIO::Get(*candidate).OpenProject();

        auto& pfio = ProjectFileIO::Get(*candidate);
        auto conn = pfio.LoadProject(wxPath, true);
        if (!conn.has_value()) {
            st.setError(pfio.GetLastError().translated().toStdString());
            pfio.CloseProject();
            return false;
        }
        conn->Commit();
        ProjectHistory::Get(*candidate).InitialState();

        // Candidate loaded cleanly! Now safely stop playback and swap projects.
        stopStreamAndReset(st);
        if (st.project) {
            UndoManager::Get(*st.project).ClearStates();
            ProjectFileIO::Get(*st.project).CloseProject();
            st.project.reset();
        }

        st.project = std::move(candidate);
        if (st.playbackMeter) {
            ProjectAudioIO::Get(*st.project).SetPlaybackMeter(st.playbackMeter);
        }
        if (st.captureMeter) {
            ProjectAudioIO::Get(*st.project).SetCaptureMeter(st.captureMeter);
        }
        st.currentProjectPath = path;
        st.trackColors.clear();
        st.clipColors.clear();
        st.nextColorIndex = 0;
        st.selT0 = 0.0;
        st.selT1 = 0.0;
        st.selF0 = -1.0;
        st.selF1 = -1.0;
        st.loopEnabled = false;
        st.loopStart = 0.0;
        st.loopEnd = 0.0;
        st.playbackSpeed = 1.0;
        st.playheadFallback = 0.0;
        st.pendingSeekTarget = -1.0;
        ProjectAudioIO::Get(*st.project).SetPlaySpeed(1.0);
        auto& vi = ViewInfo::Get(*st.project);
        vi.selectedRegion.setTimes(0.0, 0.0);
        vi.selectedRegion.setFrequencies(-1.0, -1.0);
        vi.playRegion.SetTimes(0.0, 0.0);
        vi.playRegion.SetActive(false);
        ++st.transportGeneration;
        return true;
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
        auto& pfio = ProjectFileIO::Get(*st.project);
        bool ok = pfio.SaveProject(utf8ToWx(path), nullptr);
        if (ok) {
            st.currentProjectPath = path;
            ProjectHistory::Get(*st.project).SetDirty(false);
        } else {
            st.setError(pfio.GetLastError().translated().toStdString());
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
        double endTime = st.project ? TrackList::Get(*st.project).GetEndTime() : 0.0;
        bool dirty = st.project ? ProjectHistory::Get(*st.project).GetDirty() : false;

        doc.AddMember("path", jsonStr(st.currentProjectPath, alloc), alloc);
        doc.AddMember("sampleRate", rate, alloc);
        doc.AddMember("tempo", bpm, alloc);
        doc.AddMember("timeSigUpper", upper, alloc);
        doc.AddMember("timeSigLower", lower, alloc);
        doc.AddMember("duration", endTime, alloc);
        doc.AddMember("dirty", dirty, alloc);
        doc.AddMember("masterGainDb", st.masterGainDb, alloc);
        doc.AddMember("hasNoiseProfile", st.hasNoiseProfile, alloc);
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_project_set_rate(double sample_rate) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || sample_rate <= 0) return false;
        stopStreamAndReset(st);
        ProjectRate::Get(*st.project).SetRate(sample_rate);
        st.markDirty();
        ++st.transportGeneration;
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_project_set_tempo(double bpm) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || bpm < 20.0 || bpm > 400.0) return false;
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
        ts.SetUpperTimeSignature(upper);
        ts.SetLowerTimeSignature(lower);
        st.markDirty();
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
    doc.AddMember("duration", tracks.GetEndTime(), alloc);
    doc.AddMember("masterGainDb", st.masterGainDb, alloc);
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
        if (st.trackColors.find(tid) == st.trackColors.end()) {
            st.trackColors[tid] = (st.nextColorIndex++) % 10;
        }
        rapidjson::Value tObj(rapidjson::kObjectType);
        tObj.AddMember("id", tid, alloc);
        tObj.AddMember("index", orderIdx++, alloc);
        tObj.AddMember("name", jsonStr(wxToUtf8(track->GetName()), alloc), alloc);
        tObj.AddMember("selected", track->GetSelected(), alloc);
        tObj.AddMember("colorIndex", st.trackColors[tid], alloc);

        if (auto* wt = dynamic_cast<WaveTrack*>(track)) {
            tObj.AddMember("kind", jsonStr("wave", alloc), alloc);
            tObj.AddMember("channels", static_cast<int>(wt->NChannels()), alloc);
            tObj.AddMember("sampleRate", wt->GetRate(), alloc);
            tObj.AddMember("gainDb", linearToDb(wt->GetVolume()), alloc);
            tObj.AddMember("pan", wt->GetPan(), alloc);
            tObj.AddMember("mute", wt->GetMute(), alloc);
            tObj.AddMember("solo", wt->GetSolo(), alloc);
            tObj.AddMember("rack", serializeRealtimeRack(RealtimeEffectList::Get(*wt), alloc), alloc);

            rapidjson::Value clipsArr(rapidjson::kArrayType);
            for (const auto& clip : wt->Intervals()) {
                if (!clip) continue;
                int64_t cid = clip->GetId();
                int cColor = st.clipColors.count(cid) ? st.clipColors[cid] : st.trackColors[tid];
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
                cObj.AddMember("version", clip->GetVersion(), alloc);

                // Automation Envelope control points
                rapidjson::Value envArr(rapidjson::kArrayType);
                const auto& env = clip->GetEnvelope();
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

bool au_import_file(const char* path, int64_t target_track_id, double insert_time) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!st.project || !path || !path[0]) return false;

    try {
        TrackHolders newTracks;
        TranslatableString errMsg;
        Tags tags;
        HeadlessImportProgress progress;
        std::optional<LibFileFormats::AcidizerTags> acidTags;
        auto& factory = WaveTrackFactory::Get(*st.project);
        auto wxPath = utf8ToWx(path);
        bool ok = Importer::Get().Import(*st.project, wxPath, &progress, &factory, newTracks, &tags, acidTags, errMsg);
        if (!ok || newTracks.empty()) {
            st.setError(errMsg.isEmpty() ? "Failed to import audio file" : errMsg.translated().toStdString());
            return false;
        }

        // Update project metadata tags if empty
        auto& projTags = Tags::Get(*st.project);
        if (projTags.IsEmpty() && !tags.IsEmpty()) {
            projTags = tags;
        }

        auto& trackList = TrackList::Get(*st.project);
        wxFileName fn(wxPath);
        wxString baseName = fn.GetName();
        double tempo = ProjectTimeSignature::Get(*st.project).GetTempo();

        WaveTrack* targetTrack = target_track_id >= 0 ? st.findWaveTrack(target_track_id) : nullptr;
        for (auto& tr : newTracks) {
            auto wt = std::dynamic_pointer_cast<WaveTrack>(tr);
            if (!wt) continue;
            if (insert_time > 0.0) {
                wt->MoveTo(insert_time);
            }
            for (auto clip : wt->Intervals()) {
                if (clip && clip->GetName().empty()) clip->SetName(baseName);
            }
            if (targetTrack && targetTrack->NChannels() == wt->NChannels()) {
                for (auto clip : wt->Intervals()) {
                    targetTrack->InsertInterval(clip, true);
                }
            } else {
                wt->SetName(baseName);
                trackList.Add(wt);
                DoProjectTempoChange(*wt, tempo);
            }
        }

        st.pushUndo("Imported " + wxToUtf8(fn.GetFullName()), "Import");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_import_raw(const char* path, int channels, double sample_rate, int encoding_bits,
                   bool is_float, bool big_endian, int64_t byte_offset) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path || channels < 1 || channels > 2 || sample_rate <= 0) {
            st.setError("Invalid raw import parameters");
            return false;
        }
        int bytesPerSample = encoding_bits / 8;
        if (bytesPerSample < 1 || bytesPerSample > 4) {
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

        if (totalFramesRead == 0) {
            st.setError("Raw file contains 0 audio frames");
            return false;
        }

        wt->Flush();
        TrackList::Get(*st.project).Add(wt);
        DoProjectTempoChange(*wt, ProjectTimeSignature::Get(*st.project).GetTempo());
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
        auto* lt = LabelTrack::Create(list, wxFileName(wxPath).GetName());
        lt->Import(tf, LabelTrack::FormatForFileName(wxPath));
        st.pushUndo("Imported Labels", "Import Labels");
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_export_formats_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

        rapidjson::Document doc;
        doc.SetArray();
        auto& alloc = doc.GetAllocator();

        for (auto [plugin, formatIndex] : ExportPluginRegistry::Get()) {
            if (!plugin) continue;
            auto info = plugin->GetFormatInfo(formatIndex);
            rapidjson::Value obj(rapidjson::kObjectType);
            obj.AddMember("formatId", jsonStr(wxToUtf8(info.format), alloc), alloc);
            obj.AddMember("description", jsonStr(info.description.translated().toStdString(), alloc), alloc);
            obj.AddMember("maxChannels", static_cast<int>(info.maxChannels), alloc);
            rapidjson::Value exts(rapidjson::kArrayType);
            for (const auto& ext : info.extensions) {
                exts.PushBack(jsonStr(wxToUtf8(ext), alloc), alloc);
            }
            obj.AddMember("extensions", exts, alloc);
            doc.PushBack(obj, alloc);
        }
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("[]"))
}

static std::string makeUniqueExportStem(std::set<std::string>& usedLowerNames, const std::string& rawStem) {
    std::string safe = rawStem;
    for (char& ch : safe) {
        if (ch == '/' || ch == ':' || ch == '\\' || ch == '\0') ch = '_';
    }
    if (safe.empty()) safe = "Export";
    auto toLower = [](std::string s) {
        for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        return s;
    };
    std::string candidate = safe;
    int suffix = 2;
    while (!usedLowerNames.insert(toLower(candidate)).second) {
        candidate = safe + "_" + std::to_string(suffix++);
    }
    return candidate;
}

static bool doExportRange(AudacityProject& project, const char* path, const char* format_id,
                          double sample_rate, int channels, bool use_time_range, bool selected_tracks_only,
                          double t0, double t1) {
    auto& reg = ExportPluginRegistry::Get();
    auto [plugin, fmtIdx] = reg.FindFormat(utf8ToWx(format_id && format_id[0] ? format_id : "WAV"));
    if (!plugin) {
        // Fallback: match by extension
        wxString ext = wxFileName(utf8ToWx(path)).GetExt().Lower();
        for (auto [p, fi] : reg) {
            auto info = p->GetFormatInfo(fi);
            for (const auto& e : info.extensions) {
                if (e.Lower() == ext) { plugin = p; fmtIdx = fi; break; }
            }
            if (plugin) break;
        }
    }
    if (!plugin) {
        EngineState::get().setError("Export format not found");
        return false;
    }

    auto& tracks = TrackList::Get(project);
    double start = use_time_range ? std::max(0.0, t0) : 0.0;
    double end = (use_time_range && t1 > start) ? t1 : tracks.GetEndTime();
    if (end <= start) {
        EngineState::get().setError("Nothing to export (empty timeline)");
        return false;
    }

    double rate = sample_rate > 0 ? sample_rate : ProjectRate::Get(project).GetRate();
    unsigned ch = static_cast<unsigned>(channels > 0 ? channels : 2);
    auto editor = plugin->CreateOptionsEditor(fmtIdx, nullptr);
    ExportProcessor::Parameters params;
    if (editor) {
        params = ExportUtils::ParametersFromEditor(*editor);
    }

    // P0.4 FIX: Apply Master Bus gain consistently to exported audio (restored via RAII guard!)
    struct MasterGainExportGuard {
        std::vector<std::pair<WaveTrack*, float>> saved;
        MasterGainExportGuard(TrackList& list, float masterGainDb) {
            if (std::abs(masterGainDb) > 1e-4f) {
                float factor = dbToLinear(masterGainDb);
                for (WaveTrack* wt : list.Any<WaveTrack>()) {
                    float orig = wt->GetVolume();
                    saved.emplace_back(wt, orig);
                    wt->SetVolume(orig * factor);
                }
            }
        }
        ~MasterGainExportGuard() {
            for (auto& [wt, orig] : saved) {
                if (wt) wt->SetVolume(orig);
            }
        }
    };
    MasterGainExportGuard masterGuard(tracks, EngineState::get().masterGainDb);

    ExportTaskBuilder builder;
    builder.SetFileName(wxFileName(utf8ToWx(path)))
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
    auto res = future.get();
    if (res != ExportResult::Success) {
        EngineState::get().setError("Export failed");
        return false;
    }
    return true;
}

bool au_export_audio_ex(const char* path, const char* format_id, double sample_rate, int channels,
                        bool use_time_range, bool selected_tracks_only, double t0, double t1, const char*) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !path || !path[0]) return false;
        return doExportRange(*st.project, path, format_id, sample_rate, channels,
                             use_time_range, selected_tracks_only, t0, t1);
    } AU_CATCH_ALL_RET(false)
}

bool au_export_audio(const char* path, const char* format_id, double sample_rate, int channels,
                     bool selection_only, double t0, double t1, const char* options_json) {
    // Time-selection export exports ALL unmuted tracks within [t0, t1] (never silently drops unselected tracks!)
    return au_export_audio_ex(path, format_id, sample_rate, channels,
                              selection_only, false, t0, t1, options_json);
}

bool au_export_multiple_by_tracks(const char* dir_path, const char* format_id, double sample_rate, const char*) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !dir_path || !dir_path[0]) return false;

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
            auto info = plugin->GetFormatInfo(fmtIdx);
            if (!info.extensions.empty()) ext = wxToUtf8(info.extensions[0]);
        }

        std::set<std::string> usedNames;
        bool allOk = true;
        int exported = 0;
        int idx = 1;
        for (WaveTrack* wt : tracks.Any<WaveTrack>()) {
            double wtStart = wt->GetStartTime();
            double wtEnd = wt->GetEndTime();
            if (wtEnd <= wtStart) { ++idx; continue; }
            for (Track* t : tracks) t->SetSelected(t == wt);
            std::string rawName = wxToUtf8(wt->GetName());
            if (rawName.empty()) rawName = "Track_" + std::to_string(idx);
            std::string safeName = makeUniqueExportStem(usedNames, rawName);
            std::string outPath = std::string(dir_path) + "/" + safeName + "." + ext;
            if (!doExportRange(*st.project, outPath.c_str(), format_id, sample_rate, static_cast<int>(wt->NChannels()),
                               true, true, wtStart, wtEnd)) {
                allOk = false;
            } else {
                ++exported;
            }
            ++idx;
        }
        if (exported == 0) {
            st.setError("No non-empty audio tracks to export");
            return false;
        }
        return allOk;
    } AU_CATCH_ALL_RET(false)
}

bool au_export_multiple_by_labels(const char* dir_path, const char* format_id, double sample_rate, const char*) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !dir_path || !dir_path[0]) return false;

        auto& tracks = TrackList::Get(*st.project);
        std::string ext = "wav";
        auto [plugin, fmtIdx] = ExportPluginRegistry::Get().FindFormat(utf8ToWx(format_id ? format_id : "WAV"));
        if (plugin) {
            auto info = plugin->GetFormatInfo(fmtIdx);
            if (!info.extensions.empty()) ext = wxToUtf8(info.extensions[0]);
        }

        LabelTrack* lt = nullptr;
        for (LabelTrack* cand : tracks.Any<LabelTrack>()) {
            if (cand->GetNumLabels() > 0) { lt = cand; break; }
        }
        if (!lt || lt->GetNumLabels() == 0) {
            st.setError("No markers/labels found to split export");
            return false;
        }

        double endAll = tracks.GetEndTime();
        std::set<std::string> usedNames;
        bool allOk = true;
        int exported = 0;
        for (int i = 0; i < lt->GetNumLabels(); ++i) {
            const auto* lbl = lt->GetLabel(i);
            if (!lbl) continue;
            double t0 = std::max(0.0, lbl->getT0());
            double t1 = lbl->getT1();
            if (t1 <= t0) {
                t1 = (i + 1 < lt->GetNumLabels() && lt->GetLabel(i + 1)) ? lt->GetLabel(i + 1)->getT0() : endAll;
            }
            if (t1 <= t0) continue;
            std::string rawName = wxToUtf8(lbl->title);
            if (rawName.empty()) rawName = "Marker_" + std::to_string(i + 1);
            std::string safeName = makeUniqueExportStem(usedNames, rawName);
            std::string outPath = std::string(dir_path) + "/" + safeName + "." + ext;
            // Export ALL unmuted tracks in each marker range (selected_tracks_only = false!)
            if (!doExportRange(*st.project, outPath.c_str(), format_id, sample_rate, 2, true, false, t0, t1)) {
                allOk = false;
            } else {
                ++exported;
            }
        }
        if (exported == 0) {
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
        if (!lt) {
            for (LabelTrack* cand : TrackList::Get(*st.project).Any<LabelTrack>()) { lt = cand; break; }
        }
        if (!lt) return false;
        wxTextFile tf;
        wxString wxPath = utf8ToWx(path);
        tf.Create(wxPath);
        lt->Export(tf, LabelTrack::FormatForFileName(wxPath));
        return tf.Write() && tf.Close();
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
        doc.Parse(json);
        if (doc.HasParseError() || !doc.IsObject()) return false;
        auto& tags = Tags::Get(*st.project);
        tags.Clear();
        for (auto it = doc.MemberBegin(); it != doc.MemberEnd(); ++it) {
            if (it->value.IsString()) {
                tags.SetTag(utf8ToWx(it->name.GetString()), utf8ToWx(it->value.GetString()));
            }
        }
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
            ProjectHistory::Get(*st.project).SetStateTo(cur - 1, false);
            st.syncSelectionFromViewInfo();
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
            ProjectHistory::Get(*st.project).SetStateTo(cur + 1, false);
            st.syncSelectionFromViewInfo();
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
        ProjectHistory::Get(*st.project).SetStateTo(static_cast<unsigned int>(state_index), false);
        st.syncSelectionFromViewInfo();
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
        bool ok = st.settingsRaw->importJson(json);
        if (ok) st.settingsRaw->Flush();
        return ok;
    } AU_CATCH_ALL_RET(false)
}

} // extern "C"
