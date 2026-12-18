// Include AU3 C++ headers BEFORE AppKit so ObjC's `#define Nil nullptr` doesn't collide with TypeList::Nil!
#include "engine_internal.h"
#include "au3-audio-unit/AudioUnitEffectBase.h"
#include "au3-audio-unit/AudioUnitInstance.h"
#include "au3-audio-unit/AudioUnitUtils.h"
#include "au3-realtime-effects/RealtimeEffectList.h"
#include "au3-realtime-effects/RealtimeEffectState.h"
#include "au3-vst3/VST3EffectBase.h"
#include "au3-vst3/VST3Instance.h"

#include <pluginterfaces/gui/iplugview.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>

#import <AppKit/AppKit.h>
#import <AudioUnit/AudioUnit.h>
#import <AudioUnit/AUCocoaUIView.h>
#import <CoreAudioKit/CoreAudioKit.h>

using namespace au_studio;

// Container view that owns any attached VST3 IPlugView or AudioUnit Cocoa view cleanly
@interface AUStudioPluginHostView : NSView {
@public
    Steinberg::IPtr<Steinberg::IPlugView> vstView;
    std::shared_ptr<EffectInstance> retainedInstance;
}
@end

@implementation AUStudioPluginHostView
- (void)dealloc {
    if (vstView) {
        vstView->removed();
        vstView = nullptr;
    }
    retainedInstance.reset();
}
@end

namespace {

NSView* createAudioUnitCocoaView(AudioUnit unit, int* outW, int* outH) {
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
    [host addSubview:innerView];
    if (outW) *outW = static_cast<int>(sz.width);
    if (outH) *outH = static_cast<int>(sz.height);
    return host;
}

NSView* createVST3CocoaView(VST3Instance* inst, std::shared_ptr<EffectInstance> keeper, int* outW, int* outH) {
    if (!inst) return nil;
    auto controller = inst->vstEditController();
    if (!controller) return nil;

    Steinberg::IPtr<Steinberg::IPlugView> view = Steinberg::owned(controller->createView(Steinberg::Vst::ViewType::kEditor));
    if (!view || !view->isPlatformTypeSupported(Steinberg::kPlatformTypeNSView)) {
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
        return nil;
    }
    if (outW) *outW = w;
    if (outH) *outH = h;
    return host;
}

} // namespace

extern "C" {

void* au_plugin_ui_create_realtime_view(int64_t track_id, int slot_index, int* out_width, int* out_height) {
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

    NSView* view = nil;
    if (auto* auInst = dynamic_cast<AudioUnitInstance*>(instance.get())) {
        view = createAudioUnitCocoaView(auInst->GetAudioUnit(), out_width, out_height);
        if ([view isKindOfClass:[AUStudioPluginHostView class]]) {
            ((AUStudioPluginHostView*)view)->retainedInstance = instance;
        }
    } else if (auto* vstInst = dynamic_cast<VST3Instance*>(instance.get())) {
        view = createVST3CocoaView(vstInst, instance, out_width, out_height);
    }

    return view ? (__bridge_retained void*)view : nullptr;
}

void* au_plugin_ui_create_offline_view(const char* plugin_id, int* out_width, int* out_height) {
    auto& st = EngineState::get();
    std::lock_guard<std::recursive_mutex> lock(st.apiMutex);
    if (!plugin_id) return nullptr;

    auto* plugin = resolveEffectById(st, std::string(plugin_id));
    if (!plugin) return nullptr;
    auto instance = plugin->MakeInstance();
    if (!instance) return nullptr;

    NSView* view = nil;
    if (auto* auInst = dynamic_cast<AudioUnitInstance*>(instance.get())) {
        view = createAudioUnitCocoaView(auInst->GetAudioUnit(), out_width, out_height);
    } else if (auto* vstInst = dynamic_cast<VST3Instance*>(instance.get())) {
        view = createVST3CocoaView(vstInst, instance, out_width, out_height);
    }
    return view ? (__bridge_retained void*)view : nullptr;
}

void au_plugin_ui_destroy_view(void* view_handle) {
    if (!view_handle) return;
    NSView* view = (__bridge_transfer NSView*)view_handle;
    [view removeFromSuperview];
}

} // extern "C"
