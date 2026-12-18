#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-audio-unit/AudioUnitEffectBase.h"
#include "au3-audio-unit/AudioUnitEffectsModule.h"
#include "au3-audio-unit/AudioUnitInstance.h"
#include "au3-audio-unit/AudioUnitWrapper.h"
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
#include <QFileInfo>
#include <algorithm>
#include <set>
#include <sstream>

namespace au_studio {

namespace {

// ============================================================================
// Category Mapping (Audition-style clean studio categories)
// ============================================================================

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
        p.AddMember("max", vmax, alloc);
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

class JsonApplyVisitor final : public SettingsVisitor {
public:
    explicit JsonApplyVisitor(const rapidjson::Document& d) : doc(d) {}

    void Define(bool& var, const wxChar* key, bool, bool, bool, bool) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsBool()) var = doc[k.c_str()].GetBool();
    }
    void Define(size_t& var, const wxChar* key, int, int vmin, int vmax, int) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = static_cast<size_t>(std::clamp(doc[k.c_str()].GetInt(), vmin, vmax));
    }
    void Define(int& var, const wxChar* key, int, int vmin, int vmax, int) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = std::clamp(doc[k.c_str()].GetInt(), vmin, vmax);
    }
    void Define(float& var, const wxChar* key, float, float vmin, float vmax, float) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = std::clamp(static_cast<float>(doc[k.c_str()].GetDouble()), vmin, vmax);
    }
    void Define(double& var, const wxChar* key, float, float vmin, float vmax, float) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = std::clamp(doc[k.c_str()].GetDouble(), double(vmin), double(vmax));
    }
    void Define(double& var, const wxChar* key, double, double vmin, double vmax, double) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = std::clamp(doc[k.c_str()].GetDouble(), vmin, vmax);
    }
    void Define(wxString& var, const wxChar* key, wxString, wxString, wxString, wxString) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsString())
            var = utf8ToWx(doc[k.c_str()].GetString());
    }
    void DefineEnum(int& var, const wxChar* key, int, const EnumValueSymbol[], size_t nStrings) override {
        std::string k = wxToUtf8(wxString(key));
        if (doc.HasMember(k.c_str()) && doc[k.c_str()].IsNumber())
            var = std::clamp(doc[k.c_str()].GetInt(), 0, static_cast<int>(nStrings) - 1);
    }

    const rapidjson::Document& doc;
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

std::unique_ptr<AudioUnitEffectsModule> g_auModule;
std::unique_ptr<VST3EffectsModule> g_vst3Module;
std::unique_ptr<NyquistEffectsModule> g_nyqModule;
std::string g_lastNyquistOutput;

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
    entry->effectType = static_cast<int>(plugin->GetType());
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

void appendNyquistMessage(const std::string& msg) {
    if (msg.empty()) return;
    if (!g_lastNyquistOutput.empty()) g_lastNyquistOutput += "\n";
    g_lastNyquistOutput += msg;
}

const std::string& getLastEffectMessage() {
    return g_lastNyquistOutput;
}

void clearLastEffectMessage() {
    g_lastNyquistOutput.clear();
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
            g_lastNyquistOutput = msg.translated().toStdString();
        }
    );

    g_auModule = std::make_unique<AudioUnitEffectsModule>();
    g_auModule->Initialize();

    g_vst3Module = std::make_unique<VST3EffectsModule>();
    g_vst3Module->Initialize();

    g_nyqModule = std::make_unique<NyquistEffectsModule>();
    g_nyqModule->Initialize();
}

void shutdownPluginProviders() {
    if (g_nyqModule) { g_nyqModule->Terminate(); g_nyqModule.reset(); }
    if (g_vst3Module) { g_vst3Module->Terminate(); g_vst3Module.reset(); }
    if (g_auModule) { g_auModule->Terminate(); g_auModule.reset(); }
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
                            entry->effectType = static_cast<int>(ep->GetType());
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

    // ========================================================================
    // 4. ALL Installed macOS VST3 Plugins (via au3-vst3)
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
                            entry->effectType = static_cast<int>(ep->GetType());
                            entry->category = "VST3 (" + (entry->vendor.empty() ? "Plugin" : entry->vendor) + ")";
                            entry->realtime = (ep->RealtimeSupport() != EffectDefinitionInterface::RealtimeSince::Never);
                            entry->hasNativeUI = true;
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
        if (entry.family == "AudioUnit" && g_auModule) {
            loaded = g_auModule->LoadPlugin(utf8ToWx(entry.pluginPath));
        } else if (entry.family == "VST3" && g_vst3Module) {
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
        const auto& nyqSettings = NyquistBase::GetSettings(settings);
        const auto& ctrls = nyqSettings.controls;
        for (const auto& c : ctrls) {
            rapidjson::Value p(rapidjson::kObjectType);
            p.AddMember("key", jsonStr(wxToUtf8(c.var), alloc), alloc);
            p.AddMember("label", jsonStr(wxToUtf8(c.name), alloc), alloc);
            p.AddMember("unit", jsonStr(wxToUtf8(c.label), alloc), alloc);
            if (c.type == NYQ_CTRL_INT || c.type == NYQ_CTRL_INT_TEXT) {
                p.AddMember("type", jsonStr("int", alloc), alloc);
                p.AddMember("value", static_cast<int>(std::round(c.val)), alloc);
                p.AddMember("min", static_cast<int>(std::round(c.low)), alloc);
                p.AddMember("max", static_cast<int>(std::round(c.high)), alloc);
                p.AddMember("step", 1, alloc);
            } else if (c.type == NYQ_CTRL_CHOICE) {
                p.AddMember("type", jsonStr("enum", alloc), alloc);
                p.AddMember("value", static_cast<int>(std::round(c.val)), alloc);
                rapidjson::Value opts(rapidjson::kArrayType);
                for (const auto& ch : c.choices) {
                    opts.PushBack(jsonStr(wxToUtf8(ch.StrippedTranslation()), alloc), alloc);
                }
                p.AddMember("options", opts, alloc);
            } else if (c.type == NYQ_CTRL_STRING || c.type == NYQ_CTRL_FILE || c.type == NYQ_CTRL_TEXT) {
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
        doc.AddMember("params", visitor.params, alloc);
    }

    rapidjson::StringBuffer sb;
    rapidjson::Writer<rapidjson::StringBuffer> w(sb);
    doc.Accept(w);
    return std::string(sb.GetString(), sb.GetSize());
}

bool applyJsonParamsToEffect(EffectPlugin* plugin, EffectSettings& settings, const std::string&, const std::string& json) {
    if (!plugin || json.empty()) return false;
    rapidjson::Document doc;
    doc.Parse(json.c_str());
    if (doc.HasParseError() || !doc.IsObject()) return false;

    // Optional generator duration override
    if (doc.HasMember("__duration") && doc["__duration"].IsNumber()) {
        double dur = doc["__duration"].GetDouble();
        if (dur > 0.0 && std::isfinite(dur)) {
            settings.extra.SetDuration(dur);
        }
    }

    if (auto* nyq = dynamic_cast<NyquistBase*>(plugin)) {
        auto& nyqSettings = NyquistBase::GetSettings(settings);
        for (auto& c : nyqSettings.controls) {
            std::string k = wxToUtf8(c.var);
            if (!doc.HasMember(k.c_str())) continue;
            const auto& v = doc[k.c_str()];
            if (v.IsNumber()) c.val = v.GetDouble();
            else if (v.IsString()) c.valStr = utf8ToWx(v.GetString());
        }
        return true;
    }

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
            return true;
        });
        if (any) auSettings.mPresetNumber.reset();
        return true;
    }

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
                        int idx = std::clamp(v.GetInt(), 0, static_cast<int>(vp.enumValues.size()) - 1);
                        norm = static_cast<double>(idx) / static_cast<double>(vp.enumValues.size() - 1);
                    } else {
                        norm = std::clamp(vp.toNormalized(v.GetDouble()), 0.0, 1.0);
                    }
                } else {
                    continue;
                }
                VST3ParameterExtraction::setParameterValue(vstInst, vp.id, norm, nullptr);
                any = true;
            }
            if (any) vstInst->GetWrapper().StoreSettings(settings);
            return true;
        }
        return false;
    }

    JsonApplyVisitor visitor(doc);
    bool ok = plugin->VisitSettings(visitor, settings);
    if (ok) {
        // Trigger AU3 CapturedParameters::PostSet hooks (e.g., ToneGenBase::PostSet syncing freq1/amp1)
        CommandParameters parms;
        if (plugin->SaveSettings(settings, parms)) {
            plugin->LoadSettings(parms, settings);
        }
    }
    return ok;
}

} // namespace au_studio

using namespace au_studio;

extern "C" {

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
        return applyJsonParamsToEffect(plugin, it->second->settings, it->second->family, params_json);
    } AU_CATCH_ALL_RET(false)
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

        wxString target = utf8ToWx(preset_name);
        if (target == wxT("Factory Defaults")) {
            return plugin->LoadFactoryDefaults(it->second->settings).has_value();
        }
        auto presets = plugin->GetFactoryPresets();
        for (size_t i = 0; i < presets.size(); ++i) {
            if (presets[i] == target) {
                return plugin->LoadFactoryPreset(static_cast<int>(i), it->second->settings).has_value();
            }
        }
        return plugin->LoadUserPreset(UserPresetsGroup(target), it->second->settings).has_value();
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
        return plugin->SaveUserPreset(UserPresetsGroup(utf8ToWx(preset_name)), it->second->settings);
    } AU_CATCH_ALL_RET(false)
}

static bool executeEffectOnProject(EngineState& st, EffectPlugin* plugin, EffectSettings& settings,
                                   int64_t targetTrackId, double t0, double t1, double f0, double f1, bool isNoiseProfile) {
    if (!st.project || !plugin) return false;
    // P0.5 FIX: Stop playback before destructive track mutation so AudioIO can never read freed blocks!
    if (!isNoiseProfile && plugin->GetType() != EffectTypeAnalyze) {
        stopStreamAndReset(st);
    }

    auto& list = TrackList::Get(*st.project);
    double rate = ProjectRate::Get(*st.project).GetRate();

    // P0.7 FIX: When targetTrackId >= 0, isolate track selection ONLY to that track.
    // Save by TrackId (NEVER raw Track*!) because AU3 DoEffect replaces Track objects in TrackList!
    struct TrackSelectionGuard {
        EngineState& state;
        std::vector<std::pair<int64_t, bool>> saved;
        bool active = false;
        explicit TrackSelectionGuard(EngineState& s) : state(s) {}
        void isolate(TrackList& tl, int64_t tid) {
            if (tid < 0) return;
            active = true;
            for (Track* t : tl) {
                int64_t id = static_cast<int64_t>(t->GetId());
                saved.emplace_back(id, t->GetSelected());
                t->SetSelected(id == tid);
            }
        }
        ~TrackSelectionGuard() {
            if (active) {
                for (auto& [id, wasSel] : saved) {
                    if (Track* t = state.findTrack(id)) t->SetSelected(wasSel);
                }
            }
        }
    };
    TrackSelectionGuard selGuard(st);
    if (targetTrackId >= 0) {
        if (!st.findWaveTrack(targetTrackId)) {
            st.setError("Target track not found");
            return false;
        }
        selGuard.isolate(list, targetTrackId);
    }

    // Ensure at least one WaveTrack exists for generators
    if (plugin->GetType() == EffectTypeGenerate) {
        bool hasSelectedWave = !list.Selected<WaveTrack>().empty();
        if (!hasSelectedWave) {
            if (list.Any<WaveTrack>().empty()) {
                auto& factory = WaveTrackFactory::Get(*st.project);
                auto wt = factory.Create(2, floatSample, rate);
                wt->SetName(plugin->GetName().translated().toStdString().c_str());
                wt->SetSelected(true);
                list.Add(wt);
            } else {
                (*list.Any<WaveTrack>().begin())->SetSelected(true);
            }
        }
        if (t1 <= t0) {
            double dur = settings.extra.GetDuration();
            if (dur <= 0.0) dur = 5.0;
            t1 = t0 + dur;
        }
        settings.extra.SetDuration(t1 - t0);
    } else {
        // For Process / Analyze: ensure selection & selected tracks exist
        if (list.Selected<WaveTrack>().empty()) {
            for (WaveTrack* wt : list.Any<WaveTrack>()) wt->SetSelected(true);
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
    auto finder = EffectBase::DefaultInstanceFinder(*plugin);
    bool ok = plugin->DoEffect(settings, finder, rate, &list, &factory, region,
                               EffectManager::kConfigured, nullptr);
    if (ok && !isNoiseProfile) {
        std::string ename = plugin->GetName().translated().toStdString();
        st.pushUndo("Applied " + ename, ename);
    }
    return ok;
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
            if (!applyJsonParamsToEffect(plugin, it->second->settings, it->second->family, params_json)) {
                st.setError("Invalid effect parameter JSON");
                return false;
            }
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

bool au_noise_reduction_capture_profile(double t0, double t1) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        if (!st.project || !st.noiseReductionEffect || t1 <= t0) return false;

        auto* nr = dynamic_cast<au::effects::NoiseReductionEffect*>(st.noiseReductionEffect.get());
        if (!nr) return false;
        auto it = st.effects.find("builtin:Noise Reduction");
        EffectSettings& settings = (it != st.effects.end()) ? it->second->settings : st.noiseReductionSettings;
        au::effects::NoiseReductionEffect::GetSettings(settings).mDoProfile = true;
        bool ok = executeEffectOnProject(st, nr, settings, -1, t0, t1, -1.0, -1.0, true);
        au::effects::NoiseReductionEffect::GetSettings(settings).mDoProfile = false;
        st.hasNoiseProfile = (ok && nr->mStatistics != nullptr);
        return st.hasNoiseProfile;
    } AU_CATCH_ALL_RET(false)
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

    g_lastNyquistOutput.clear();
    try {
        NyquistBase prompt(NYQUIST_WORKER_ID);
        prompt.SetCommand(utf8ToWx(code));
        auto settings = prompt.MakeSettings();
        bool ok = executeEffectOnProject(st, &prompt, settings, -1, t0, t1, f0, f1, false);
        doc.AddMember("ok", ok, alloc);
        doc.AddMember("output", jsonStr(g_lastNyquistOutput, alloc), alloc);
        doc.AddMember("error", jsonStr(ok ? "" : st.lastError, alloc), alloc);
    } catch (const std::exception& e) {
        doc.AddMember("ok", false, alloc);
        doc.AddMember("output", jsonStr(g_lastNyquistOutput, alloc), alloc);
        doc.AddMember("error", jsonStr(e.what(), alloc), alloc);
    }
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
        if (!resolveEffectById(st, pid)) {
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
        list->MoveEffect(static_cast<size_t>(from_index), static_cast<size_t>(to_index));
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
        auto access = state->GetAccess();
        if (access) {
            access->ModifySettings([active](EffectSettings& s) {
                s.extra.SetActive(active);
                return nullptr;
            });
            access->Flush();
        } else {
            state->SetActive(active);
        }
        st.markDirty();
        return true;
    } AU_CATCH_ALL_RET(false)
}

bool au_rtfx_set_rack_active(int64_t track_id, bool active) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list) return false;
        list->SetActive(active);
        st.markDirty();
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
        std::string fam = st.effects.count(pid) ? st.effects[pid]->family : "Audacity";

        auto access = state->GetAccess();
        if (access) {
            bool applied = false;
            auto liveInst = state->GetInstance();
            access->ModifySettings([&](EffectSettings& s) -> std::unique_ptr<EffectInstance::Message> {
                applied = applyJsonParamsToEffect(plugin, s, fam, params_json);
                if (applied) {
                    if (auto* auInst = dynamic_cast<AudioUnitInstance*>(liveInst.get())) {
                        auInst->StoreSettings(*plugin, AudioUnitWrapper::GetSettings(s));
                    } else if (auto* vstInst = dynamic_cast<VST3Instance*>(liveInst.get())) {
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

bool au_rtfx_flush_params(int64_t track_id, int slot_index) {
    try {
        auto& st = EngineState::get();
        std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
        auto* list = rackForTrackId(st, track_id);
        if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;
        auto state = list->GetStateAt(static_cast<size_t>(slot_index));
        if (auto access = state->GetAccess()) {
            access->Flush();
            st.markDirty();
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
        auto liveInst = state->GetInstance();
        access->ModifySettings([&](EffectSettings& s) {
            if (target == wxT("Factory Defaults")) {
                loaded = plugin->LoadFactoryDefaults(s).has_value();
            } else {
                auto presets = plugin->GetFactoryPresets();
                bool matchedFactory = false;
                for (size_t i = 0; i < presets.size(); ++i) {
                    if (presets[i] == target) {
                        loaded = plugin->LoadFactoryPreset(static_cast<int>(i), s).has_value();
                        matchedFactory = true;
                        break;
                    }
                }
                if (!matchedFactory) {
                    loaded = plugin->LoadUserPreset(UserPresetsGroup(target), s).has_value();
                }
            }
            if (loaded) {
                if (auto* auInst = dynamic_cast<AudioUnitInstance*>(liveInst.get())) {
                    auInst->StoreSettings(*plugin, AudioUnitWrapper::GetSettings(s));
                } else if (auto* vstInst = dynamic_cast<VST3Instance*>(liveInst.get())) {
                    vstInst->GetWrapper().FetchSettings(s, false);
                }
            }
            return nullptr;
        });
        if (loaded) {
            access->Flush();
            st.markDirty();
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
        return plugin->SaveUserPreset(UserPresetsGroup(utf8ToWx(preset_name)), state->GetSettings());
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

    if (!macro_json || !macro_json[0]) {
        out.AddMember("ok", false, alloc);
        out.AddMember("log", logArr, alloc);
        return jsonToCString(out);
    }

    rapidjson::Document macroDoc;
    macroDoc.Parse(macro_json);
    if (macroDoc.HasParseError() || !macroDoc.IsArray()) {
        out.AddMember("ok", false, alloc);
        logArr.PushBack(jsonStr("Invalid macro JSON array", alloc), alloc);
        out.AddMember("log", logArr, alloc);
        return jsonToCString(out);
    }

    auto runStepsOnCurrentProject = [&](const std::string& fileLabel) -> bool {
        bool allOk = true;
        for (rapidjson::SizeType i = 0; i < macroDoc.Size(); ++i) {
            const auto& step = macroDoc[i];
            if (!step.IsObject() || !step.HasMember("command") || !step["command"].IsString()) continue;
            std::string cmd = step["command"].GetString();
            std::string paramsStr;
            if (step.HasMember("params") && step["params"].IsObject()) {
                rapidjson::StringBuffer sb;
                rapidjson::Writer<rapidjson::StringBuffer> w(sb);
                step["params"].Accept(w);
                paramsStr = std::string(sb.GetString(), sb.GetSize());
            }

            bool ok = false;
            if (cmd == "ExportWAV" || cmd == "ExportFLAC" || cmd == "ExportMP3") {
                std::string fmt = (cmd == "ExportFLAC") ? "FLAC" : (cmd == "ExportMP3" ? "MP3" : "WAV");
                std::string ext = (cmd == "ExportFLAC") ? "flac" : (cmd == "ExportMP3" ? "mp3" : "wav");
                std::string outPath;
                if (fileLabel.empty()) {
                    outPath = st.dataDir + "/macro_output." + ext;
                } else {
                    wxFileName fn(utf8ToWx(fileLabel));
                    std::string dir = wxToUtf8(fn.GetPath());
                    std::string stem = wxToUtf8(fn.GetName());
                    outPath = (dir.empty() ? "" : (dir + "/")) + stem + "_processed." + ext;
                }
                ok = au_export_audio(outPath.c_str(), fmt.c_str(), 0.0, 2, false, 0.0, 0.0, nullptr);
            } else {
                ok = au_effect_apply(cmd.c_str(), 0.0, 0.0, -1.0, -1.0, paramsStr.c_str());
            }
            logArr.PushBack(jsonStr((ok ? "OK: " : "FAILED: ") + cmd + (fileLabel.empty() ? "" : (" [" + fileLabel + "]")), alloc), alloc);
            if (!ok) allOk = false;
        }
        return allOk;
    };

    bool overallOk = true;
    if (batch_files_json && batch_files_json[0]) {
        rapidjson::Document filesDoc;
        filesDoc.Parse(batch_files_json);
        if (!filesDoc.HasParseError() && filesDoc.IsArray() && !filesDoc.Empty()) {
            // P0.9 FIX: Isolate batch processing in a temporary AudacityProject so the user's open
            // session, tracks, and undo history are NEVER destroyed!
            stopStreamAndReset(st);
            struct BatchProjectRestoreGuard {
                EngineState& s;
                std::shared_ptr<AudacityProject> savedProject;
                std::string savedPath;
                std::unordered_map<int64_t, int> savedTrackColors;
                std::unordered_map<int64_t, int> savedClipColors;
                int savedNextColor;
                double savedT0, savedT1, savedF0, savedF1, savedPlayhead;

                explicit BatchProjectRestoreGuard(EngineState& stRef)
                    : s(stRef)
                    , savedProject(stRef.project)
                    , savedPath(stRef.currentProjectPath)
                    , savedTrackColors(stRef.trackColors)
                    , savedClipColors(stRef.clipColors)
                    , savedNextColor(stRef.nextColorIndex)
                    , savedT0(stRef.selT0), savedT1(stRef.selT1)
                    , savedF0(stRef.selF0), savedF1(stRef.selF1)
                    , savedPlayhead(stRef.playheadFallback) {
                    s.project.reset();
                }
                ~BatchProjectRestoreGuard() {
                    if (s.project) {
                        UndoManager::Get(*s.project).ClearStates();
                        ProjectFileIO::Get(*s.project).CloseProject();
                        s.project.reset();
                    }
                    s.project = std::move(savedProject);
                    s.currentProjectPath = std::move(savedPath);
                    s.trackColors = std::move(savedTrackColors);
                    s.clipColors = std::move(savedClipColors);
                    s.nextColorIndex = savedNextColor;
                    s.selT0 = savedT0; s.selT1 = savedT1;
                    s.selF0 = savedF0; s.selF1 = savedF1;
                    s.playheadFallback = savedPlayhead;
                }
            };
            BatchProjectRestoreGuard batchGuard(st);

            for (rapidjson::SizeType f = 0; f < filesDoc.Size(); ++f) {
                if (!filesDoc[f].IsString()) continue;
                std::string path = filesDoc[f].GetString();
                ensureProjectOpen(st, 48000.0);
                if (au_import_file(path.c_str(), -1, 0.0)) {
                    if (!runStepsOnCurrentProject(path)) overallOk = false;
                } else {
                    logArr.PushBack(jsonStr("FAILED Import: " + path, alloc), alloc);
                    overallOk = false;
                }
            }
            out.AddMember("ok", overallOk, alloc);
            out.AddMember("log", logArr, alloc);
            return jsonToCString(out);
        }
    }

    overallOk = runStepsOnCurrentProject("");
    out.AddMember("ok", overallOk, alloc);
    out.AddMember("log", logArr, alloc);
    return jsonToCString(out);
    } AU_CATCH_ALL_RET(dupCString("{\"ok\":false,\"log\":[\"Macro execution error\"]}"))
}

} // extern "C"
