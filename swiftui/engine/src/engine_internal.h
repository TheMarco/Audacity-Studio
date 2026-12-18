#pragma once

#include "audacity_engine.h"

#include <QCoreApplication>
#include <QString>

#include <rapidjson/document.h>
#include <rapidjson/stringbuffer.h>
#include <rapidjson/writer.h>

#include <wx/string.h>
#include <wx/filename.h>
#include <wx/filefn.h>

#include "au3-audio-devices/IMeterSender.h"
#include "au3-basic-ui/BasicUI.h"
#include "au3-components/EffectInterface.h"
#include "au3-effects/Effect.h"
#include "au3-effects/EffectBase.h"
#include "au3-effects/LoadEffects.h"
#include "au3-label-track/LabelTrack.h"
#include "au3-mixer/Envelope.h"
#include "au3-module-manager/PluginManager.h"
#include "au3-preferences/BasicSettings.h"
#include "au3-project/Project.h"
#include "au3-realtime-effects/RealtimeEffectList.h"
#include "au3-realtime-effects/RealtimeEffectState.h"
#include "au3-time-frequency-selection/SelectedRegion.h"
#include "au3-track/Track.h"
#include "au3-wave-track/WaveClip.h"
#include "au3-wave-track/WaveTrack.h"

#include <atomic>
#include <cmath>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace au_studio {

// ============================================================================
// String & JSON Helpers
// ============================================================================

inline std::string wxToUtf8(const wxString& s) {
    auto utf8 = s.ToUTF8();
    if (!utf8.data()) return {};
    return std::string(utf8.data(), utf8.length());
}

inline wxString utf8ToWx(const char* s) {
    if (!s) return {};
    return wxString::FromUTF8(s);
}

inline wxString utf8ToWx(const std::string& s) {
    return wxString::FromUTF8(s.c_str(), s.size());
}

inline char* dupCString(const std::string& s) {
    char* out = static_cast<char*>(std::malloc(s.size() + 1));
    if (out) {
        std::memcpy(out, s.c_str(), s.size() + 1);
    }
    return out;
}

inline char* jsonToCString(const rapidjson::Document& doc) {
    rapidjson::StringBuffer sb;
    rapidjson::Writer<rapidjson::StringBuffer> writer(sb);
    doc.Accept(writer);
    return dupCString(std::string(sb.GetString(), sb.GetSize()));
}

inline rapidjson::Value jsonStr(const std::string& s, rapidjson::Document::AllocatorType& alloc) {
    rapidjson::Value v;
    v.SetString(s.c_str(), static_cast<rapidjson::SizeType>(s.size()), alloc);
    return v;
}

inline float linearToDb(float lin) {
    if (lin <= 1e-6f) return -120.0f;
    return 20.0f * std::log10(lin);
}

inline float dbToLinear(float db) {
    if (db <= -119.5f) return 0.0f;
    return std::pow(10.0f, db / 20.0f);
}

// ============================================================================
// Real-Time Meter + Scope Ring Buffer (fed directly from AU3 AudioIO)
// ============================================================================

struct ChannelMeterValues {
    float peakL = -120.0f;
    float peakR = -120.0f;
    float rmsL = -120.0f;
    float rmsR = -120.0f;
    bool clipped = false;
};

class EngineMeterSender final : public IMeterSender {
public:
    static constexpr size_t kScopeCapacity = 8192;

    EngineMeterSender() {
        m_scopeL.assign(kScopeCapacity, 0.0f);
        m_scopeR.assign(kScopeCapacity, 0.0f);
    }

    void push(uint8_t channel, const InterleavedSampleData& data, const std::optional<TrackId>& trackId) override;
    void start(double sampleRate) override;
    void stop() override;

    ChannelMeterValues pollMaster();
    std::map<int64_t, ChannelMeterValues> pollTracks();
    int readScopeSamples(float* outL, float* outR, int maxFrames);

private:
    std::mutex m_mutex;
    ChannelMeterValues m_master{};
    std::map<int64_t, ChannelMeterValues> m_tracks;
    std::vector<float> m_scopeL;
    std::vector<float> m_scopeR;
    size_t m_scopeWritePos = 0;
    size_t m_scopeAvailable = 0;
    double m_sampleRate = 44100.0;
};

// ============================================================================
// Headless BasicUI + JSON-Backed BasicSettings
// ============================================================================

class EngineBasicUI final : public BasicUI::Services {
public:
    void DoCallAfter(const BasicUI::Action& action) override;
    void DoYield() override;
    void DoShowErrorDialog(const BasicUI::WindowPlacement&, const TranslatableString& dlogTitle,
                           const TranslatableString& message, const ManualPageID&,
                           const BasicUI::ErrorDialogOptions&) override;
    BasicUI::MessageBoxResult DoMessageBox(const TranslatableString& message, BasicUI::MessageBoxOptions options) override;
    std::unique_ptr<BasicUI::ProgressDialog> DoMakeProgress(
        const TranslatableString& title, const TranslatableString& message,
        unsigned flag, const TranslatableString& remainingLabelText) override;
    std::unique_ptr<BasicUI::GenericProgressDialog> DoMakeGenericProgress(
        const BasicUI::WindowPlacement&, const TranslatableString&, const TranslatableString&, int) override;
    int DoMultiDialog(const TranslatableString&, const TranslatableString&, const TranslatableStrings&,
                      const ManualPageID&, const TranslatableString&, bool) override;
    bool DoOpenInDefaultBrowser(const wxString& url) override;
    std::unique_ptr<BasicUI::WindowPlacement> DoFindFocus() override;
    void DoSetFocus(const BasicUI::WindowPlacement&) override;
    bool IsUsingRtlLayout() const override { return false; }
    bool IsUiThread() const override;

    void drainDeferredActions();

private:
    std::mutex m_actionMutex;
    std::deque<BasicUI::Action> m_pendingActions;
};

class EngineSettings final : public audacity::BasicSettings {
public:
    explicit EngineSettings(const std::string& filePath);
    ~EngineSettings() override;

    wxString GetGroup() const override;
    wxArrayString GetChildGroups() const override;
    wxArrayString GetChildKeys() const override;
    bool HasEntry(const wxString& key) const override;
    bool HasGroup(const wxString& key) const override;
    bool Remove(const wxString& key) override;
    void Clear() override;

    bool Read(const wxString& key, bool* value) const override;
    bool Read(const wxString& key, int* value) const override;
    bool Read(const wxString& key, long* value) const override;
    bool Read(const wxString& key, long long* value) const override;
    bool Read(const wxString& key, double* value) const override;
    bool Read(const wxString& key, wxString* value) const override;

    bool Write(const wxString& key, bool value) override;
    bool Write(const wxString& key, int value) override;
    bool Write(const wxString& key, long value) override;
    bool Write(const wxString& key, long long value) override;
    bool Write(const wxString& key, double value) override;
    bool Write(const wxString& key, const wxString& value) override;

    bool Flush() noexcept override;

    std::string exportAllJson() const;
    bool importJson(const std::string& json);

protected:
    void DoBeginGroup(const wxString& prefix) override;
    void DoEndGroup() noexcept override;

private:
    std::string fullKey(const wxString& key) const;
    void loadFromDisk();

    mutable std::mutex m_mutex;
    std::string m_filePath;
    std::vector<std::string> m_groupStack;
    std::map<std::string, std::string> m_entries;
};

// ============================================================================
// Engine Global State
// ============================================================================

struct RegisteredEffectEntry {
    std::string id;
    std::string name;
    std::string vendor;
    std::string family;     // "Audacity", "AudioUnit", "VST3", "Nyquist"
    std::string category;   // "Amplitude & Compression", "EQ & Filter", etc.
    int effectType = 0;     // 0=None, 1=Generate, 2=Process, 3=Analyze, 4=Tool
    bool realtime = false;
    bool supportsSpectral = false;
    bool hasNativeUI = false;
    std::string pluginPath;
    std::shared_ptr<EffectPlugin> plugin;
    EffectSettings settings;
};

struct EngineState {
    bool initialized = false;
    std::string resourcesDir;
    std::string dataDir;
    std::string lastError;
    std::string currentProjectPath;

    // QtCore instance (no GUI!) for QCoreApplication::translate & QtNetwork
    int qtArgc = 1;
    char qtArg0[32] = "AudacityStudio";
    char* qtArgv[2] = { qtArg0, nullptr };
    std::unique_ptr<QCoreApplication> qtApp;

    std::unique_ptr<EngineBasicUI> basicUI;
    EngineSettings* settingsRaw = nullptr; // owned by Prefs

    std::shared_ptr<AudacityProject> project;
    std::shared_ptr<EngineMeterSender> playbackMeter;
    std::shared_ptr<EngineMeterSender> captureMeter;

    // Track visual metadata (color index per trackId, clip color index per clipId)
    std::unordered_map<int64_t, int> trackColors;
    std::unordered_map<int64_t, int> clipColors;
    int nextColorIndex = 0;

    // Selection (mirrors ViewInfo::selectedRegion)
    double selT0 = 0.0;
    double selT1 = 0.0;
    double selF0 = -1.0;
    double selF1 = -1.0;

    // Transport / master state
    float masterGainDb = 0.0f;
    double playbackSpeed = 1.0;
    bool loopEnabled = false;
    double loopStart = 0.0;
    double loopEnd = 0.0;
    double playheadFallback = 0.0;
    int activeStreamToken = -1;
    bool isRecording = false;
    std::vector<std::shared_ptr<WaveTrack>> recordingTracks;

    // Internal clipboard (cloned tracks)
    std::vector<Track::Holder> clipboardTracks;
    double clipboardDuration = 0.0;

    // Effects registry (Built-in + AudioUnit + VST3 + Nyquist)
    std::unique_ptr<BuiltinEffectsModule> builtinModule;
    std::vector<std::string> effectOrder;
    std::unordered_map<std::string, std::shared_ptr<RegisteredEffectEntry>> effects;

    // Persistent Noise Reduction instance (stores captured noise profile across calls!)
    std::shared_ptr<EffectPlugin> noiseReductionEffect;
    EffectSettings noiseReductionSettings;
    bool hasNoiseProfile = false;

    std::recursive_mutex apiMutex;

    static EngineState& get();
    ~EngineState() { if (initialized) au_engine_shutdown(); }
    void setError(const std::string& msg);
    WaveTrack* findWaveTrack(int64_t trackId);
    LabelTrack* findLabelTrack(int64_t trackId);
    Track* findTrack(int64_t trackId);
    std::shared_ptr<WaveClip> findClip(WaveTrack* track, int64_t clipId);
    void pushUndo(const std::string& description, const std::string& shortDesc);
};

// Internal cross-TU functions
void registerAllBuiltinAndExternalEffects(EngineState& state);
void initializePluginProviders(EngineState& state);
void shutdownPluginProviders();
EffectPlugin* resolveEffectById(EngineState& state, const std::string& id);
EffectSettings* resolveEffectSettings(EngineState& state, const std::string& id);
std::string serializeEffectParamsJson(EffectPlugin* plugin, const EffectSettings& settings, const std::string& family);
bool applyJsonParamsToEffect(EffectPlugin* plugin, EffectSettings& settings, const std::string& family, const std::string& json);
void ensureProjectOpen(EngineState& state, double sampleRate);

} // namespace au_studio
