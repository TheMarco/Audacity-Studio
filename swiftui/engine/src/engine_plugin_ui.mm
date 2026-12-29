// Include AU3 C++ headers BEFORE AppKit so ObjC's `#define Nil nullptr` doesn't collide with TypeList::Nil!
#include "engine_internal.h"
#include "au3-components/EffectAutomationParameters.h"
#include "au3-audio-unit/AudioUnitEffectBase.h"
#include "au3-audio-unit/AudioUnitInstance.h"
#include "au3-audio-unit/AudioUnitUtils.h"
#include "au3-audio-unit/AudioUnitWrapper.h"
#include "au3-realtime-effects/RealtimeEffectList.h"
#include "au3-realtime-effects/RealtimeEffectState.h"
#include "au3-vst3/VST3EffectBase.h"
#include "au3-vst3/VST3Instance.h"
#include "au3-vst3/VST3Wrapper.h"

#include <pluginterfaces/gui/iplugview.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioUnitUtilities.h>
#import <AudioUnit/AudioUnit.h>
#import <AudioUnit/AUCocoaUIView.h>
#import <CoreAudioKit/CoreAudioKit.h>

using namespace au_studio;

// Container view that owns any attached VST3 IPlugView or AudioUnit Cocoa view cleanly
@interface AUStudioPluginHostView : NSView {
@public
    Steinberg::IPtr<Steinberg::IPlugView> vstView;
    std::shared_ptr<EffectInstance> retainedInstance;
    std::shared_ptr<EffectSettingsAccess> settingsAccess;
    std::optional<wxString> initialSettings;
    bool isVstRealtimeEdit;
    AUEventListenerRef auEventListener;
}
@end

static void auRealtimeParamListenerProc(void* inUserData, void*, const AudioUnitEvent* inEvent,
                                        UInt64, AudioUnitParameterValue inParameterValue) {
    if (!inUserData || !inEvent) return;
    AUStudioPluginHostView* host = (__bridge AUStudioPluginHostView*)inUserData;
    if (!host || !host->retainedInstance) return;
    if (auto* auInst = dynamic_cast<AudioUnitInstance*>(host->retainedInstance.get())) {
        auInst->EventListener(inEvent, inParameterValue);
        if (inEvent->mEventType == kAudioUnitEvent_ParameterValueChange && host->settingsAccess) {
            AudioUnitParameterID pid = inEvent->mArgument.mParameter.mParameterID;
            host->settingsAccess->ModifySettings([auInst, pid, inParameterValue](EffectSettings& s) {
                auto& auSettings = AudioUnitWrapper::GetSettings(s);
                auto it = auSettings.values.find(pid);
                if (it != auSettings.values.end() && it->second.has_value()) {
                    const wxString& interned = it->second->first;
                    it->second.emplace(interned, inParameterValue);
                } else {
                    wxString fallback = wxString::Format(wxT("<%x>"), pid);
                    auSettings.values[pid].emplace(auSettings.Intern(fallback), inParameterValue);
                }
                auSettings.mPresetNumber.reset();
                return auInst->MakeMessage(pid, inParameterValue);
            });
        }
    }
}

@implementation AUStudioPluginHostView
- (void)dealloc {
    if (auEventListener) {
        AUListenerDispose(auEventListener);
        auEventListener = nullptr;
    }
    if (isVstRealtimeEdit && retainedInstance) {
        if (auto* vstInst = dynamic_cast<VST3Instance*>(retainedInstance.get())) {
            vstInst->GetWrapper().EndParameterEdit();
        }
        isVstRealtimeEdit = false;
    }
    if (vstView) {
        vstView->removed();
        vstView = nullptr;
    }
    settingsAccess.reset();
    retainedInstance.reset();
}
@end

namespace {

// Native editors can write through the listener before the window closes.
// Compare two live snapshots, never the already-updated rack against itself.
std::optional<wxString> nativeSettings(RealtimeEffectState& state, EffectInstance& instance) {
    auto settings = state.GetSettings();
    if (auto* au = dynamic_cast<AudioUnitInstance*>(&instance)) {
        if (!au->FetchSettings(AudioUnitWrapper::GetSettings(settings), true, true)) return {};
    } else if (auto* vst = dynamic_cast<VST3Instance*>(&instance)) {
        vst->GetWrapper().StoreSettings(settings);
    } else return {};
    CommandParameters parameters;
    wxString values;
    auto* effect = state.GetEffect();
    if (effect && effect->SaveSettings(settings, parameters) && parameters.GetParameters(values))
        return values;
    return {};
}

AUStudioPluginHostView* createAudioUnitCocoaView(AudioUnit unit, std::shared_ptr<EffectInstance> keeper, int* outW, int* outH) {
    if (!unit) return nil;

    NSView* innerView = nil;
    // 1. Try custom Cocoa UI (AUv2 / AUv3)
    PackedArray::Ptr<AudioUnitCocoaViewInfo> viewInfo;
    if (!AudioUnitUtils::GetVariableSizeProperty(unit, kAudioUnitProperty_CocoaUI, viewInfo) && viewInfo) {
        NSURL* bundleLoc = (__bridge NSURL*)viewInfo->mCocoaAUViewBundleLocation;
        NSString* className = (__bridge NSString*)viewInfo->mCocoaAUViewClass[0];
        if (bundleLoc && className) {
            NSBundle* bundle = [NSBundle bundleWithPath:[bundleLoc path]];
            if (bundle) {
                Class viewClass = [bundle classNamed:className];
                if (viewClass && [viewClass conformsToProtocol:@protocol(AUCocoaUIBase)]) {
                    id<AUCocoaUIBase> factory = [[viewClass alloc] init];
                    if (factory) {
                        innerView = [factory uiViewForAudioUnit:unit withSize:NSMakeSize(640, 420)];
                    }
                }
            }
        }
    }

    // 2. Fallback to Apple's native AUGenericView (full real-time parameter UI!)
    if (!innerView) {
        AUGenericView* generic = [[AUGenericView alloc] initWithAudioUnit:unit];
        [generic setShowsExpertParameters:YES];
        innerView = generic;
    }

    if (!innerView) return nil;
    NSSize sz = [innerView frame].size;
    if (sz.width < 200) sz.width = 560;
    if (sz.height < 140) sz.height = 360;
    [innerView setFrame:NSMakeRect(0, 0, sz.width, sz.height)];

    AUStudioPluginHostView* host = [[AUStudioPluginHostView alloc] initWithFrame:NSMakeRect(0, 0, sz.width, sz.height)];
    host->retainedInstance = std::move(keeper); // P0.8 FIX: Always retain instance for both realtime & offline!
    [host addSubview:innerView];
    if (outW) *outW = static_cast<int>(sz.width);
    if (outH) *outH = static_cast<int>(sz.height);
    return host;
}

AUStudioPluginHostView* createVST3CocoaView(VST3Instance* inst, std::shared_ptr<EffectInstance> keeper, int* outW, int* outH) {
    if (!inst) return nil;
    auto controller = inst->vstEditController();
    if (!controller) return nil;

    Steinberg::IPtr<Steinberg::IPlugView> view = Steinberg::owned(controller->createView(Steinberg::Vst::ViewType::kEditor));
    // P0.8 FIX: Steinberg::kResultTrue == 0! The previous `!isPlatformTypeSupported(...)` check was INVERTED!
    if (!view || view->isPlatformTypeSupported(Steinberg::kPlatformTypeNSView) != Steinberg::kResultTrue) {
        return nil;
    }

    Steinberg::ViewRect rect{};
    view->getSize(&rect);
    int w = std::max(360, static_cast<int>(rect.getWidth()));
    int h = std::max(220, static_cast<int>(rect.getHeight()));

    AUStudioPluginHostView* host = [[AUStudioPluginHostView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    host->vstView = view;
    host->retainedInstance = std::move(keeper);

    if (view->attached((__bridge void*)host, Steinberg::kPlatformTypeNSView) != Steinberg::kResultOk) {
        host->vstView = nullptr;
        host->retainedInstance.reset();
        return nil;
    }
    if (outW) *outW = w;
    if (outH) *outH = h;
    return host;
}

} // namespace

extern "C" {

void* au_plugin_ui_create_realtime_view(int64_t track_id, int slot_index, int* out_width, int* out_height) {
    @try {
        try {
            auto& st = EngineState::get();
            std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
            if (!st.project) return nullptr;

            RealtimeEffectList* list = (track_id < 0)
                ? &RealtimeEffectList::Get(*st.project)
                : (st.findWaveTrack(track_id) ? &RealtimeEffectList::Get(*st.findWaveTrack(track_id)) : nullptr);
            if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return nullptr;

            auto state = list->GetStateAt(static_cast<size_t>(slot_index));
            auto instance = state->GetInstance();
            if (!instance) return nullptr;
            auto access = state->GetAccess();

            AUStudioPluginHostView* host = nil;
            if (auto* auInst = dynamic_cast<AudioUnitInstance*>(instance.get())) {
                host = createAudioUnitCocoaView(auInst->GetAudioUnit(), instance, out_width, out_height);
                if (host) {
                    host->settingsAccess = access;
                    // Attach live AudioUnit parameter listener so native Cocoa UI edits stream directly to DSP!
                    AUEventListenerRef listener = nullptr;
                    if (AUEventListenerCreate(auRealtimeParamListenerProc, (__bridge void*)host,
                                              CFRunLoopGetMain(), kCFRunLoopDefaultMode,
                                              0.02f, 0.02f, &listener) == noErr && listener) {
                        AudioUnit unit = auInst->GetAudioUnit();
                        auInst->ForEachParameter([&](const AudioUnitWrapper::ParameterInfo&, AudioUnitParameterID paramID) {
                            AudioUnitEvent ev{};
                            ev.mEventType = kAudioUnitEvent_ParameterValueChange;
                            ev.mArgument.mParameter.mAudioUnit = unit;
                            ev.mArgument.mParameter.mParameterID = paramID;
                            ev.mArgument.mParameter.mScope = kAudioUnitScope_Global;
                            ev.mArgument.mParameter.mElement = 0;
                            AUEventListenerAddEventType(listener, (__bridge void*)host, &ev);
                            return true;
                        });
                        host->auEventListener = listener;
                    }
                }
            } else if (auto* vstInst = dynamic_cast<VST3Instance*>(instance.get())) {
                if (access) {
                    vstInst->GetWrapper().BeginParameterEdit(*access);
                }
                host = createVST3CocoaView(vstInst, instance, out_width, out_height);
                if (host) {
                    host->settingsAccess = access;
                    host->isVstRealtimeEdit = (access != nullptr);
                } else if (access) {
                    vstInst->GetWrapper().EndParameterEdit();
                }
            }

            if (host) host->initialSettings = nativeSettings(*state, *instance);
            return host ? (__bridge_retained void*)host : nullptr;
        } AU_CATCH_ALL_RET(nullptr)
    } @catch (NSException* ex) {
        EngineState::get().setError(ex.reason ? [ex.reason UTF8String] : "Native plugin UI error");
        return nullptr;
    }
}

bool au_plugin_ui_commit_realtime_view(void* view_handle, int64_t track_id, int slot_index) {
    @try {
        try {
            auto& st = EngineState::get();
            std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
            if (!view_handle || !st.project) return false;

            NSView* rawView = (__bridge NSView*)view_handle;
            if (![rawView isKindOfClass:[AUStudioPluginHostView class]]) return false;
            AUStudioPluginHostView* host = (AUStudioPluginHostView*)rawView;
            if (!host->retainedInstance) return false;

            RealtimeEffectList* list = (track_id < 0)
                ? &RealtimeEffectList::Get(*st.project)
                : (st.findWaveTrack(track_id) ? &RealtimeEffectList::Get(*st.findWaveTrack(track_id)) : nullptr);
            if (!list || slot_index < 0 || static_cast<size_t>(slot_index) >= list->GetStatesCount()) return false;

            auto state = list->GetStateAt(static_cast<size_t>(slot_index));
            auto access = state->GetAccess();
            if (!access || !host->settingsAccess || !access->IsSameAs(*host->settingsAccess)) return false;

            auto current = nativeSettings(*state, *host->retainedInstance);
            if (current && current == host->initialSettings) {
                access->Flush();
                return true;
            }
            bool ok = false;
            if (auto* auInst = dynamic_cast<AudioUnitInstance*>(host->retainedInstance.get())) {
                access->ModifySettings([&](EffectSettings& s) {
                    ok = auInst->FetchSettings(AudioUnitWrapper::GetSettings(s), true, true);
                    return nullptr;
                });
                access->Flush();
            } else if (auto* vstInst = dynamic_cast<VST3Instance*>(host->retainedInstance.get())) {
                access->ModifySettings([&](EffectSettings& s) {
                    vstInst->GetWrapper().StoreSettings(s);
                    ok = true;
                    return nullptr;
                });
                access->Flush();
            }
            if (ok) {
                if (auto* lane = st.findWaveTrack(track_id)) lane->SetStudioRender({});
                st.pushUndo("Edited Plug-in", "Edit FX");
                host->initialSettings = std::move(current);
            }
            return ok;
        } AU_CATCH_ALL_RET(false)
    } @catch (NSException* ex) {
        EngineState::get().setError(ex.reason ? [ex.reason UTF8String] : "Failed to commit realtime plugin UI");
        return false;
    }
}

void* au_plugin_ui_create_offline_view(const char* plugin_id, int* out_width, int* out_height) {
    @try {
        try {
            auto& st = EngineState::get();
            std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
            if (!plugin_id) return nullptr;

            std::string pid(plugin_id);
            auto* plugin = resolveEffectById(st, pid);
            auto* settings = resolveEffectSettings(st, pid);
            if (!plugin || !settings) return nullptr;
            auto instance = plugin->MakeInstance();
            if (!instance) return nullptr;

            NSView* view = nil;
            if (auto* auInst = dynamic_cast<AudioUnitInstance*>(instance.get())) {
                auInst->StoreSettings(*plugin, AudioUnitWrapper::GetSettings(*settings));
                view = createAudioUnitCocoaView(auInst->GetAudioUnit(), instance, out_width, out_height);
            } else if (auto* vstInst = dynamic_cast<VST3Instance*>(instance.get())) {
                vstInst->GetWrapper().FetchSettings(*settings, false);
                view = createVST3CocoaView(vstInst, instance, out_width, out_height);
            }
            return view ? (__bridge_retained void*)view : nullptr;
        } AU_CATCH_ALL_RET(nullptr)
    } @catch (NSException* ex) {
        EngineState::get().setError(ex.reason ? [ex.reason UTF8String] : "Native offline plugin UI error");
        return nullptr;
    }
}

bool au_plugin_ui_commit_offline_view(void* view_handle, const char* plugin_id) {
    @try {
        try {
            auto& st = EngineState::get();
            std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
            if (!view_handle || !plugin_id) return false;

            NSView* rawView = (__bridge NSView*)view_handle;
            if (![rawView isKindOfClass:[AUStudioPluginHostView class]]) return false;
            AUStudioPluginHostView* host = (AUStudioPluginHostView*)rawView;
            if (!host->retainedInstance) return false;

            std::string pid(plugin_id);
            auto* settings = resolveEffectSettings(st, pid);
            if (!settings) return false;

            if (auto* auInst = dynamic_cast<AudioUnitInstance*>(host->retainedInstance.get())) {
                return auInst->FetchSettings(AudioUnitWrapper::GetSettings(*settings), true, true);
            } else if (auto* vstInst = dynamic_cast<VST3Instance*>(host->retainedInstance.get())) {
                vstInst->GetWrapper().StoreSettings(*settings);
                return true;
            }
            return false;
        } AU_CATCH_ALL_RET(false)
    } @catch (NSException* ex) {
        EngineState::get().setError(ex.reason ? [ex.reason UTF8String] : "Failed to commit offline plugin UI");
        return false;
    }
}

void au_plugin_ui_destroy_view(void* view_handle) {
    @try {
        try {
            if (!view_handle) return;
            NSView* view = (__bridge_transfer NSView*)view_handle;
            [view removeFromSuperview];
        } AU_CATCH_ALL_VOID()
    } @catch (NSException*) {}
}

} // extern "C"
