#pragma once

#include "audacity_engine.h"
#include "loudness_bs1770.h"
#include "scope_buffer.h"

#include <QCoreApplication>
#include <QLockFile>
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
#include <optional>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

namespace au_studio {

// AU3's WaveTrack XML reader accepts rates in this range.
inline bool validSampleRate(double rate) {
    return rate >= 1.0 && rate <= 1000000.0;
}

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
    uint64_t scopePosition() const noexcept { return m_scope.position(); }

private:
    AtomicMeterSlot m_master{};
    AtomicMeterSlot m_trackSlots[kMaxTrackSlots]{};
    std::atomic<int> m_trackSlotCount{ 0 };

    ScopeBuffer m_scope;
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
    bool importJson(const std::string& json, bool persist = false);
    bool applyEntries(const rapidjson::Value& entries, bool persist);

protected:
    void DoBeginGroup(const wxString& prefix) override;
    void DoEndGroup() noexcept override;

private:
    std::string fullKey(const wxString& key) const;
    void loadFromDisk();
    bool saveEntries(const std::map<std::string, std::string>& entries) const;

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

struct ClipReadCursor;
class RecordingWriter;

struct EngineState {
    bool initialized = false;
    std::string resourcesDir;
    std::string dataDir;
    // Background file analysis and editor commands report errors independently.
    static thread_local std::string lastError;
    std::string currentProjectPath;

    // QtCore instance (no GUI!) for QCoreApplication::translate & QtNetwork
    int qtArgc = 1;
    char qtArg0[32] = "AudacityStudio";
    char* qtArgv[2] = { qtArg0, nullptr };
    std::unique_ptr<QCoreApplication> qtApp;
    // Inactive documents own their databases and locks. Only the current
    // project can use AudioIO, capture devices and the playback clock.
    struct Document {
        int64_t id = 0;
        std::shared_ptr<AudacityProject> project;
        std::unique_ptr<QLockFile> lock;
        std::string path;
        int nextColor = 0;
        double t0 = 0, t1 = 0, f0 = -1, f1 = -1, speed = 1, start = 0, end = 0, cursor = 0;
        bool loop = false;
    };
    int64_t documentId = 1, lastDocumentId = 1;
    std::vector<Document> documents;
    void exchangeDocument(Document& document);
    void prepareDocumentChange();
    std::unique_ptr<QLockFile> projectLock;

    std::unique_ptr<EngineBasicUI> basicUI;
    EngineSettings* settingsRaw = nullptr; // owned by Prefs

    std::shared_ptr<AudacityProject> project;
    std::shared_ptr<EngineMeterSender> playbackMeter;
    std::shared_ptr<EngineMeterSender> captureMeter;

    // Live ITU-R BS.1770-4 / EBU R128 loudness & 4x True Peak meter (fed lock-free from playbackMeter)
    LoudnessMeterBS1770 liveLoudness;
    uint64_t liveLoudnessCursor = 0;
    bool liveLoudnessIncomplete = false;
    std::vector<float> liveLoudnessScratchL;
    std::vector<float> liveLoudnessScratchR;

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
    void setBuses(std::string value);
    std::string picture() const;
    void setPicture(std::string value);
    float masterGainDb() const;
    void setMasterGainDb(float gain);
    void syncMasterGain() const;
    double playbackSpeed = 1.0;
    bool clickEnabled = false, clickRecordOnly = true;
    unsigned countInBars = 0;
    double clickLevelDb = -18.;
    double shuttle = 0.;
    double monitoredPictureEnd = 0.;
    bool loopEnabled = false;
    double loopStart = 0.0;
    double loopEnd = 0.0;
    double playheadFallback = 0.0;
    std::optional<double> previewReturnTime;
    int activeStreamToken = -1;
    bool recordingInterrupted = false;
    double firstRecordingDropout = -1;
    struct Punch {
        AUPunchSpec spec;
        int rate;
        int64_t lead, frames, tail, offset;
        int64_t length() const { return lead + frames * spec.passes + tail; }
        double start() const { return spec.from - double(lead) / rate; }
        double end() const { return start() + double(length()) / rate; }
        bool archived = false;
    };
    struct RecordingTarget {
        std::shared_ptr<WaveTrack> track;
        std::shared_ptr<WaveClip> clip;
        bool createdTrack;
        std::shared_ptr<RecordingWriter> writer{};
    };
    struct RecordingTake : RecordingTarget {
        std::vector<RecordingTarget> others;
        std::optional<Punch> punch;
        template<class F> void each(F&& action) {
            action(static_cast<RecordingTarget&>(*this));
            for (auto& item : others) action(item);
        }
        bool anyWriterFailed() const;
        bool pendingEdits = false;
        bool writeFailed = false;
        using Clock = std::chrono::steady_clock;
        Clock::time_point lastInput = Clock::now();
        unsigned inputBlocks = 0;
        bool inputStalled(unsigned blocks, bool paused, Clock::time_point now) {
            // Count accepted buffers, including silence. Never use the output
            // playhead for this since a backing track can keep it moving.
            if (paused || blocks != inputBlocks) {
                lastInput = now;
                inputBlocks = blocks;
                return false;
            }
            return now - lastInput >= std::chrono::seconds(blocks ? 3 : 10);
        }
    };
    std::optional<RecordingTake> recordingTake;
    bool hasPendingRecording() const { return recordingTake && recordingTake->writeFailed; }
    bool prepareRecordingTake(double start, bool newTrack, int channels, int64_t targetId);
    bool prepareRecordingInputs(double start, const AURecordingInput* inputs, int count,
                                std::vector<size_t>& sources);
    void preparePunch(AUPunchSpec spec, std::vector<size_t>& sources);
    void archivePunch();
    std::shared_ptr<const WaveTrack> punchGuide(const WaveTrack& source) const;
    bool punchComplete = false;
    void finishRecordingTake(bool commit);
    std::optional<PlaybackClockTarget> playbackClockTarget;
    unsigned long long consumedSamplesSoFar = 0;
    uint64_t transportGeneration = 0;
    // Retain WaveTrack shared_ptrs for the duration of active playback so StretchingSequence's
    // `const PlayableSequence& mSequence` reference can NEVER dangle!
    std::vector<std::shared_ptr<const WaveTrack>> retainedPlaybackTracks;
    // Keep at most one in-progress pitch processor between staging blocks.
    std::shared_ptr<ClipReadCursor> clipReader;

    // Sample blocks share the current database until we leave that project.
    std::shared_ptr<AudacityProject> clipboardProject;
    void detachClipboard();
    void clearClipboard();
    std::vector<Track::Holder> clipboardTracks;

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
    void pushMixerUndo(const std::string& control, int64_t trackId);
    void restoreHistory(unsigned int index);
    void resetRecoveryTimer(bool pending = false);
    bool recoveryWriteFailed() const;
    void flushPendingRecovery();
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
// Applies a step inside a caller-owned history transaction using fresh settings.
bool applyLoudnessStep(EngineState& state, const std::string& id, const std::string& params,
                     const std::vector<int64_t>& tracks, double t0, double t1);
void ensureProjectOpen(EngineState& state, double sampleRate, bool keep = false);
void closeProject(EngineState& state);
std::string uniqueExportPath(std::set<std::string>& usedLowerNames, const std::string& rawStem,
                             const std::string& dir, const std::string& ext);
void initializeTrackTempo(AudacityProject& project);
TrackListHolder& savedTracks(AudacityProject& project);
bool setTrackColor(Track& track, int color);
int trackColor(Track& track, int fallback);
void requireStoppedRecording(const EngineState& state);
void stopStreamAndReset(EngineState& state);
double studioEndTime(const TrackList& tracks);
using OutputEnds = std::unordered_map<int64_t,double>;
OutputEnds routedOutputEnds(const TrackList& tracks);
void installStudioInserts();
bool validStudioInserts(const std::string& json, double rate);
void installStudioRouting();
std::string projectBuses(const AudacityProject& project);
std::shared_ptr<AudacityProject> templateSettings(AudacityProject& project);
bool previewTrackChanges(double from, double until, const std::function<void(int64_t, WaveTrack&)>& edit);
void finishRecordingAndStop(EngineState& state);
void appendEffectMessage(const std::string& msg);
const std::string& getLastEffectMessage();
void clearLastEffectMessage();

} // namespace au_studio
