#include "engine_internal.h"
#include "engine_edit.h"

#include <cstring>
#include <limits>
#include <type_traits>
#include "au3-project-history/ProjectHistory.h"

#include "au3-audio-io/AudioIO.h"
#ifdef __APPLE__
#include "au3-audio-unit/AudioUnitEffectBase.h"
#include "au3-audio-unit/AudioUnitEffectsModule.h"
#include "au3-audio-unit/AudioUnitInstance.h"
#include "au3-audio-unit/AudioUnitWrapper.h"
#endif
#include "au3-builtin-effects/AutoDuckBase.h"
#include "au3-builtin-effects/ChangeSpeedBase.h"
#include "au3-builtin-effects/ChangeTempoBase.h"
#include "au3-builtin-effects/DistortionBase.h"
#include "au3-builtin-effects/EchoBase.h"
#include "au3-builtin-effects/FindClippingBase.h"
#include "au3-builtin-effects/LegacyCompressorBase.h"
#include "au3-builtin-effects/PhaserBase.h"
#include "au3-builtin-effects/RepeatBase.h"
#include "au3-builtin-effects/ScienFilterBase.h"
#include "au3-builtin-effects/WahWahBase.h"
#include "au3-components/EffectAutomationParameters.h"
#include "au3-components/EffectInterface.h"
#include "au3-components/SettingsVisitor.h"
#include "au3-effects/Effect.h"
#include "au3-effects/EffectBase.h"
#include "au3-effects/EffectManager.h"
#include "au3-effects/LoadEffects.h"
#include "au3-module-manager/IEffectIdResolver.h"
#include "au3-module-manager/PluginManager.h"
#include "au3-nyquist-effects/LoadNyquist.h"
#include "au3-nyquist-effects/NyquistBase.h"
#include "au3-project-file-io/ProjectFileIO.h"
#include "au3-project-history/UndoManager.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-realtime-effects/RealtimeEffectList.h"
#include "au3-realtime-effects/RealtimeEffectManager.h"
#include "au3-realtime-effects/RealtimeEffectState.h"
#include "au3-time-frequency-selection/ViewInfo.h"
#include "au3-vst3/VST3EffectBase.h"
#include "au3-vst3/VST3EffectsModule.h"
#include "au3-vst3/VST3Instance.h"
#include "au3-vst3/VST3ParameterExtraction.h"
#include "au3-vst3/VST3Wrapper.h"

// All AU4 builtin_collection pure-C++ DSP effects
#include "amplify/amplifyeffect.h"
#include "basstreble/basstrebleeffect.h"
#include "changepitch/changepitcheffect.h"
#include "clickremoval/clickremovaleffect.h"
#include "common/generatoreffect.h"
#include "dtmfgen/dtmfgenerator.h"
#include "dynamics/compressor/compressoreffect.h"
#include "dynamics/limiter/limitereffect.h"
#include "fade/fadeeffect.h"
#include "filtercurveeq/filtercurveeq.h"
#include "graphiceq/graphiceq.h"
#include "invert/inverteffect.h"
#include "loudness/normalizeloudnesseffect.h"
#include "noisegen/noisegenerator.h"
#include "noisereduction/noisereductioneffect.h"
#include "normalize/normalizeeffect.h"
#include "paulstretch/paulstretcheffect.h"
#include "removedcoffset/removedcoffseteffect.h"
#include "repair/repaireffect.h"
#include "reverb/reverbeffect.h"
#include "reverse/reverseeffect.h"
#include "silencegen/silencegenerator.h"
#include "slidingstretch/slidingstretcheffect.h"
#include "tonegen/chirpeffect.h"
#include "tonegen/toneeffect.h"
#include "truncatesilence/truncatesilenceeffect.h"

#include <QDir>
#include <cstring>
#include <QFileInfo>
#include <algorithm>
#include <set>
#include <sstream>

namespace au_studio {

namespace {

// ============================================================================
// Category Mapping (Audition-style clean studio categories)
// ============================================================================

// AU3 also has EffectTypeHidden. Map explicitly to the Studio catalog
// values used by Generate, Effects, Analyze, and the macro editor.
int studioEffectType(EffectType type) {
    switch (type) {
        case EffectTypeGenerate: return 1;
        case EffectTypeProcess: return 2;
        case EffectTypeAnalyze: return 3;
        case EffectTypeTool: return 4;
        default: return 0;
    }
}

std::string categoryForGroup(EffectGroup g, EffectType t) {
    if (t == EffectTypeGenerate) return "Generate";
    if (t == EffectTypeAnalyze) return "Analyze";
    if (t == EffectTypeTool) return "Tools";
    switch (g) {
        case EffectGroup::VolumeAndCompression: return "Amplitude & Compression";
        case EffectGroup::Fading: return "Fades";
        case EffectGroup::PitchAndTempo: return "Pitch & Time";
        case EffectGroup::EqAndFilters: return "EQ & Filter";
        case EffectGroup::NoiseRemovalAndRepair: return "Noise Reduction & Restoration";
        case EffectGroup::DelayAndReverb: return "Delay & Reverb";
        case EffectGroup::DistortionAndModulation: return "Modulation & Distortion";
        case EffectGroup::Special: return "Special";
        case EffectGroup::SpectralTools: return "Spectral Editing";
        default: return "Effects";
    }
}

// ============================================================================
// SettingsVisitor <-> JSON Introspection (automatic UI schema for ALL effects!)
// ============================================================================

// wxConfig's int reader asserts at INT_MAX when effects reload their
// parameters (including the Repeat count) from CommandParameters.
static constexpr int maxConfigInt = std::numeric_limits<int>::max() - 1;

class JsonSchemaVisitor final : public ConstSettingsVisitor {
public:
    explicit JsonSchemaVisitor(rapidjson::Document::AllocatorType& a)
        : alloc(a), params(rapidjson::kArrayType) {}

    void Define(bool var, const wxChar* key, bool vdef, bool, bool, bool) override {
        rapidjson::Value p(rapidjson::kObjectType);
        p.AddMember("key", jsonStr(wxToUtf8(wxString(key)), alloc), alloc);
        p.AddMember("type", jsonStr("bool", alloc), alloc);
        p.AddMember("value", var, alloc);
        p.AddMember("default", vdef, alloc);
        params.PushBack(p, alloc);
    }
    void Define(size_t var, const wxChar* key, int vdef, int vmin, int vmax, int vscl) override {
        addInt(key, static_cast<int>(var), vdef, vmin, vmax, vscl);
    }
    void Define(int var, const wxChar* key, int vdef, int vmin, int vmax, int vscl) override {
        addInt(key, var, vdef, vmin, vmax, vscl);
    }
    void Define(float var, const wxChar* key, float vdef, float vmin, float vmax, float vscl) override {
        addDouble(key, var, vdef, vmin, vmax, vscl);
    }
    void Define(double var, const wxChar* key, float vdef, float vmin, float vmax, float vscl) override {
        addDouble(key, var, vdef, vmin, vmax, vscl);
    }
    void Define(double var, const wxChar* key, double vdef, double vmin, double vmax, double vscl) override {
        addDouble(key, var, vdef, vmin, vmax, vscl);
    }
    void Define(const wxString& var, const wxChar* key, wxString vdef, wxString, wxString, wxString) override {
        rapidjson::Value p(rapidjson::kObjectType);
        p.AddMember("key", jsonStr(wxToUtf8(wxString(key)), alloc), alloc);
        p.AddMember("type", jsonStr("string", alloc), alloc);
        p.AddMember("value", jsonStr(wxToUtf8(var), alloc), alloc);
        p.AddMember("default", jsonStr(wxToUtf8(vdef), alloc), alloc);
        params.PushBack(p, alloc);
    }
    void DefineEnum(int var, const wxChar* key, int vdef, const EnumValueSymbol strings[], size_t nStrings) override {
        rapidjson::Value p(rapidjson::kObjectType);
        p.AddMember("key", jsonStr(wxToUtf8(wxString(key)), alloc), alloc);
        p.AddMember("type", jsonStr("enum", alloc), alloc);
        p.AddMember("value", var, alloc);
        p.AddMember("default", vdef, alloc);
        rapidjson::Value opts(rapidjson::kArrayType);
        for (size_t i = 0; i < nStrings; ++i) {
            opts.PushBack(jsonStr(wxToUtf8(strings[i].StrippedTranslation()), alloc), alloc);
        }
        p.AddMember("options", opts, alloc);
        params.PushBack(p, alloc);
    }

    rapidjson::Document::AllocatorType& alloc;
    rapidjson::Value params;

private:
    void addInt(const wxChar* key, int var, int vdef, int vmin, int vmax, int vscl) {
        rapidjson::Value p(rapidjson::kObjectType);
        p.AddMember("key", jsonStr(wxToUtf8(wxString(key)), alloc), alloc);
        p.AddMember("type", jsonStr("int", alloc), alloc);
        p.AddMember("value", var, alloc);
        p.AddMember("default", vdef, alloc);
        p.AddMember("min", vmin, alloc);
        p.AddMember("max", std::min(vmax, maxConfigInt), alloc);
        if (vmax > 1000000) p.AddMember("numericText", true, alloc);
        p.AddMember("step", vscl > 0 ? vscl : 1, alloc);
        params.PushBack(p, alloc);
    }
    void addDouble(const wxChar* key, double var, double vdef, double vmin, double vmax, double vscl) {
        rapidjson::Value p(rapidjson::kObjectType);
        p.AddMember("key", jsonStr(wxToUtf8(wxString(key)), alloc), alloc);
        p.AddMember("type", jsonStr("double", alloc), alloc);
        p.AddMember("value", std::isfinite(var) ? var : vdef, alloc);
        p.AddMember("default", std::isfinite(vdef) ? vdef : 0.0, alloc);
        p.AddMember("min", std::isfinite(vmin) ? vmin : -100.0, alloc);
        p.AddMember("max", std::isfinite(vmax) ? vmax : 100.0, alloc);
        p.AddMember("step", (std::isfinite(vscl) && vscl > 0) ? vscl : 0.1, alloc);
        params.PushBack(p, alloc);
    }
};

// JSON encoders can send the same integer as 8 or 8.0. Never use
// RapidJSON GetInt() on an arbitrary number, or silently skip invalid keys.
class JsonApplyVisitor final : public SettingsVisitor {
public:
    JsonApplyVisitor(const rapidjson::Document& d, bool write) : doc(d), write(write) {}

    bool complete() const { return valid && matched == doc.MemberCount(); }

    void Define(bool& var, const wxChar* key, bool, bool, bool, bool) override {
        if (const auto* v = lookup(key)) {
            if (!v->IsBool()) valid = false;
            else if (write) var = v->GetBool();
        }
    }
    void Define(size_t& var, const wxChar* key, int, int low, int high, int) override {
        number(var, key, std::max(0, low), std::min(high, maxConfigInt));
    }
    void Define(int& var, const wxChar* key, int, int low, int high, int) override {
        number(var, key, low, std::min(high, maxConfigInt));
    }
    void Define(float& var, const wxChar* key, float, float low, float high, float) override {
        number(var, key, low, high);
    }
    void Define(double& var, const wxChar* key, float, float low, float high, float) override {
        number(var, key, low, high);
    }
    void Define(double& var, const wxChar* key, double, double low, double high, double) override {
        number(var, key, low, high);
    }
    void Define(wxString& var, const wxChar* key, wxString, wxString, wxString, wxString) override {
        if (const auto* v = lookup(key)) {
            if (!v->IsString()) valid = false;
            else if (write) var = utf8ToWx(v->GetString());
        }
    }
    void DefineEnum(int& var, const wxChar* key, int, const EnumValueSymbol[], size_t count) override {
        number(var, key, 0, static_cast<double>(count) - 1);
    }

private:
    const rapidjson::Value* lookup(const wxChar* key) {
        const auto it = doc.FindMember(wxToUtf8(wxString(key)).c_str());
        if (it == doc.MemberEnd()) return nullptr;
        ++matched;
        return &it->value;
    }

    template<typename T>
    void number(T& out, const wxChar* key, double low, double high) {
        if (const auto* v = lookup(key)) {
            if (!v->IsNumber()) { valid = false; return; }
            const double n = v->GetDouble();
            if (!std::isfinite(n) || n < low || n > high
                || (std::is_integral_v<T> && std::trunc(n) != n)) {
                valid = false;
                return;
            }
            if (write) out = static_cast<T>(n);
        }
    }

    const rapidjson::Document& doc;
    bool write;
    size_t matched = 0;
    bool valid = true;
};

class SimpleEffectIdResolver final : public IEffectIdResolver {
public:
    PluginID EffectId(const EffectDefinitionInterface* effect) const override {
        if (!effect) return {};
        return wxT("Effect_") + effect->GetFamily().Internal() + wxT("_")
             + effect->GetVendor().Internal() + wxT("_")
             + effect->GetSymbol().Internal() + wxT("_") + effect->GetPath();
    }
    bool IsEffectId(const PluginID& id) const override {
        return id.StartsWith(wxT("Effect_"));
    }
    wxString EffectFamily(const PluginID& id) const override { return id.AfterFirst('_').BeforeFirst('_'); }
    wxString EffectVendor(const PluginID& id) const override { return id.AfterFirst('_').AfterFirst('_').BeforeFirst('_'); }
    wxString EffectName(const PluginID& id) const override { return id.AfterFirst('_').AfterFirst('_').AfterFirst('_').BeforeFirst('_'); }
    wxString EffectPath(const PluginID& id) const override { return id.AfterFirst('_').AfterFirst('_').AfterFirst('_').AfterFirst('_'); }
};

template<typename Base>
class ConcretePerTrack final : public Base {
public:
    std::shared_ptr<EffectInstance> MakeInstance() const override {
        return std::make_shared<typename Base::Instance>(*this);
    }
};

#ifdef __APPLE__
std::unique_ptr<AudioUnitEffectsModule> g_auModule;
#endif
std::unique_ptr<VST3EffectsModule> g_vst3Module;
std::unique_ptr<NyquistEffectsModule> g_nyqModule;
std::string g_lastEffectMessage;

// Global hooks installed once for RealtimeEffectState & Nyquist
std::unique_ptr<RealtimeEffectState::EffectFactory::Scope> g_rtFactoryHook;
std::unique_ptr<NyquistBase::ShowDebugOutputHook::Scope> g_nyqDebugHook;

void addEffectEntry(EngineState& st, const std::string& id, std::shared_ptr<EffectPlugin> plugin,
                    const std::string& family, const std::string& pluginPath = {}, bool hasNativeUI = false) {
    if (!plugin) return;
    // P0.8 FIX: Preserve existing RegisteredEffectEntry/EffectPlugin pointer in place so live
    // RealtimeEffectState factory references NEVER dangle across plugin rescans!
    if (st.effects.find(id) != st.effects.end()) {
        return;
    }
    auto entry = std::make_shared<RegisteredEffectEntry>();
    entry->id = id;
    entry->name = plugin->GetName().translated().toStdString();
    if (entry->name.empty()) entry->name = wxToUtf8(plugin->GetSymbol().Internal());
    entry->vendor = wxToUtf8(plugin->GetVendor().StrippedTranslation());
    if (entry->vendor.empty()) entry->vendor = family;
    entry->family = family;
    entry->effectType = studioEffectType(plugin->GetType());
    entry->category = categoryForGroup(plugin->GetGroup(), plugin->GetType());
    entry->realtime = (plugin->RealtimeSupport() != EffectDefinitionInterface::RealtimeSince::Never);
    entry->supportsSpectral = (plugin->GetGroup() == EffectGroup::SpectralTools)
        || (id.find("Spectral") != std::string::npos) || (id.find("spectral") != std::string::npos);
    entry->hasNativeUI = hasNativeUI;
    entry->pluginPath = pluginPath;
    entry->plugin = plugin;
    entry->settings = plugin->MakeSettings();

    // Seed FactoryDefaults so LoadFactoryDefaults always succeeds cleanly
    plugin->SaveUserPreset(FactoryDefaultsGroup(), entry->settings);

    st.effectOrder.push_back(id);
    st.effects[id] = std::move(entry);
}

} // namespace

void appendEffectMessage(const std::string& msg) {
    if (msg.empty()) return;
    if (!g_lastEffectMessage.empty()) g_lastEffectMessage += "\n";
    g_lastEffectMessage += msg;
}

const std::string& getLastEffectMessage() {
    return g_lastEffectMessage;
}

void clearLastEffectMessage() {
    g_lastEffectMessage.clear();
}

void initializePluginProviders(EngineState& st) {
    // Initialize AU3 PluginManager with JSON-backed config factory (strip directory prefix from fname!)
    std::string dataDir = st.dataDir;
    PluginManager::Get().Initialize(
        [dataDir](const FilePath& fname) -> std::unique_ptr<audacity::BasicSettings> {
            wxFileName fn(fname);
            std::string base = wxToUtf8(fn.GetName());
            if (base.empty()) base = "pluginsettings";
            return std::make_unique<EngineSettings>(dataDir + "/" + base + ".json");
        },
        std::make_unique<SimpleEffectIdResolver>()
    );

    // Hook RealtimeEffectState::EffectFactory so AudioIO resolves EVERY realtime effect seamlessly!
    g_rtFactoryHook = std::make_unique<RealtimeEffectState::EffectFactory::Scope>(
        [](const PluginID& pid) -> const EffectInstanceFactory* {
            auto& eng = EngineState::get();
            std::string key = wxToUtf8(pid);
            if (auto* eff = resolveEffectById(eng, key)) {
                return eff;
            }
            return nullptr;
        }
    );

    // Capture Nyquist debug/prompt output for SwiftUI Nyquist Prompt panel
    g_nyqDebugHook = std::make_unique<NyquistBase::ShowDebugOutputHook::Scope>(
        [](const TranslatableString&, const TranslatableString& msg) {
            g_lastEffectMessage = msg.translated().toStdString();
        }
    );

#ifdef __APPLE__
    g_auModule = std::make_unique<AudioUnitEffectsModule>();
    g_auModule->Initialize();
#endif

    g_vst3Module = std::make_unique<VST3EffectsModule>();
    g_vst3Module->Initialize();

    g_nyqModule = std::make_unique<NyquistEffectsModule>();
    g_nyqModule->Initialize();
}

void shutdownPluginProviders() {
    if (g_nyqModule) { g_nyqModule->Terminate(); g_nyqModule.reset(); }
    if (g_vst3Module) { g_vst3Module->Terminate(); g_vst3Module.reset(); }
#ifdef __APPLE__
    if (g_auModule) { g_auModule->Terminate(); g_auModule.reset(); }
#endif
    g_nyqDebugHook.reset();
    g_rtFactoryHook.reset();
}

void registerAllBuiltinAndExternalEffects(EngineState& st) {
    // P0.8 FIX: Do NOT clear st.effects/st.effectOrder on rescan! Preserving existing entries keeps
    // every live RealtimeEffectState's EffectInstanceFactory pointer valid and preserves user settings.

    // ========================================================================
    // 1. ALL AU4 Built-in Collection C++ DSP Effects & Generators
    // ========================================================================
    auto regBuiltin = [&](std::shared_ptr<EffectPlugin> eff, const std::string& idOverride = {}) {
        if (!eff) return;
        std::string id = idOverride.empty()
            ? ("builtin:" + wxToUtf8(eff->GetSymbol().Internal()))
            : idOverride;
        addEffectEntry(st, id, std::move(eff), "Audacity", {}, false);
    };

    // Volume, Dynamics & Compression
    regBuiltin(std::make_shared<au::effects::AmplifyEffect>());
    regBuiltin(std::make_shared<au::effects::NormalizeEffect>());
    regBuiltin(std::make_shared<au::effects::NormalizeLoudnessEffect>());
    regBuiltin(std::make_shared<au::effects::CompressorEffect>());
    regBuiltin(std::make_shared<au::effects::LimiterEffect>());
    regBuiltin(std::make_shared<LegacyCompressorBase>());
    regBuiltin(std::make_shared<AutoDuckBase>());
    regBuiltin(std::make_shared<au::effects::RemoveDCOffsetEffect>());

    // EQ & Filters
    regBuiltin(std::make_shared<au::effects::FilterCurveEq>());
    regBuiltin(std::make_shared<au::effects::GraphicEq>());
    regBuiltin(std::make_shared<au::effects::BassTrebleEffect>());
    regBuiltin(std::make_shared<ScienFilterBase>());

    // Delay & Reverb
    regBuiltin(std::make_shared<au::effects::ReverbEffect>());
    regBuiltin(std::make_shared<ConcretePerTrack<EchoBase>>());

    // Modulation & Distortion
    regBuiltin(std::make_shared<ConcretePerTrack<PhaserBase>>());
    regBuiltin(std::make_shared<ConcretePerTrack<WahWahBase>>());
    regBuiltin(std::make_shared<ConcretePerTrack<DistortionBase>>());

    // Noise Reduction & Restoration
    if (!st.noiseReductionEffect) {
        auto nrEff = std::make_shared<au::effects::NoiseReductionEffect>();
        st.noiseReductionEffect = nrEff;
        st.noiseReductionSettings = nrEff->MakeSettings();
    }
    regBuiltin(st.noiseReductionEffect, "builtin:Noise Reduction");
    regBuiltin(std::make_shared<au::effects::ClickRemovalEffect>());
    regBuiltin(std::make_shared<::Repair>());

    // Pitch & Time
#if USE_SOUNDTOUCH
    regBuiltin(std::make_shared<au::effects::ChangePitchEffect>());
    regBuiltin(std::make_shared<ChangeTempoBase>());
#endif
    regBuiltin(std::make_shared<ChangeSpeedBase>());
    regBuiltin(std::make_shared<au::effects::SlidingStretchEffect>());
    regBuiltin(std::make_shared<au::effects::PaulstretchEffect>());

    // Fades & Special
    regBuiltin(std::make_shared<au::effects::FadeInEffect>());
    regBuiltin(std::make_shared<au::effects::FadeOutEffect>());
    regBuiltin(std::make_shared<au::effects::InvertEffect>());
    regBuiltin(std::make_shared<au::effects::ReverseEffect>());
    regBuiltin(std::make_shared<au::effects::TruncateSilenceEffect>());
    regBuiltin(std::make_shared<RepeatBase>());

    // Generators
    regBuiltin(std::make_shared<au::effects::ToneEffect>());
    regBuiltin(std::make_shared<au::effects::ChirpEffect>());
    regBuiltin(std::make_shared<au::effects::NoiseGenerator>());
    regBuiltin(std::make_shared<au::effects::DtmfGenerator>());
    regBuiltin(std::make_shared<au::effects::SilenceGenerator>());

    // Analyzers
    regBuiltin(std::make_shared<FindClippingBase>());

    // ========================================================================
    // 2. ALL Bundled & User Nyquist (.ny) Plugins (28+ official Audacity scripts)
    // ========================================================================
    std::vector<std::string> nyqDirs;
    if (!st.resourcesDir.empty()) {
        nyqDirs.push_back(st.resourcesDir + "/nyquist-plug-ins");
    }
    nyqDirs.push_back(st.dataDir + "/Plug-Ins");

    for (const auto& dirPath : nyqDirs) {
        QDir dir(QString::fromStdString(dirPath));
        if (!dir.exists()) continue;
        auto files = dir.entryInfoList(QStringList() << "*.ny" << "*.NY", QDir::Files, QDir::Name);
        for (const auto& fi : files) {
            std::string full = fi.absoluteFilePath().toStdString();
            try {
                auto nyq = std::make_shared<NyquistBase>(utf8ToWx(full));
                if (nyq->IsOk()) {
                    std::string id = "nyquist:" + fi.baseName().toStdString();
                    addEffectEntry(st, id, nyq, "Nyquist", full, false);
                }
            } catch (...) {
                // Skip malformed user scripts safely
            }
        }
    }

#ifdef __APPLE__
    // ========================================================================
    // 3. ALL Installed macOS Audio Units (AUv2 / AUv3 via au3-audio-unit)
    // ========================================================================
    if (g_auModule) {
        try {
            auto paths = g_auModule->FindModulePaths(PluginManager::Get());
            for (const auto& path : paths) {
                TranslatableString err;
                g_auModule->DiscoverPluginsAtPath(path, err, [&](PluginProvider*, ComponentInterface* ident) -> const PluginID& {
                    static PluginID tmpId;
                    tmpId = path;
                    if (auto* ep = dynamic_cast<EffectPlugin*>(ident)) {
                        std::string id = "au:" + wxToUtf8(path);
                        if (st.effects.find(id) == st.effects.end()) {
                            auto entry = std::make_shared<RegisteredEffectEntry>();
                            entry->id = id;
                            entry->name = ep->GetName().translated().toStdString();
                            entry->vendor = wxToUtf8(ep->GetVendor().StrippedTranslation());
                            entry->family = "AudioUnit";
                            entry->effectType = studioEffectType(ep->GetType());
                            entry->category = "AudioUnit (" + (entry->vendor.empty() ? "Apple" : entry->vendor) + ")";
                            entry->realtime = (ep->RealtimeSupport() != EffectDefinitionInterface::RealtimeSince::Never);
                            entry->hasNativeUI = true;
                            entry->pluginPath = wxToUtf8(path);
                            st.effectOrder.push_back(id);
                            st.effects[id] = std::move(entry);
                        }
                    }
                    return tmpId;
                });
            }
        } catch (...) {}
    }
#endif

    // ========================================================================
    // 4. ALL Installed VST3 Plugins (via au3-vst3)
    // ========================================================================
    if (g_vst3Module) {
        try {
            auto paths = g_vst3Module->FindModulePaths(PluginManager::Get());
            for (const auto& path : paths) {
                TranslatableString err;
                g_vst3Module->DiscoverPluginsAtPath(path, err, [&](PluginProvider*, ComponentInterface* ident) -> const PluginID& {
                    static PluginID tmpId;
                    tmpId = path;
                    if (auto* ep = dynamic_cast<EffectPlugin*>(ident)) {
                        std::string id = "vst3:" + wxToUtf8(ep->GetPath());
                        if (st.effects.find(id) == st.effects.end()) {
                            auto entry = std::make_shared<RegisteredEffectEntry>();
                            entry->id = id;
                            entry->name = ep->GetName().translated().toStdString();
                            entry->vendor = wxToUtf8(ep->GetVendor().StrippedTranslation());
                            entry->family = "VST3";
                            entry->effectType = studioEffectType(ep->GetType());
                            entry->category = "VST3 (" + (entry->vendor.empty() ? "Plugin" : entry->vendor) + ")";
                            entry->realtime = (ep->RealtimeSupport() != EffectDefinitionInterface::RealtimeSince::Never);
#ifdef __APPLE__
                            entry->hasNativeUI = true;
#endif
                            entry->pluginPath = wxToUtf8(ep->GetPath());
                            st.effectOrder.push_back(id);
                            st.effects[id] = std::move(entry);
                        }
                    }
                    return tmpId;
                });
            }
        } catch (...) {}
    }
}

EffectPlugin* resolveEffectById(EngineState& st, const std::string& id) {
    auto it = st.effects.find(id);
    if (it == st.effects.end()) return nullptr;
    auto& entry = *it->second;
    if (!entry.plugin && !entry.pluginPath.empty()) {
        // Lazy-load AU or VST3 plugin instance
        std::unique_ptr<ComponentInterface> loaded;
#ifdef __APPLE__
        if (entry.family == "AudioUnit" && g_auModule) {
            loaded = g_auModule->LoadPlugin(utf8ToWx(entry.pluginPath));
        }
#endif
        if (entry.family == "VST3" && g_vst3Module) {
            loaded = g_vst3Module->LoadPlugin(utf8ToWx(entry.pluginPath));
        }
        if (auto* ep = dynamic_cast<EffectPlugin*>(loaded.get())) {
            loaded.release();
            entry.plugin = std::shared_ptr<EffectPlugin>(ep);
            entry.settings = entry.plugin->MakeSettings();
            entry.plugin->SaveUserPreset(FactoryDefaultsGroup(), entry.settings);
        }
    }
    return entry.plugin.get();
}

EffectSettings* resolveEffectSettings(EngineState& st, const std::string& id) {
    auto it = st.effects.find(id);
    if (it == st.effects.end()) return nullptr;
    resolveEffectById(st, id);
    return &it->second->settings;
}

#ifdef __APPLE__
static std::string cfStringToStdString(CFStringRef ref) {
    if (!ref) return {};
    char buf[512];
    if (CFStringGetCString(ref, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        return std::string(buf);
    }
    return {};
}

static std::string auUnitString(const AudioUnitParameterInfo& info) {
    switch (info.unit) {
        case kAudioUnitParameterUnit_Decibels: return "dB";
        case kAudioUnitParameterUnit_Hertz: return "Hz";
        case kAudioUnitParameterUnit_Percent: return "%";
        case kAudioUnitParameterUnit_Seconds: return "s";
        case kAudioUnitParameterUnit_Milliseconds: return "ms";
        case kAudioUnitParameterUnit_Degrees: return "deg";
        case kAudioUnitParameterUnit_Cents: return "cents";
        case kAudioUnitParameterUnit_RelativeSemiTones: return "st";
        case kAudioUnitParameterUnit_BPM: return "BPM";
        case kAudioUnitParameterUnit_CustomUnit:
            return cfStringToStdString(info.unitName);
        default: return {};
    }
}
#endif

std::string serializeEffectParamsJson(EffectPlugin* plugin, const EffectSettings& settings, const std::string& family) {
    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();
    if (!plugin) return "{}";

    doc.AddMember("name", jsonStr(plugin->GetName().translated().toStdString(), alloc), alloc);
    doc.AddMember("description", jsonStr(plugin->GetDescription().translated().toStdString(), alloc), alloc);
    doc.AddMember("family", jsonStr(family, alloc), alloc);

    // Presets
    rapidjson::Value presets(rapidjson::kArrayType);
    for (const auto& p : plugin->GetFactoryPresets()) {
        presets.PushBack(jsonStr(wxToUtf8(p), alloc), alloc);
    }
    doc.AddMember("factoryPresets", presets, alloc);

    rapidjson::Value userPresets(rapidjson::kArrayType);
    for (const auto& p : GetUserPresets(*plugin)) {
        userPresets.PushBack(jsonStr(wxToUtf8(p), alloc), alloc);
    }
    doc.AddMember("userPresets", userPresets, alloc);

    // Parameters
    if (auto* nyq = dynamic_cast<NyquistBase*>(plugin)) {
        rapidjson::Value arr(rapidjson::kArrayType);
        // File-based scripts process mControls. NyquistSettings.controls
        // belongs to the separate prompt dialog and is normally empty.
        for (const auto& c : nyq->mControls) {
            if (c.type == NYQ_CTRL_TEXT) continue; // static explanatory text
            rapidjson::Value p(rapidjson::kObjectType);
            p.AddMember("key", jsonStr(wxToUtf8(c.var), alloc), alloc);
            p.AddMember("label", jsonStr(wxToUtf8(c.name), alloc), alloc);
            p.AddMember("unit", jsonStr(wxToUtf8(c.label), alloc), alloc);
            if (c.type == NYQ_CTRL_INT_TEXT || c.type == NYQ_CTRL_FLOAT_TEXT || c.type == NYQ_CTRL_TIME)
                p.AddMember("numericText", true, alloc);
            if (c.type == NYQ_CTRL_INT || c.type == NYQ_CTRL_INT_TEXT) {
                p.AddMember("type", jsonStr("int", alloc), alloc);
                p.AddMember("value", static_cast<int>(std::round(c.val)), alloc);
                p.AddMember("min", static_cast<int>(std::round(c.low)), alloc);
                p.AddMember("max", static_cast<int>(std::min(std::round(c.high), double(maxConfigInt))), alloc);
                p.AddMember("step", 1, alloc);
            } else if (c.type == NYQ_CTRL_CHOICE) {
                p.AddMember("type", jsonStr("enum", alloc), alloc);
                p.AddMember("value", static_cast<int>(std::round(c.val)), alloc);
                rapidjson::Value opts(rapidjson::kArrayType);
                for (const auto& ch : c.choices) {
                    opts.PushBack(jsonStr(wxToUtf8(ch.StrippedTranslation()), alloc), alloc);
                }
                p.AddMember("options", opts, alloc);
            } else if (c.type == NYQ_CTRL_STRING || c.type == NYQ_CTRL_FILE) {
                p.AddMember("type", jsonStr("string", alloc), alloc);
                p.AddMember("value", jsonStr(wxToUtf8(c.valStr), alloc), alloc);
            } else {
                p.AddMember("type", jsonStr("double", alloc), alloc);
                p.AddMember("value", c.val, alloc);
                p.AddMember("min", c.low, alloc);
                p.AddMember("max", c.high, alloc);
                p.AddMember("step", 0.01, alloc);
            }
            arr.PushBack(p, alloc);
        }
        doc.AddMember("params", arr, alloc);
#ifdef __APPLE__
    } else if (auto* auEff = dynamic_cast<AudioUnitEffectBase*>(plugin)) {
        rapidjson::Value arr(rapidjson::kArrayType);
        const auto& auSettings = AudioUnitWrapper::GetSettings(settings);
        auEff->ForEachParameter([&](const AudioUnitWrapper::ParameterInfo& pi, AudioUnitParameterID paramID) {
            if ((pi.mInfo.flags & kAudioUnitParameterFlag_IsWritable) == 0) return true;
            std::string label;
            if ((pi.mInfo.flags & kAudioUnitParameterFlag_HasCFNameString) && pi.mInfo.cfNameString) {
                label = cfStringToStdString(pi.mInfo.cfNameString);
            } else if (pi.mInfo.name[0]) {
                label = std::string(pi.mInfo.name);
            }
            if (label.empty()) label = "Param " + std::to_string(paramID);

            double curVal = pi.mInfo.defaultValue;
            auto it = auSettings.values.find(paramID);
            if (it != auSettings.values.end() && it->second.has_value()) {
                curVal = it->second->second;
            }
            double mn = std::isfinite(pi.mInfo.minValue) ? pi.mInfo.minValue : 0.0;
            double mx = std::isfinite(pi.mInfo.maxValue) ? pi.mInfo.maxValue : 1.0;
            if (mx <= mn) mx = mn + 1.0;
            if (!std::isfinite(curVal)) curVal = mn;

            rapidjson::Value p(rapidjson::kObjectType);
            p.AddMember("key", jsonStr("au_" + std::to_string(paramID), alloc), alloc);
            p.AddMember("label", jsonStr(label, alloc), alloc);
            std::string unit = auUnitString(pi.mInfo);
            if (!unit.empty()) p.AddMember("unit", jsonStr(unit, alloc), alloc);

            if (pi.mInfo.unit == kAudioUnitParameterUnit_Boolean) {
                p.AddMember("type", jsonStr("bool", alloc), alloc);
                p.AddMember("value", curVal >= 0.5, alloc);
                p.AddMember("default", pi.mInfo.defaultValue >= 0.5, alloc);
            } else if (pi.mInfo.unit == kAudioUnitParameterUnit_Indexed) {
                p.AddMember("type", jsonStr("int", alloc), alloc);
                p.AddMember("value", static_cast<int>(std::round(curVal)), alloc);
                p.AddMember("default", static_cast<int>(std::round(pi.mInfo.defaultValue)), alloc);
                p.AddMember("min", static_cast<int>(std::round(mn)), alloc);
                p.AddMember("max", static_cast<int>(std::round(mx)), alloc);
                p.AddMember("step", 1, alloc);
            } else {
                p.AddMember("type", jsonStr("double", alloc), alloc);
                p.AddMember("value", curVal, alloc);
                p.AddMember("default", std::isfinite(pi.mInfo.defaultValue) ? double(pi.mInfo.defaultValue) : mn, alloc);
                p.AddMember("min", mn, alloc);
                p.AddMember("max", mx, alloc);
                p.AddMember("step", (mx - mn) / 200.0, alloc);
            }
            arr.PushBack(p, alloc);
            return true;
        });
        doc.AddMember("params", arr, alloc);
#endif
    } else if (auto* vstEff = dynamic_cast<VST3EffectBase*>(plugin)) {
        rapidjson::Value arr(rapidjson::kArrayType);
        auto inst = vstEff->MakeInstance();
        if (auto* vstInst = dynamic_cast<VST3Instance*>(inst.get())) {
            EffectSettings copySettings = settings;
            vstInst->GetWrapper().FetchSettings(copySettings, false);
            auto vParams = VST3ParameterExtraction::extractParameters(vstInst, nullptr);
            for (const auto& vp : vParams) {
                if (vp.isHidden || vp.isReadOnly) continue;
                rapidjson::Value p(rapidjson::kObjectType);
                p.AddMember("key", jsonStr("vst3_" + std::to_string(vp.id), alloc), alloc);
                p.AddMember("label", jsonStr(vp.name, alloc), alloc);
                if (!vp.units.empty()) p.AddMember("unit", jsonStr(vp.units, alloc), alloc);
                if (vp.type == VST3ParameterExtraction::ParamType::Toggle) {
                    p.AddMember("type", jsonStr("bool", alloc), alloc);
                    p.AddMember("value", vp.getNormalizedValue() >= 0.5, alloc);
                    p.AddMember("default", vp.defaultValue >= 0.5, alloc);
                } else if (vp.type == VST3ParameterExtraction::ParamType::Dropdown && !vp.enumValues.empty()) {
                    p.AddMember("type", jsonStr("enum", alloc), alloc);
                    int curIdx = static_cast<int>(std::round(vp.getNormalizedValue() * (vp.enumValues.size() - 1)));
                    curIdx = std::clamp(curIdx, 0, static_cast<int>(vp.enumValues.size()) - 1);
                    p.AddMember("value", curIdx, alloc);
                    p.AddMember("default", 0, alloc);
                    rapidjson::Value opts(rapidjson::kArrayType);
                    for (const auto& ev : vp.enumValues) opts.PushBack(jsonStr(ev, alloc), alloc);
                    p.AddMember("options", opts, alloc);
                } else if (vp.isInteger) {
                    p.AddMember("type", jsonStr("int", alloc), alloc);
                    p.AddMember("value", static_cast<int>(std::round(vp.currentValue)), alloc);
                    p.AddMember("default", static_cast<int>(std::round(vp.defaultValue)), alloc);
                    p.AddMember("min", static_cast<int>(std::round(vp.minValue)), alloc);
                    p.AddMember("max", static_cast<int>(std::round(vp.maxValue)), alloc);
                    p.AddMember("step", 1, alloc);
                } else {
                    double mn = std::isfinite(vp.minValue) ? vp.minValue : 0.0;
                    double mx = (std::isfinite(vp.maxValue) && vp.maxValue > mn) ? vp.maxValue : (mn + 1.0);
                    p.AddMember("type", jsonStr("double", alloc), alloc);
                    p.AddMember("value", std::isfinite(vp.currentValue) ? vp.currentValue : mn, alloc);
                    p.AddMember("default", std::isfinite(vp.defaultValue) ? vp.defaultValue : mn, alloc);
                    p.AddMember("min", mn, alloc);
                    p.AddMember("max", mx, alloc);
                    p.AddMember("step", (mx - mn) / 200.0, alloc);
                }
                arr.PushBack(p, alloc);
            }
        }
        doc.AddMember("params", arr, alloc);
    } else {
        JsonSchemaVisitor visitor(alloc);
        plugin->VisitSettings(visitor, settings);
        if (dynamic_cast<FindClippingBase*>(plugin)) {
            for (auto& p : visitor.params.GetArray()) {
                const bool start = std::strcmp(p["key"].GetString(), "Duty Cycle Start") == 0;
                p.AddMember("label", jsonStr(start ? "Clipped samples to start" : "Unclipped samples to stop", alloc), alloc);
            }
        }
        doc.AddMember("params", visitor.params, alloc);
    }

    rapidjson::StringBuffer sb;
    rapidjson::Writer<rapidjson::StringBuffer> w(sb);
    doc.Accept(w);
    return std::string(sb.GetString(), sb.GetSize());
}

static bool applyEffectValues(EffectPlugin* plugin, EffectSettings& settings, const rapidjson::Document& doc,
                              bool validateOnly) {
    if (doc.ObjectEmpty()) return true;
    size_t matched = 0;
    if (auto* nyq = dynamic_cast<NyquistBase*>(plugin)) {
        auto controls = nyq->mControls;
        for (auto& c : controls) {
            if (c.type == NYQ_CTRL_TEXT) continue;
            std::string k = wxToUtf8(c.var);
            if (!doc.HasMember(k.c_str())) continue;
            const auto& v = doc[k.c_str()];
            ++matched;
            if (c.type == NYQ_CTRL_STRING || c.type == NYQ_CTRL_FILE) {
                if (!v.IsString()) return false;
                c.valStr = utf8ToWx(v.GetString());
            } else {
                if (!v.IsNumber()) return false;
                const double value = v.GetDouble();
                if ((c.type == NYQ_CTRL_INT || c.type == NYQ_CTRL_INT_TEXT || c.type == NYQ_CTRL_CHOICE)
                    && (value != std::trunc(value) || value > maxConfigInt)) return false;
                if (c.type == NYQ_CTRL_CHOICE) {
                    if (value < 0 || value >= c.choices.size()) return false;
                } else if (value < c.low || value > c.high) return false;
                c.val = value;
            }
        }
        if (matched != doc.MemberCount()) return false;
        if (!validateOnly) nyq->mControls = std::move(controls);
        return true;
    }

#ifdef __APPLE__
    if (auto* auEff = dynamic_cast<AudioUnitEffectBase*>(plugin)) {
        auto& auSettings = AudioUnitWrapper::GetSettings(settings);
        bool any = false;
        auEff->ForEachParameter([&](const AudioUnitWrapper::ParameterInfo& pi, AudioUnitParameterID paramID) {
            std::string k = "au_" + std::to_string(paramID);
            if (!doc.HasMember(k.c_str())) return true;
            const auto& v = doc[k.c_str()];
            double val = pi.mInfo.defaultValue;
            if (v.IsBool()) val = v.GetBool() ? 1.0 : 0.0;
            else if (v.IsNumber()) val = v.GetDouble();
            else return true;
            if (std::isfinite(pi.mInfo.minValue) && std::isfinite(pi.mInfo.maxValue) && pi.mInfo.maxValue > pi.mInfo.minValue) {
                val = std::clamp(val, double(pi.mInfo.minValue), double(pi.mInfo.maxValue));
            }
            wxString pname = pi.mName.value_or(wxString::Format(wxT("<%x>"), paramID));
            auSettings.values[paramID].emplace(auSettings.Intern(pname), static_cast<AudioUnitParameterValue>(val));
            any = true;
            ++matched;
            return true;
        });
        if (any) auSettings.mPresetNumber.reset();
        return matched == doc.MemberCount();
    }
#endif

    if (auto* vstEff = dynamic_cast<VST3EffectBase*>(plugin)) {
        auto inst = vstEff->MakeInstance();
        if (auto* vstInst = dynamic_cast<VST3Instance*>(inst.get())) {
            vstInst->GetWrapper().FetchSettings(settings, false);
            auto vParams = VST3ParameterExtraction::extractParameters(vstInst, nullptr);
            bool any = false;
            for (const auto& vp : vParams) {
                std::string k = "vst3_" + std::to_string(vp.id);
                if (!doc.HasMember(k.c_str())) continue;
                const auto& v = doc[k.c_str()];
                double norm = vp.getNormalizedValue();
                if (v.IsBool()) {
                    norm = v.GetBool() ? 1.0 : 0.0;
                } else if (v.IsNumber()) {
                    if (vp.type == VST3ParameterExtraction::ParamType::Dropdown && vp.enumValues.size() > 1) {
                        const double idx = v.GetDouble();
                        if (idx != std::trunc(idx) || idx < 0 || idx >= vp.enumValues.size()) return false;
                        norm = idx / static_cast<double>(vp.enumValues.size() - 1);
                    } else {
                        norm = std::clamp(vp.toNormalized(v.GetDouble()), 0.0, 1.0);
                    }
                } else {
                    continue;
                }
                if (!std::isfinite(norm)) return false;
                if (!validateOnly && !VST3ParameterExtraction::setParameterValue(vstInst, vp.id, norm, nullptr))
                    return false;
                ++matched;
                any = true;
            }
            if (matched != doc.MemberCount()) return false;
            if (any && !validateOnly) {
                // Controller edits are queued until the processor consumes
                // them. Saving first would capture the previous DSP state.
                auto& wrapper = vstInst->GetWrapper();
                wrapper.FlushParameters(settings);
                wrapper.StoreSettings(settings);
            }
            return true;
        }
        return false;
    }

    // Some legacy effects keep parameters on the plug-in object itself.
    // Validate the entire update before touching even the first field.
    JsonApplyVisitor check(doc, false);
    if (!plugin->VisitSettings(check, settings) || !check.complete()) return false;
    if (validateOnly) return true;
    JsonApplyVisitor visitor(doc, true);
    if (!plugin->VisitSettings(visitor, settings) || !visitor.complete()) return false;
    // Preserve AU3 post-set hooks (e.g. Tone synchronizes both endpoints).
    CommandParameters parms;
    return !plugin->SaveSettings(settings, parms) || plugin->LoadSettings(parms, settings);
}

static bool updateEffectParams(EffectPlugin* plugin, EffectSettings& settings, const std::string& json,
                               bool validateOnly = false) {
    if (!plugin || json.empty()) return false;
    rapidjson::Document doc;
    doc.Parse<rapidjson::kParseValidateEncodingFlag | rapidjson::kParseFullPrecisionFlag>(json.c_str());
    if (doc.HasParseError() || !doc.IsObject()) return false;
    for (const auto& member : doc.GetObject()) {
        const auto& value = member.value;
        if (value.IsString() && std::strlen(value.GetString()) != value.GetStringLength()) return false;
    }
    EffectSettings candidate = settings;
    if (auto it = doc.FindMember("__duration"); it != doc.MemberEnd()) {
        if (plugin->GetType() != EffectTypeGenerate || !it->value.IsNumber() || it->value.GetDouble() <= 0)
            return false;
        candidate.extra.SetDuration(it->value.GetDouble());
        doc.RemoveMember(it);
    }
    if (!applyEffectValues(plugin, candidate, doc, validateOnly)) return false;
    if (!validateOnly) settings = std::move(candidate);
    return true;
}

} // namespace au_studio

using namespace au_studio;

// Public definitions inherit C linkage from audacity_engine.h.
// Keep file-local helpers with C++ return types outside that linkage.
char* au_effects_list_json(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

        rapidjson::Document doc;
        doc.SetArray();
        auto& alloc = doc.GetAllocator();

        for (const auto& id : st.effectOrder) {
            auto it = st.effects.find(id);
            if (it == st.effects.end()) continue;
            const auto& e = *it->second;
            rapidjson::Value obj(rapidjson::kObjectType);
            obj.AddMember("id", jsonStr(e.id, alloc), alloc);
            obj.AddMember("name", jsonStr(e.name, alloc), alloc);
            obj.AddMember("vendor", jsonStr(e.vendor, alloc), alloc);
            obj.AddMember("family", jsonStr(e.family, alloc), alloc);
            obj.AddMember("category", jsonStr(e.category, alloc), alloc);
            obj.AddMember("effectType", e.effectType, alloc);
            obj.AddMember("realtime", e.realtime, alloc);
            obj.AddMember("supportsSpectral", e.supportsSpectral, alloc);
            obj.AddMember("hasNativeUI", e.hasNativeUI, alloc);
            doc.PushBack(obj, alloc);
        }
        return jsonToCString(doc);
    } AU_CATCH_ALL_RET(dupCString("[]"))
}

bool au_effects_rescan_plugins(void) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        registerAllBuiltinAndExternalEffects(st);
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_effect_get_params_json(const char* plugin_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!plugin_id) return dupCString("{}");
        std::string id(plugin_id);
        auto it = st.effects.find(id);
        if (it == st.effects.end()) return dupCString("{}");
        auto* plugin = resolveEffectById(st, id);
        if (!plugin) return dupCString("{}");
        return dupCString(serializeEffectParamsJson(plugin, it->second->settings, it->second->family));
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_effect_set_params_json(const char* plugin_id, const char* params_json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!plugin_id || !params_json) return false;
        std::string id(plugin_id);
        auto it = st.effects.find(id);
        if (it == st.effects.end()) return false;
        auto* plugin = resolveEffectById(st, id);
        if (!plugin) return false;
        const bool ok = updateEffectParams(plugin, it->second->settings, params_json);
        if (!ok) st.setError("Invalid parameters for " + id);
        return ok;
    } AU_CATCH_ALL_RET(false)
}

static bool loadPreset(EffectPlugin& plugin, EffectSettings& settings, const wxString& name) {
    if (name.empty()) return false;
    if (name == wxT("Factory Defaults")) {
        // Amplify's interactive reset measures inputTracks(), which is only
        // valid inside DoEffect. Restore the values seeded at registration.
        if (dynamic_cast<au::effects::AmplifyEffect*>(&plugin))
            return plugin.LoadUserPreset(FactoryDefaultsGroup(), settings).has_value();
        return plugin.LoadFactoryDefaults(settings).has_value();
    }
    const auto presets = plugin.GetFactoryPresets();
    for (size_t i = 0; i < presets.size(); ++i)
        if (presets[i] == name)
            return plugin.LoadFactoryPreset(static_cast<int>(i), settings).has_value();
    return plugin.LoadUserPreset(UserPresetsGroup(name), settings).has_value();
}

static bool savePreset(EffectPlugin& plugin, const EffectSettings& settings, const wxString& name) {
    // A slash creates a nested registry group that the picker cannot list.
    // Factory entries always take precedence over same-named user entries.
    if (wxString(name).Trim().empty() || name.Contains(wxT("/")) || name == wxT("Factory Defaults"))
        return false;
    for (const auto& preset : plugin.GetFactoryPresets())
        if (preset == name) return false;
    return plugin.SaveUserPreset(UserPresetsGroup(name), settings);
}

bool au_effect_load_preset(const char* plugin_id, const char* preset_name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!plugin_id || !preset_name) return false;
        std::string id(plugin_id);
        auto it = st.effects.find(id);
        if (it == st.effects.end()) return false;
        auto* plugin = resolveEffectById(st, id);
        if (!plugin) return false;

        return loadPreset(*plugin, it->second->settings, utf8ToWx(preset_name));
    } AU_CATCH_ALL_RET(false)
}

bool au_effect_save_preset(const char* plugin_id, const char* preset_name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!plugin_id || !preset_name) return false;
        std::string id(plugin_id);
        auto it = st.effects.find(id);
        if (it == st.effects.end()) return false;
        auto* plugin = resolveEffectById(st, id);
        if (!plugin) return false;
        return savePreset(*plugin, it->second->settings, utf8ToWx(preset_name));
    } AU_CATCH_ALL_RET(false)
}

static bool executeEffectOnProject(EngineState& st, EffectPlugin* plugin, EffectSettings& settings,
                                   int64_t targetTrackId, double t0, double t1, double f0, double f1, bool isNoiseProfile,
                                   const std::vector<int64_t>* group = nullptr) {
    if (!st.project || !plugin) return false;
    if (!std::isfinite(t0) || !std::isfinite(t1) || !std::isfinite(f0) || !std::isfinite(f1)) {
        st.setError("Effect range must be finite");
        return false;
    }
    // Repair needs a specific defect. Never expand an empty range to the whole project.
    auto* repair = dynamic_cast<::Repair*>(plugin);
    if (repair && t1 <= t0) {
        st.setError("Zoom in and select 1 to 128 damaged samples inside an audio clip before using Repair.");
        return false;
    }
    // P0.5 FIX: Stop playback before destructive track mutation so AudioIO can never read freed blocks!
    if (!isNoiseProfile && plugin->GetType() != EffectTypeAnalyze) {
        stopStreamAndReset(st);
    }

    auto& list = TrackList::Get(*st.project);
    double rate = ProjectRate::Get(*st.project).GetRate();

    // DoEffect may replace tracks. Restore explicit targets by ID, and keep
    // an automatic selection only if the operation succeeds.
    struct TrackSelectionGuard {
        EngineState& state;
        std::vector<std::pair<int64_t, bool>> saved;
        bool fallback = false;
        explicit TrackSelectionGuard(EngineState& s) : state(s) {}
        void isolate(TrackList& tl, const std::vector<int64_t>& ids) {
            for (Track* t : tl) {
                int64_t id = static_cast<int64_t>(t->GetId());
                saved.emplace_back(id, t->GetSelected());
                t->SetSelected(std::find(ids.begin(), ids.end(), id) != ids.end());
            }
        }
        void selectFallback(WaveTrack& track) {
            fallback = true;
            saved.emplace_back(static_cast<int64_t>(track.GetId()), track.GetSelected());
            track.SetSelected(true);
        }
        ~TrackSelectionGuard() { restore(); }
        void restore(bool success = false) {
            if (!success || !fallback) {
                for (auto& [id, wasSel] : saved) {
                    if (Track* t = state.findTrack(id)) t->SetSelected(wasSel);
                }
            }
            saved.clear();
        }
    };
    TrackSelectionGuard selGuard(st);
    if (targetTrackId >= 0 && !st.findWaveTrack(targetTrackId)) {
        st.setError("Target track not found");
        return false;
    }
    if (group) {
        if (group->empty()) return false;
        for (const auto id : *group) {
            if (!st.findWaveTrack(id)) {
                st.setError("Target track is no longer available");
                return false;
            }
        }
        selGuard.isolate(list, *group);
    } else if (targetTrackId >= 0) {
        if (!isNoiseProfile) ProjectHistory::Get(*st.project).ModifyState(false);
        selGuard.isolate(list, {targetTrackId});
    }

    // Keep Studio's default stereo track only if generation succeeded.
    std::shared_ptr<WaveTrack> created;
    auto cleanup = finally([&] {
        if (created && created->GetOwner()) list.Remove(*created);
    });
    if (plugin->GetType() == EffectTypeGenerate) {
        bool hasSelectedWave = !list.Selected<WaveTrack>().empty();
        if (!hasSelectedWave) {
            if (list.Any<WaveTrack>().empty()) {
                auto& factory = WaveTrackFactory::Get(*st.project);
                auto wt = factory.Create(2, floatSample, rate);
                wt->SetName(plugin->GetName().translated().toStdString().c_str());
                wt->SetSelected(true);
                list.Add(wt);
                created = wt;
            } else {
                selGuard.selectFallback(**list.Any<WaveTrack>().begin());
            }
        }
        if (t1 <= t0) {
            // An insertion at a cursor must not replace the next clip.
            t1 = t0;
            if (settings.extra.GetDuration() <= 0) settings.extra.SetDuration(5.0);
        } else {
            settings.extra.SetDuration(t1 - t0);
        }
    } else {
        // For Process / Analyze: ensure selection & selected tracks exist
        if (list.Selected<WaveTrack>().empty()) {
            for (WaveTrack* wt : list.Any<WaveTrack>()) selGuard.selectFallback(*wt);
        }
        if (t1 <= t0) {
            if (targetTrackId >= 0) {
                if (auto* wt = st.findWaveTrack(targetTrackId)) {
                    t0 = wt->GetStartTime();
                    t1 = wt->GetEndTime();
                }
            } else {
                t0 = 0.0;
                t1 = list.GetEndTime();
            }
        }
        if (t1 <= t0) {
            st.setError("No audio selected or present on tracks");
            return false;
        }
    }

    NotifyingSelectedRegion region;
    region.setTimes(t0, t1);
    if (f0 >= 0.0 && f1 > f0) {
        region.setFrequencies(f0, f1);
    }

    auto& factory = WaveTrackFactory::Get(*st.project);
    CueRebinding cues;
    if (!list.Any<LabelTrack>().empty()) {
        for (const auto* lane : list.Selected<WaveTrack>())
            for (const auto& clip : lane->Intervals())
                if (!clip->CueSource().empty() && clip->HasPitchOrSpeed() && clip->IntersectsPlayRegion(t0, t1))
                    cues.remember(*lane, *clip);
    }
    auto finder = EffectBase::DefaultInstanceFinder(*plugin);
    bool ok = plugin->DoEffect(settings, finder, rate, &list, &factory, region,
                               EffectManager::kConfigured, nullptr);
    selGuard.restore(ok);
    if (!ok && repair) {
        const auto error = repair->GetLastError();
        st.setError(error.empty() ? "Repair could not rebuild this selection. Leave some undamaged audio beside it." : error);
    }
    if (auto* clicks = dynamic_cast<au::effects::ClickRemovalEffect*>(plugin); !ok && clicks) {
        const auto error = clicks->GetLastError();
        st.setError(error.empty() ? "Click Removal could not process this range." : error);
    }
    if (auto* noise = dynamic_cast<au::effects::NoiseReductionEffect*>(plugin); !ok && noise) {
        const auto error = noise->GetLastError();
        st.setError(error.empty() ? "Noise Reduction could not process this range." : error);
    }
    if (auto* scan = dynamic_cast<FindClippingBase*>(plugin); ok && scan && !scan->RegionsFound()) {
        appendEffectMessage("No clipping detected.");
        return true;
    }
    if (auto* nyq = dynamic_cast<NyquistBase*>(plugin)) {
        if (!ok) {
            const auto error = nyq->GetLastError();
            st.setError(error.empty() ? "Nyquist effect failed" : error);
        }
        // Reports such as Measure RMS do not modify the project.
        if (EffectManager::Get().GetSkipStateFlag()) return ok;
    }
    if (ok) {
        created.reset();
        cues.apply(st);
    }
    if (ok && !isNoiseProfile && !group) {
        std::string ename = plugin->GetName().translated().toStdString();
        st.pushUndo("Applied " + ename, ename);
    }
    return ok;
}

bool au_effect_apply_channel(const char* plugin_id, int64_t track_id, int channel, double t0, double t1,
                             double f0, double f1, const char* params) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !plugin_id || channel < 0 || channel > 1 || !std::isfinite(t0) || !std::isfinite(t1)
            || t0 < 0 || t1 <= t0 || t1 > 604800) return false;
        stopStreamAndReset(st);
        clearLastEffectMessage();
        auto* original = st.findWaveTrack(track_id);
        if (!original || original->NChannels() != 2) {
            st.setError("Choose a stereo track for channel editing.");
            return false;
        }
        const auto found = st.effects.find(plugin_id);
        auto* plugin = found == st.effects.end() ? nullptr : resolveEffectById(st, plugin_id);
        if (!plugin || plugin->GetType() != EffectTypeProcess) {
            st.setError("Choose a length-preserving audio processor.");
            return false;
        }
        auto& settings = found->second->settings;
        if (params && params[0] && !updateEffectParams(plugin, settings, params)) {
            st.setError("Invalid channel effect parameters.");
            return false;
        }
        if (auto* nr = dynamic_cast<au::effects::NoiseReductionEffect*>(plugin)) {
            if (!st.hasNoiseProfile || !nr->mStatistics) {
                st.setError("Capture a noise print before processing."); return false;
            }
            au::effects::NoiseReductionEffect::GetSettings(settings).mDoProfile = false;
        }
        for (auto c : original->Intervals()) {
            if (c->GetPlayStartTime() < t1 && c->GetPlayEndTime() > t0 && c->HasPitchOrSpeed()) {
                st.setError("Render pitch or speed changes before editing one channel."); return false;
            }
        }
        const auto rate = original->GetRate();
        const auto begin = original->TimeToLongSamples(t0), end = original->TimeToLongSamples(t1);
        if (begin >= end) return false;
        return applyTrackEdit(st, [&] {
            auto copy = std::static_pointer_cast<WaveTrack>(original->Duplicate());
            if (channel == 1) copy->SwapChannels();
            copy->MakeMono();
            auto& list = TrackList::Get(*st.project);
            list.Add(copy);
            const auto id = static_cast<int64_t>(copy->GetId());
            const std::vector<int64_t> ids{id};
            if (!executeEffectOnProject(st, plugin, settings, id, t0, t1, f0, f1, false, &ids))
                throw std::runtime_error(st.lastError.empty() ? "Effect could not process this channel." : st.lastError);
            auto* printed = st.findWaveTrack(id);
            if (!printed || printed->GetRate() != rate || printed->NChannels() != 1 ||
                printed->TimeToLongSamples(printed->GetEndTime()) != original->TimeToLongSamples(original->GetEndTime()))
                throw std::runtime_error("This effect changes duration. Select both channels instead.");
            bool edited = false;
            std::vector<float> block(16384);
            for (auto c : original->Intervals()) {
                auto at = std::max(begin, c->GetPlayStartSample());
                const auto limit = std::min(end, c->GetPlayEndSample());
                while (at < limit) {
                    const auto count = limitSampleBufferSize(block.size(), limit - at);
                    if (!printed->GetChannel(0)->GetFloats(block.data(), at, count))
                        throw std::runtime_error("Could not read channel after processing.");
                    c->SetSamples(channel, reinterpret_cast<constSamplePtr>(block.data()), floatSample,
                                  at-c->GetPlayStartSample(), count, floatSample);
                    edited = true;
                    at += static_cast<long long>(count);
                }
            }
            if (!edited) throw std::runtime_error("The selection contains no audio.");
            list.Remove(*printed);
            st.pushUndo(channel ? "Processed Right Channel" : "Processed Left Channel", "Channel Edit");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_effect_apply_targeted(const char* plugin_id, int64_t track_id, double t0, double t1, double f0, double f1, const char* params_json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !plugin_id) return false;

        clearLastEffectMessage();
        std::string id(plugin_id);
        auto it = st.effects.find(id);
        if (it == st.effects.end()) {
            st.setError("Effect not found: " + id);
            return false;
        }
        auto* plugin = resolveEffectById(st, id);
        if (!plugin) {
            st.setError("Failed to instantiate plugin: " + id);
            return false;
        }
        if (params_json && params_json[0]) {
            if (!updateEffectParams(plugin, it->second->settings, params_json)) {
                st.setError("Invalid parameters for " + id);
                return false;
            }
        }

        // The AU4 generator editor normally does this. A headless invocation
        // can skip parameter loading entirely, leaving Tone's end frequency
        // and amplitude unset. Use the registry's long-lived settings.
        if (auto* generator = dynamic_cast<au::effects::GeneratorEffect*>(plugin)) {
            generator->init(&it->second->settings);
        }

        // Special case: Noise Reduction apply step uses captured profile
        if (auto* nr = dynamic_cast<au::effects::NoiseReductionEffect*>(plugin)) {
            if (!st.hasNoiseProfile || !nr->mStatistics) {
                st.setError("Capture a Noise Print selection first before applying Noise Reduction");
                return false;
            }
            au::effects::NoiseReductionEffect::GetSettings(it->second->settings).mDoProfile = false;
        }

        return executeEffectOnProject(st, plugin, it->second->settings, track_id, t0, t1, f0, f1, false);
    } AU_CATCH_ALL_RET(false)
}

bool au_effect_apply(const char* plugin_id, double t0, double t1, double f0, double f1, const char* params_json) {
    return au_effect_apply_targeted(plugin_id, -1, t0, t1, f0, f1, params_json);
}

const char* au_effect_last_message(void) {
    return getLastEffectMessage().c_str();
}

bool au_noise_reduction_capture_profile_targeted(int64_t track_id, double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !st.noiseReductionEffect || t1 <= t0) return false;

        auto* nr = dynamic_cast<au::effects::NoiseReductionEffect*>(st.noiseReductionEffect.get());
        if (!nr) return false;
        auto it = st.effects.find("builtin:Noise Reduction");
        EffectSettings& settings = (it != st.effects.end()) ? it->second->settings : st.noiseReductionSettings;
        au::effects::NoiseReductionEffect::GetSettings(settings).mDoProfile = true;
        bool ok = executeEffectOnProject(st, nr, settings, track_id, t0, t1, -1.0, -1.0, true);
        au::effects::NoiseReductionEffect::GetSettings(settings).mDoProfile = false;
        st.hasNoiseProfile = (ok && nr->mStatistics != nullptr);
        return st.hasNoiseProfile;
    } AU_CATCH_ALL_RET(false)
}

bool au_noise_reduction_capture_profile(double t0, double t1) {
    return au_noise_reduction_capture_profile_targeted(-1, t0, t1);
}

bool au_noise_reduction_has_profile(void) {
    return EngineState::get().hasNoiseProfile;
}

char* au_nyquist_run_prompt(const char* code, double t0, double t1, double f0, double f1) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    rapidjson::Document doc;
    doc.SetObject();
    auto& alloc = doc.GetAllocator();

    if (!st.project || !code || !code[0]) {
        doc.AddMember("ok", false, alloc);
        doc.AddMember("output", jsonStr("", alloc), alloc);
        doc.AddMember("error", jsonStr("Empty Nyquist script", alloc), alloc);
        return jsonToCString(doc);
    }

    g_lastEffectMessage.clear();
    const auto failure = [&] {
        doc.SetObject();
        doc.AddMember("ok", false, alloc);
        doc.AddMember("output", jsonStr(g_lastEffectMessage, alloc), alloc);
        doc.AddMember("error", jsonStr(st.lastError, alloc), alloc);
        return jsonToCString(doc);
    };
    try {
        NyquistBase prompt(NYQUIST_WORKER_ID);
        prompt.SetCommand(utf8ToWx(code));
        auto settings = prompt.MakeSettings();
        bool ok = executeEffectOnProject(st, &prompt, settings, -1, t0, t1, f0, f1, false);
        doc.AddMember("ok", ok, alloc);
        doc.AddMember("output", jsonStr(g_lastEffectMessage, alloc), alloc);
        doc.AddMember("error", jsonStr(ok ? "" : st.lastError, alloc), alloc);
    } AU_CATCH_ALL_RET(failure())
    return jsonToCString(doc);
}

// ============================================================================
// Real-Time Effects Rack (Per-Track + Master Bus)
// ============================================================================

static ChannelGroup* groupForTrackId(EngineState& st, int64_t trackId) {
    if (trackId < 0) return RealtimeEffectManager::MasterGroup;
    return st.findWaveTrack(trackId);
}

static RealtimeEffectList* rackForTrackId(EngineState& st, int64_t trackId) {
    if (!st.project) return nullptr;
    if (trackId < 0) return &RealtimeEffectList::Get(*st.project);
    auto* wt = st.findWaveTrack(trackId);
    return wt ? &RealtimeEffectList::Get(*wt) : nullptr;
}

int64_t au_rtfx_add(int64_t track_id, const char* plugin_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !plugin_id) return -1;

        std::string pid(plugin_id);
        auto* plugin = resolveEffectById(st, pid);
        if (!plugin || plugin->RealtimeSupport() == EffectDefinitionInterface::RealtimeSince::Never) {
            st.setError("Realtime effect not found: " + pid);
            return -1;
        }

        auto* group = groupForTrackId(st, track_id);
        if (track_id >= 0 && !group) return -1;

        auto* aio = AudioIO::Get();
        std::shared_ptr<RealtimeEffectState> state;
        if (aio) {
            state = aio->AddState(*st.project, group, utf8ToWx(pid));
        } else {
            state = RealtimeEffectManager::Get(*st.project).AddState(nullptr, group, utf8ToWx(pid));
        }
        if (!state) {
            st.setError("Failed to add realtime effect to rack");
            return -1;
        }
        auto* list = rackForTrackId(st, track_id);
        auto idx = list ? list->FindState(state) : std::nullopt;
        if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
        st.pushUndo("Added Realtime Effect", "Add FX");
        return idx ? static_cast<int64_t>(*idx) : 0;
    } AU_CATCH_ALL_RET(-1)
}

bool au_rtfx_remove(int64_t track_id, int slot_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;

        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        auto* group = groupForTrackId(st, track_id);
        if (auto* aio = AudioIO::Get()) {
            aio->RemoveState(*st.project, group, state);
        } else {
            RealtimeEffectManager::Get(*st.project).RemoveState(nullptr, group, state);
        }
        if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
        st.pushUndo("Removed Realtime Effect", "Remove FX");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_move(int64_t track_id, int from_index, int to_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list) return false;
        size_t count = list->GetStatesCount();
        if (from_index < 0 || to_index < 0 || size_t(from_index) >= count || size_t(to_index) >= count) return false;
        if (from_index == to_index) return true;
        list->MoveEffect(static_cast<size_t>(from_index), static_cast<size_t>(to_index));
        if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
        st.pushUndo("Reordered Realtime Effects", "Reorder FX");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_set_slot_active(int64_t track_id, int slot_index, bool active) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        if (!state->GetEffect()) return false;
        if (state->IsEnabled() == active) return true;
        state->SetActive(active);
        if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
        st.pushUndo(active ? "Enabled Realtime Effect" : "Bypassed Realtime Effect", "Toggle FX");
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_set_rack_active(int64_t track_id, bool active) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list) return false;
        if (list->IsActive() == active) return true;
        list->SetActive(active);
        if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
        st.pushUndo(active ? "Enabled Effects Rack" : "Bypassed Effects Rack", "Toggle Rack");
        return true;
    } AU_CATCH_ALL_RET(false)
}

char* au_rtfx_get_params_json(int64_t track_id, int slot_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return dupCString("{}");
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        std::string pid = wxToUtf8(state->GetID());
        auto* plugin = resolveEffectById(st, pid);
        std::string fam = st.effects.count(pid) ? st.effects[pid]->family : "Audacity";
        return dupCString(serializeEffectParamsJson(plugin, state->GetSettings(), fam));
    } AU_CATCH_ALL_RET(dupCString("{}"))
}

bool au_rtfx_set_params_json(int64_t track_id, int slot_index, const char* params_json) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || !params_json || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        std::string pid = wxToUtf8(state->GetID());
        auto* plugin = resolveEffectById(st, pid);
        if (!plugin) return false;
        auto access = state->GetAccess();
        if (access) {
            bool applied = false;
            auto liveInst = state->GetInstance();
            access->ModifySettings([&](EffectSettings& s) -> std::unique_ptr<EffectInstance::Message> {
                applied = updateEffectParams(plugin, s, params_json);
                if (applied) {
#ifdef __APPLE__
                    if (auto* auInst = dynamic_cast<AudioUnitInstance*>(liveInst.get())) {
                        auInst->StoreSettings(*plugin, AudioUnitWrapper::GetSettings(s));
                    }
#endif
                    if (auto* vstInst = dynamic_cast<VST3Instance*>(liveInst.get())) {
                        vstInst->GetWrapper().FetchSettings(s, false);
                    }
                }
                return nullptr;
            });
            return applied;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

// Closing the parameter sheet also flushes its controls. Avoid a history
// entry and a save prompt if the committed values did not change.
static std::optional<wxString> committedParams(RealtimeEffectState& state) {
    CommandParameters params;
    wxString text;
    const auto* plugin = state.GetEffect();
    if (plugin && plugin->SaveSettings(state.GetSettings(), params) && params.GetParameters(text))
        return text;
    return std::nullopt;
}

char* au_rtfx_chain_json(int64_t track_id) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list) return nullptr;
        rapidjson::Document doc(rapidjson::kObjectType);
        auto& alloc = doc.GetAllocator();
        doc.AddMember("active", list->IsActive(), alloc);
        rapidjson::Value chainSlots(rapidjson::kArrayType);
        for (size_t i = 0; i < list->GetStatesCount(); ++i) {
            auto state = list->GetStateAt(i);
            const auto params = committedParams(*state);
            const auto pid = wxToUtf8(state->GetID());
            if (!params) {
                st.setError("Cannot save the settings of " + pid + ". The chain was not copied.");
                return nullptr;
            }
            rapidjson::Value slot(rapidjson::kObjectType);
            slot.AddMember("pluginId", jsonStr(pid, alloc), alloc);
            slot.AddMember("name", jsonStr(state->GetEffect()->GetName().translated().toStdString(), alloc), alloc);
            slot.AddMember("settings", jsonStr(wxToUtf8(*params), alloc), alloc);
            slot.AddMember("active", state->GetSettings().extra.GetActive(), alloc);
            chainSlots.PushBack(slot, alloc);
        }
        doc.AddMember("slots", chainSlots, alloc);
        rapidjson::StringBuffer sb;
        rapidjson::Writer<rapidjson::StringBuffer> writer(sb);
        doc.Accept(writer);
        return dupCString(std::string(sb.GetString(), sb.GetSize()));
    } AU_CATCH_ALL_RET(nullptr)
}

bool au_rtfx_apply_chain(int64_t track_id, const char* json, bool append) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || !json || st.recordingTake) return false;
        rapidjson::Document doc;
        doc.Parse(json);
        if (doc.HasParseError() || !doc.IsObject() || !doc.HasMember("active") || !doc["active"].IsBool()
            || !doc.HasMember("slots") || !doc["slots"].IsArray()) return false;
        std::vector<std::shared_ptr<RealtimeEffectState>> prepared;
        std::string missing;
        for (const auto& slot : doc["slots"].GetArray()) {
            if (!slot.IsObject() || !slot.HasMember("pluginId") || !slot["pluginId"].IsString()
                || !slot.HasMember("settings") || !slot["settings"].IsString()
                || !slot.HasMember("active") || !slot["active"].IsBool()) return false;
            const std::string pid = slot["pluginId"].GetString();
            auto* plugin = resolveEffectById(st, pid);
            if (!plugin || plugin->RealtimeSupport() == EffectDefinitionInterface::RealtimeSince::Never) {
                if (!missing.empty()) missing += ", ";
                missing += pid;
                continue;
            }
            auto state = std::make_shared<RealtimeEffectState>(utf8ToWx(pid));
            CommandParameters settings;
            if (!state->GetEffect() || !settings.SetParameters(utf8ToWx(slot["settings"].GetString()))) {
                st.setError("Cannot read plug-in settings for " + pid);
                return false;
            }
            auto access = state->GetAccess();
            if (!access) return false;
            bool ok = false;
            access->ModifySettings([&](EffectSettings& value) -> std::unique_ptr<EffectInstance::Message> {
                ok = plugin->LoadSettings(settings, value);
                value.extra.SetActive(slot["active"].GetBool());
                return nullptr;
            });
            if (!ok) {
                st.setError("Incompatible plug-in settings for " + pid);
                return false;
            }
            access->Flush();
            prepared.push_back(std::move(state));
        }
        if (!missing.empty()) {
            st.setError("Unavailable real-time effects: " + missing);
            return false;
        }
        if (append && prepared.empty()) return true;
        stopStreamAndReset(st);
        return applyTrackEdit(st, [&] {
            if (!append) {
                list->Clear();
                list->SetActive(doc["active"].GetBool());
            }
            for (auto& state : prepared) {
                if (!list->AddState(state))
                    throw std::runtime_error("Could not initialize a real-time effect. Original rack restored.");
            }
            if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
            st.pushUndo(append ? "Appended Effect Chain" : "Replaced Effect Chain", "Effect Chain");
        });
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_flush_params(int64_t track_id, int slot_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        if (auto access = state->GetAccess()) {
            const auto before = committedParams(*state);
            access->Flush();
            if (!before || before != committedParams(*state)) {
                if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
                st.pushUndo("Edited Realtime Effect", "Edit FX");
            }
            return true;
        }
        return false;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_load_preset(int64_t track_id, int slot_index, const char* preset_name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || !preset_name || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        std::string pid = wxToUtf8(state->GetID());
        auto* plugin = resolveEffectById(st, pid);
        if (!plugin) return false;

        wxString target = utf8ToWx(preset_name);
        auto access = state->GetAccess();
        if (!access) return false;
        bool loaded = false;
        const auto before = committedParams(*state);
        auto liveInst = state->GetInstance();
        access->ModifySettings([&](EffectSettings& s) {
            loaded = loadPreset(*plugin, s, target);
            if (loaded) {
#ifdef __APPLE__
                if (auto* auInst = dynamic_cast<AudioUnitInstance*>(liveInst.get())) {
                    auInst->StoreSettings(*plugin, AudioUnitWrapper::GetSettings(s));
                }
#endif
                if (auto* vstInst = dynamic_cast<VST3Instance*>(liveInst.get())) {
                    vstInst->GetWrapper().FetchSettings(s, false);
                }
            }
            return nullptr;
        });
        if (loaded) {
            access->Flush();
            if (!before || before != committedParams(*state)) {
                if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
                st.pushUndo("Loaded Realtime Effect Preset", "Load FX Preset");
            }
        }
        return loaded;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_save_preset(int64_t track_id, int slot_index, const char* preset_name) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || !preset_name || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        std::string pid = wxToUtf8(state->GetID());
        auto* plugin = resolveEffectById(st, pid);
        if (!plugin) return false;
        return savePreset(*plugin, state->GetSettings(), utf8ToWx(preset_name));
    } AU_CATCH_ALL_RET(false)
}

// ============================================================================
// Macros / Batch Processing Runner
// ============================================================================

char* au_macro_run_json(const char* macro_json, const char* batch_files_json) {
    try {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);

    rapidjson::Document out;
    out.SetObject();
    auto& alloc = out.GetAllocator();
    rapidjson::Value logArr(rapidjson::kArrayType);

    const auto reject = [&](const std::string& reason) {
        st.setError(reason);
        out.AddMember("ok", false, alloc);
        logArr.PushBack(jsonStr("FAILED: " + reason, alloc), alloc);
        out.AddMember("log", logArr, alloc);
        return jsonToCString(out);
    };
    const auto validString = [](const rapidjson::Value& v) {
        return v.IsString() && v.GetStringLength() && std::strlen(v.GetString()) == v.GetStringLength();
    };
    const auto isExport = [](const std::string& cmd) {
        return cmd == "ExportWAV" || cmd == "ExportFLAC" || cmd == "ExportMP3";
    };

    rapidjson::Document macroDoc, filesDoc;
    if (!macro_json || macroDoc.Parse(macro_json).HasParseError() || !macroDoc.IsArray() || macroDoc.Empty())
        return reject("Provide a nonempty array of macro steps.");
    std::vector<std::string> serializedParams;
    for (const auto& step : macroDoc.GetArray()) {
        if (!step.IsObject() || !step.HasMember("command") || !validString(step["command"])
            || (step.HasMember("params") && !step["params"].IsObject()))
            return reject("Invalid macro command or parameter object.");
        const std::string cmd = step["command"].GetString();
        if (!isExport(cmd) && !st.effects.count(cmd)) return reject("Unknown macro command: " + cmd);
        // Validate later steps before an earlier destructive step can run.
        // Serialize once, even when applying the macro to many files.
        auto& params = serializedParams.emplace_back();
        if (!isExport(cmd) && step.HasMember("params") && !step["params"].ObjectEmpty()) {
            rapidjson::StringBuffer sb;
            rapidjson::Writer<rapidjson::StringBuffer> writer(sb);
            step["params"].Accept(writer);
            params.assign(sb.GetString(), sb.GetSize());
            auto* plugin = resolveEffectById(st, cmd);
            if (!plugin || !updateEffectParams(plugin, st.effects.at(cmd)->settings, params, true))
                return reject("Invalid parameters for " + cmd);
        }
    }
    // Only a null batch argument means the active project. An empty/malformed
    // batch must never turn into destructive processing of the open document.
    if (batch_files_json) {
        if (filesDoc.Parse(batch_files_json).HasParseError() || !filesDoc.IsArray() || filesDoc.Empty())
            return reject("Provide a nonempty array of batch file paths.");
        for (const auto& file : filesDoc.GetArray())
            if (!validString(file)) return reject("Invalid batch file path.");
    }

    auto runStepsOnCurrentProject = [&](const std::string& fileLabel) -> bool {
        for (rapidjson::SizeType i = 0; i < macroDoc.Size(); ++i) {
            const auto& step = macroDoc[i];
            std::string cmd = step["command"].GetString();
            const auto& paramsStr = serializedParams[i];

            st.lastError.clear();
            bool ok = false;
            std::string outPath;
            if (isExport(cmd)) {
                const auto fmt = cmd.substr(6);
                const auto ext = cmd == "ExportFLAC" ? "flac" : (cmd == "ExportMP3" ? "mp3" : "wav");
                const QFileInfo input(QString::fromStdString(fileLabel));
                const auto dir = fileLabel.empty() ? st.dataDir : input.absolutePath().toStdString();
                const auto stem = fileLabel.empty() ? "macro_output" : input.completeBaseName().toStdString() + "_processed";
                std::set<std::string> usedNames;
                outPath = uniqueExportPath(usedNames, stem, dir, ext);
                int channels = 2;
                if (!fileLabel.empty()) {
                    auto sources = TrackList::Get(*st.project).Any<WaveTrack>();
                    if (!sources.empty() && std::next(sources.begin()) == sources.end())
                        channels = static_cast<int>((*sources.begin())->NChannels());
                }
                ok = au_export_audio(outPath.c_str(), fmt.c_str(), 0.0, channels, false, 0.0, 0.0, nullptr);
            } else {
                ok = au_effect_apply(cmd.c_str(), 0.0, 0.0, -1.0, -1.0, paramsStr.c_str());
            }
            const auto context = fileLabel.empty() ? "" : (" [" + fileLabel + "]");
            logArr.PushBack(jsonStr((ok ? "OK: " : "FAILED: ") + cmd + context
                                    + (ok && !outPath.empty() ? " → " + outPath : "")
                                    + (!ok && !st.lastError.empty() ? " — " + st.lastError : ""), alloc), alloc);
            if (!ok) return false;
        }
        return true;
    };

    bool overallOk = true;
    if (batch_files_json) {
        // P0.9 FIX: Isolate batch processing in a temporary AudacityProject so the user's open
        // session, tracks, and undo history are NEVER destroyed!
        stopStreamAndReset(st);
        struct BatchProjectRestoreGuard {
            EngineState& s;
            std::shared_ptr<AudacityProject> savedProject;
            std::unique_ptr<QLockFile> savedLock;
            std::string savedPath;
            int savedNextColor;
            bool savedLoop;
            double savedLoopStart, savedLoopEnd, savedSpeed;
            std::vector<Track::Holder> savedClipboard;
            double savedT0, savedT1, savedF0, savedF1, savedPlayhead;
            explicit BatchProjectRestoreGuard(EngineState& stRef)
                : s(stRef)
                , savedProject(stRef.project)
                , savedPath(stRef.currentProjectPath)
                , savedNextColor(stRef.nextColorIndex)
                , savedLoop(stRef.loopEnabled)
                , savedLoopStart(stRef.loopStart), savedLoopEnd(stRef.loopEnd)
                , savedSpeed(stRef.playbackSpeed)
                , savedClipboard(std::move(stRef.clipboardTracks))
                , savedT0(stRef.selT0), savedT1(stRef.selT1)
                , savedF0(stRef.selF0), savedF1(stRef.selF1)
                , savedPlayhead(stRef.playheadFallback) {
                // Closing a temporary batch project must not release the
                // reservation for the user's open document.
                savedLock = std::move(s.projectLock);
                s.project.reset();
            }
            ~BatchProjectRestoreGuard() {
                closeProject(s);
                s.project = std::move(savedProject);
                s.projectLock = std::move(savedLock);
                s.currentProjectPath = std::move(savedPath);
                s.nextColorIndex = savedNextColor;
                s.loopEnabled = savedLoop;
                s.loopStart = savedLoopStart;
                s.loopEnd = savedLoopEnd;
                s.playbackSpeed = savedSpeed;
                s.clipboardTracks = std::move(savedClipboard);
                s.syncMasterGain();
                s.selT0 = savedT0; s.selT1 = savedT1;
                s.selF0 = savedF0; s.selF1 = savedF1;
                s.playheadFallback = savedPlayhead;
            }
        };
        BatchProjectRestoreGuard batchGuard(st);
        // A step can omit parameters, using the current dialog values. Start
        // every file with the same values, even when a later step sets them
        // explicitly or a previous file failed. Legacy built-ins also store
        // parameters on the plugin object, outside EffectSettings.
        struct BatchEffect {
            RegisteredEffectEntry& entry;
            EffectSettings settings;
            CommandParameters parameters;
            bool legacy;
            explicit BatchEffect(RegisteredEffectEntry& effect)
                : entry(effect), settings(effect.settings)
                , legacy((effect.family == "Audacity" || effect.family == "Nyquist")
                         && effect.plugin->SaveSettings(settings, parameters))
            {}
            bool restore() {
                entry.settings = settings;
                return !legacy || entry.plugin->LoadSettings(parameters, entry.settings);
            }
        };
        std::map<std::string, BatchEffect> effects;
        for (const auto& step : macroDoc.GetArray()) {
            const std::string cmd = step["command"].GetString();
            if (isExport(cmd)) continue;
            if (!resolveEffectById(st, cmd)) return reject("Could not load " + cmd);
            effects.try_emplace(cmd, *st.effects.at(cmd));
        }
        for (rapidjson::SizeType f = 0; f < filesDoc.Size(); ++f) {
            std::string path = filesDoc[f].GetString();
            ensureProjectOpen(st, 48000.0);
            if (au_import_file(path.c_str(), -1, 0.0)) {
                // Match each batch document to its source before processing
                // or exporting. A fixed project rate resampled even a no-op.
                for (auto* wt : TrackList::Get(*st.project).Any<WaveTrack>()) {
                    ProjectRate::Get(*st.project).SetRate(wt->GetRate());
                    break;
                }
                bool restored = true;
                {
                    auto reset = finally([&] {
                        for (auto& [id, effect] : effects) {
                            try {
                                if (!effect.restore()) restored = false;
                            } catch (...) { restored = false; }
                        }
                    });
                    if (!runStepsOnCurrentProject(path)) overallOk = false;
                }
                if (!restored) return reject("Could not restore effect settings after " + path);
            } else {
                logArr.PushBack(jsonStr("FAILED Import: " + path + " — " + st.lastError, alloc), alloc);
                overallOk = false;
            }
        }
        out.AddMember("ok", overallOk, alloc);
        out.AddMember("log", logArr, alloc);
        return jsonToCString(out);
    }

    overallOk = runStepsOnCurrentProject("");
    out.AddMember("ok", overallOk, alloc);
    out.AddMember("log", logArr, alloc);
    return jsonToCString(out);
    } AU_CATCH_ALL_RET(dupCString("{\"ok\":false,\"log\":[\"Macro execution error\"]}"))
}


bool au_studio::applyLoudnessStep(EngineState& st, const std::string& id, const std::string& params,
                                const std::vector<int64_t>& tracks, double t0, double t1) {
    // Some legacy effects store parameters on the plugin object itself.
    // A fresh EffectSettings alone would change the user's Amplify dialog.
    std::unique_ptr<EffectPlugin> instance;
    if (id == "builtin:Amplify") instance = std::make_unique<au::effects::AmplifyEffect>();
    else if (id == "builtin:Limiter") instance = std::make_unique<au::effects::LimiterEffect>();
    else return false;
    auto* plugin = instance.get();
    auto settings = plugin->MakeSettings();
    if (!updateEffectParams(plugin, settings, params)
        || !executeEffectOnProject(st, plugin, settings, -1, t0, t1, -1, -1, false, &tracks)) {
        st.setError("Unable to apply " + id);
        return false;
    }
    return true;
}
