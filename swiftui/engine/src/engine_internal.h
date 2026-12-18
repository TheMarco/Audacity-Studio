#pragma once

#include "audacity_engine.h"
#include "loudness_bs1770.h"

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
#include "au3-exceptions/AudacityException.h"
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
// Lock-Free Real-Time Meter + Aligned Stereo Scope Ring Buffer
// ZERO mutexes and ZERO heap allocations on the CoreAudio callback thread!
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
    static constexpr size_t kScopeCapacity = 32768; // power of 2 (~682ms @ 48kHz for zero-drop LUFS polling)
    static constexpr size_t kScopeMask = kScopeCapacity - 1;
    static constexpr size_t kMaxTrackSlots = AU_MAX_TRACK_METERS;

    struct AtomicMeterSlot {
        std::atomic<int64_t> trackId{ -1 };
        std::atomic<float> peakL{ -120.0f };
        std::atomic<float> peakR{ -120.0f };
        std::atomic<float> rmsL{ -120.0f };
        std::atomic<float> rmsR{ -120.0f };
        std::atomic<uint32_t> flags{ 0 }; // bit0=clipped, bit1=isStereo

        void resetValues() noexcept {
            peakL.store(-120.0f, std::memory_order_relaxed);
            peakR.store(-120.0f, std::memory_order_relaxed);
            rmsL.store(-120.0f, std::memory_order_relaxed);
            rmsR.store(-120.0f, std::memory_order_relaxed);
            uint32_t f = flags.load(std::memory_order_relaxed);
            flags.store(f & 2u, std::memory_order_relaxed);
        }

        static void atomicMax(std::atomic<float>& dst, float v) noexcept {
            float cur = dst.load(std::memory_order_relaxed);
            while (v > cur && !dst.compare_exchange_weak(cur, v, std::memory_order_relaxed)) {}
        }

        ChannelMeterValues consume() noexcept {
            ChannelMeterValues out;
            out.peakL = peakL.exchange(-120.0f, std::memory_order_relaxed);
            out.peakR = peakR.exchange(-120.0f, std::memory_order_relaxed);
            out.rmsL  = rmsL.exchange(-120.0f, std::memory_order_relaxed);
            out.rmsR  = rmsR.exchange(-120.0f, std::memory_order_relaxed);
            uint32_t f = flags.fetch_and(2u, std::memory_order_relaxed);
            out.clipped = (f & 1u) != 0;
            bool isStereo = (f & 2u) != 0;
            if (!isStereo && out.peakR <= -119.5f && out.peakL > -119.5f) {
                out.peakR = out.peakL;
                out.rmsR  = out.rmsL;
            }
            return out;
        }
    };

    EngineMeterSender() {
        m_scopeL.assign(kScopeCapacity, 0.0f);
        m_scopeR.assign(kScopeCapacity, 0.0f);
        m_pendingL.assign(kScopeCapacity, 0.0f);
    }

    // Call from main thread BEFORE AudioIO::StartStream to pre-register track IDs & channel counts!
    void prepareTracks(const std::vector<std::pair<int64_t, bool>>& trackStereoList);

    void push(uint8_t channel, const InterleavedSampleData& data, const std::optional<TrackId>& trackId) override;
    void start(double sampleRate) override;
    void stop() override;

    ChannelMeterValues pollMaster();
    std::map<int64_t, ChannelMeterValues> pollTracks();
    int pollTracksFast(AUTrackMeterData* outTracks, int maxTracks);
    int readScopeSamples(float* outL, float* outR, int maxFrames);
    size_t drainNewScopeSamples(uint64_t& cursor, std::vector<float>& outL, std::vector<float>& outR, double& outSampleRate);
    double currentSampleRate() const noexcept { return m_sampleRate.load(std::memory_order_relaxed); }

private:
    AtomicMeterSlot m_master{};
    AtomicMeterSlot m_trackSlots[kMaxTrackSlots]{};
    std::atomic<int> m_trackSlotCount{ 0 };

    // Lock-free SPSC aligned stereo scope ring:
    // Channel 0 stages L into m_pendingL; Channel 1 commits BOTH L+R atomically into m_scopeL/R
    // (or mono commits immediately), guaranteeing L & R are ALWAYS from the exact same callback!
    std::vector<float> m_scopeL;
    std::vector<float> m_scopeR;
    std::vector<float> m_pendingL;
    size_t m_pendingLFrames = 0;
    std::atomic<uint64_t> m_scopeCommitted{ 0 };
    std::atomic<double> m_sampleRate{ 48000.0 };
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

    // Live ITU-R BS.1770-4 / EBU R128 loudness & 4x True Peak meter (fed lock-free from playbackMeter)
    LoudnessMeterBS1770 liveLoudness;
    uint64_t liveLoudnessCursor = 0;
    std::vector<float> liveLoudnessScratchL;
    std::vector<float> liveLoudnessScratchR;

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
    struct PlaybackClockTarget {
        std::chrono::steady_clock::time_point time;
        unsigned long long consumedSamples = 0;
    };
    float masterGainDb = 0.0f;
    double playbackSpeed = 1.0;
    bool loopEnabled = false;
    double loopStart = 0.0;
    double loopEnd = 0.0;
    double playheadFallback = 0.0;
    int activeStreamToken = -1;
    bool isRecording = false;
    std::optional<PlaybackClockTarget> playbackClockTarget;
    unsigned long long consumedSamplesSoFar = 0;
    uint64_t transportGeneration = 0;
    // Anti-double-jump seek guard while PortAudio commits SeekStream asynchronously
    double pendingSeekTarget = -1.0;
    std::chrono::steady_clock::time_point pendingSeekUntil{};
    std::vector<std::shared_ptr<WaveTrack>> recordingTracks;
    // Retain WaveTrack shared_ptrs for the duration of active playback so StretchingSequence's
    // `const PlayableSequence& mSequence` reference can NEVER dangle!
    std::vector<std::shared_ptr<const WaveTrack>> retainedPlaybackTracks;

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
    void markDirty();
    void collapseSelectionAt(double t);
    void syncSelectionFromViewInfo();
};

// Exception safety guard for ALL extern "C" entrypoints (prevents std::terminate across C ABI!)
#define AU_CATCH_ALL_RET(retVal) \
    catch (const MessageBoxException& e) { \
        au_studio::EngineState::get().setError(e.ErrorMessage().translated().toStdString()); \
        return (retVal); \
    } catch (const AudacityException&) { \
        au_studio::EngineState::get().setError("Audacity engine operation failed"); \
        return (retVal); \
    } catch (const std::exception& e) { \
        au_studio::EngineState::get().setError(e.what()); \
        return (retVal); \
    } catch (...) { \
        au_studio::EngineState::get().setError("Unexpected internal engine error"); \
        return (retVal); \
    }

#define AU_CATCH_ALL_VOID() \
    catch (const MessageBoxException& e) { \
        au_studio::EngineState::get().setError(e.ErrorMessage().translated().toStdString()); \
    } catch (const AudacityException&) { \
        au_studio::EngineState::get().setError("Audacity engine operation failed"); \
    } catch (const std::exception& e) { \
        au_studio::EngineState::get().setError(e.what()); \
    } catch (...) { \
        au_studio::EngineState::get().setError("Unexpected internal engine error"); \
    }

// Internal cross-TU functions
void registerAllBuiltinAndExternalEffects(EngineState& state);
void initializePluginProviders(EngineState& state);
void shutdownPluginProviders();
EffectPlugin* resolveEffectById(EngineState& state, const std::string& id);
EffectSettings* resolveEffectSettings(EngineState& state, const std::string& id);
std::string serializeEffectParamsJson(EffectPlugin* plugin, const EffectSettings& settings, const std::string& family);
bool applyJsonParamsToEffect(EffectPlugin* plugin, EffectSettings& settings, const std::string& family, const std::string& json);
void ensureProjectOpen(EngineState& state, double sampleRate);
void stopStreamAndReset(EngineState& state);
void appendNyquistMessage(const std::string& msg);
const std::string& getLastEffectMessage();
void clearLastEffectMessage();

} // namespace au_studio
