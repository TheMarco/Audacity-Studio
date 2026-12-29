#include "engine_internal.h"

#include "au3-audio-io/AudioIO.h"
#include "au3-import-export/ExportPluginHelpers.h"
#include "au3-numeric-formats/ProjectTimeSignature.h"
#include "au3-project-file-io/ProjectFileIO.h"
#include "au3-project-history/ProjectHistory.h"
#include "au3-project-history/UndoManager.h"
#include "au3-project-rate/ProjectRate.h"
#include "au3-stretching-sequence/TempoChange.h"
#include "au3-tags/Tags.h"
#include "au3-xml/XMLAttributeValueView.h"
#include "au3-xml/XMLWriter.h"

#include <algorithm>
#include <chrono>

namespace au_studio {
namespace {
// Keep the last saved blocks alive independently of undo history. An edit
// after Undo can remove the saved state from that history. Project ownership
// also keeps temporary batch sessions separate from the editor.
struct StudioProject final : ClientData::Base {
    Observer::Subscription trackAdded;
    TrackListHolder saved;
    float masterGainDb = 0;
    std::string picture;
    std::string buses;
    bool recoveryPending = false;
    bool recoveryFailed = false;
    std::chrono::steady_clock::time_point nextRecovery{};
};

const AttachedProjectObjects::RegisteredFactory studioKey{
    [](AudacityProject&) { return std::make_shared<StudioProject>(); }
};

StudioProject& studio(AudacityProject& project) {
    return project.AttachedObjects::Get<StudioProject>(studioKey);
}

const ExportPluginHelpers::MasterGainDb::Scope exportMasterGain{
    [](const AudacityProject& project) {
        return studio(const_cast<AudacityProject&>(project)).masterGainDb;
    }
};

const ProjectFileIORegistry::AttributeWriterEntry writeMasterGain{
    [](const AudacityProject& project, XMLWriter& writer) {
        const auto& data = studio(const_cast<AudacityProject&>(project));
        writer.WriteAttr(wxT("studio_master_gain_db"), data.masterGainDb);
        if (!data.buses.empty()) writer.WriteAttr(wxT("studio_buses"), wxString::FromUTF8(data.buses));
        if (!data.picture.empty()) writer.WriteAttr(wxT("studio_picture"), wxString::FromUTF8(data.picture));
    }
};
const ProjectFileIORegistry::AttributeReaderEntries readMasterGain{
    &studio, {
        {"studio_buses", [](auto& settings, auto value) {
            auto text = value.ToString();
            if (text.size() <= 65536) settings.buses = std::move(text);
        }},
        {"studio_picture", [](auto& settings, auto value) {
            auto text = value.ToString();
            if (text.size() <= 8192) settings.picture = std::move(text);
        }},
        {"studio_master_gain_db", [](auto& settings, auto value) {
            const auto gain = value.Get(0.0f);
            if (std::isfinite(gain)) settings.masterGainDb = std::clamp(gain, -60.0f, 12.0f);
        }}
    }
};

// AU4 stores one-based palette indices. Zero on a clip inherits its track.
// Keep this attachment independent of the upstream Qt track-editing UI.
struct StudioColor final : TrackAttachment {
    int index = 0;
    void CopyTo(Track& track) const override;
    void WriteXMLAttributes(XMLWriter& writer) const override {
        if (index > 0) writer.WriteAttr(wxT("colorindex"), index);
    }
    bool HandleXMLAttribute(const std::string_view& name, const XMLAttributeValueView& value) override {
        if (name != "colorindex") return false;
        index = value.Get(0);
        return true;
    }
};
const AttachedTrackObjects::RegisteredFactory colorKey{
    [](Track&) { return std::make_shared<StudioColor>(); }
};
void StudioColor::CopyTo(Track& track) const {
    track.AttachedTrackObjects::Get<StudioColor>(colorKey).index = index;
}

// AU3 tracks and tags have their own restorers. These project-wide settings
// would otherwise survive undo even though the history cursor moves.
struct ProjectSettingsUndo final : UndoStateExtension {
    double rate, tempo;
    int upper, lower;
    float gain;
    std::string picture;
    std::string buses;
    RealtimeEffectList master;
    // AU3 backup tracks and rack lists copy pointers to live slots. Preserve
    // committed settings separately so edits cannot rewrite earlier states.
    std::vector<std::pair<std::shared_ptr<RealtimeEffectState>, EffectSettings>> slotSettings;

    void remember(RealtimeEffectList& rack) {
        for (size_t i = 0; i < rack.GetStatesCount(); ++i) {
            auto state = rack.GetStateAt(i);
            if (state && state->GetEffect()) slotSettings.emplace_back(state, state->GetSettings());
        }
    }

    explicit ProjectSettingsUndo(AudacityProject& project)
        : rate(ProjectRate::Get(project).GetRate())
        , tempo(ProjectTimeSignature::Get(project).GetTempo())
        , upper(ProjectTimeSignature::Get(project).GetUpperTimeSignature())
        , lower(ProjectTimeSignature::Get(project).GetLowerTimeSignature())
        , gain(studio(project).masterGainDb)
        , picture(studio(project).picture)
        , buses(studio(project).buses)
        , master(RealtimeEffectList::Get(project)) {
        remember(master);
        for (auto* track : TrackList::Get(project).Any<WaveTrack>())
            remember(RealtimeEffectList::Get(*track));
    }

    void RestoreUndoRedoState(AudacityProject& project) override {
        ProjectRate::Get(project).SetRate(rate);
        auto& ts = ProjectTimeSignature::Get(project);
        ts.SetTempo(tempo);
        ts.SetUpperTimeSignature(upper);
        ts.SetLowerTimeSignature(lower);
        studio(project).masterGainDb = gain;
        studio(project).picture = picture;
        studio(project).buses = buses;
        RealtimeEffectList::Get(project) = master;
        // Restore using the slot identity, independent of track restorer
        // order, rack reordering and removal. The stream is stopped here.
        for (const auto& [state, settings] : slotSettings) {
            auto access = state->GetAccess();
            access->Set(EffectSettings(settings));
            access->Flush();
        }
    }
};
const UndoRedoExtensionRegistry::Entry<ProjectSettingsUndo> settingsUndo{
    [](AudacityProject& project) { return std::make_shared<ProjectSettingsUndo>(project); }
};
} // namespace

void initializeTrackTempo(AudacityProject& project) {
    // AU3 requires a project tempo even on tracks without tempo-following
    // clips. Loaded tracks already exist when the observer is installed.
    auto& tracks = TrackList::Get(project);
    const auto initialize = [&project](Track& track) {
        if (!GetProjectTempo(track))
            DoProjectTempoChange(track, ProjectTimeSignature::Get(project).GetTempo());
    };
    for (auto* track : tracks) initialize(*track);
    studio(project).trackAdded = tracks.Subscribe([initialize](const TrackListEvent& event) {
        if (event.mType == TrackListEvent::ADDITION) {
            if (const auto track = event.mpTrack.lock()) initialize(*track);
        }
    });
}

TrackListHolder& savedTracks(AudacityProject& project) {
    return studio(project).saved;
}

bool setTrackColor(Track& track, int color) {
    auto& index = track.AttachedTrackObjects::Get<StudioColor>(colorKey).index;
    const auto next = ((color % 10) + 10) % 10 + 1;
    if (index == next) return false;
    index = next;
    return true;
}

int trackColor(Track& track, int fallback) {
    auto& color = track.AttachedTrackObjects::Get<StudioColor>(colorKey);
    if (color.index <= 0) setTrackColor(track, fallback);
    return (color.index - 1) % 10;
}

std::string projectBuses(const AudacityProject& project) {
    return studio(const_cast<AudacityProject&>(project)).buses;
}

// Use a clean metadata source so no picture references, tags, selection
// or other episode-specific project attributes enter a reusable template.
std::shared_ptr<AudacityProject> templateSettings(AudacityProject& project) {
    auto result = AudacityProject::Create();
    Tags::Get(*result).Clear();
    ProjectRate::Get(*result).SetRate(ProjectRate::Get(project).GetRate());
    const auto& source = ProjectTimeSignature::Get(project);
    auto& dest = ProjectTimeSignature::Get(*result);
    dest.SetTempo(source.GetTempo());
    dest.SetUpperTimeSignature(source.GetUpperTimeSignature());
    dest.SetLowerTimeSignature(source.GetLowerTimeSignature());
    studio(*result).masterGainDb = studio(project).masterGainDb;
    studio(*result).buses = studio(project).buses;
    return result;
}

void EngineState::setBuses(std::string value) {
    studio(*project).buses = std::move(value);
}

std::string EngineState::picture() const {
    return project ? studio(*project).picture : std::string{};
}

void EngineState::setPicture(std::string value) {
    studio(*project).picture = std::move(value);
}

float EngineState::masterGainDb() const {
    return project ? studio(*project).masterGainDb : 0.0f;
}

void EngineState::setMasterGainDb(float gain) {
    studio(*project).masterGainDb = gain;
    syncMasterGain();
}

void EngineState::syncMasterGain() const {
    if (auto* aio = AudioIO::Get()) {
        int source = 0;
        float input = 1, output = 1;
        aio->GetMixer(&source, &input, &output);
        const float gain = dbToLinear(masterGainDb());
        if (gain != output) aio->SetMixer(source, input, gain);
    }
}

void EngineState::pushMixerUndo(const std::string& control, int64_t trackId) {
    if (recordingTake) {
        recordingTake->pendingEdits = true;
        return;
    }
    const auto description = control + " " + std::to_string(trackId);
    ProjectHistory::Get(*project).PushState(
        TranslatableString::untranslatable(description.c_str()),
        TranslatableString::untranslatable(control.c_str()),
        UndoPush::CONSOLIDATE | UndoPush::NOAUTOSAVE);
    studio(*project).recoveryPending = true;
    flushPendingRecovery();
}

void EngineState::resetRecoveryTimer(bool pending) {
    auto& settings = studio(*project);
    settings.recoveryPending = pending;
    if (!pending) settings.recoveryFailed = false;
    settings.nextRecovery = {};
}

bool EngineState::recoveryWriteFailed() const {
    return project && studio(*project).recoveryFailed;
}

void EngineState::flushPendingRecovery() {
    if (!project || recordingTake) return;
    auto& settings = studio(*project);
    if (!settings.recoveryPending) return;
    const auto now = std::chrono::steady_clock::now();
    if (now < settings.nextRecovery) return;

    // Save the first fader movement immediately. The event pump picks up
    // the last movement even when a short drag ends between writes.
    settings.nextRecovery = now + std::chrono::milliseconds(250);
    try {
        auto& io = ProjectFileIO::Get(*project);
        const bool dirty = UndoManager::Get(*project).UnsavedChanges();
        if (dirty ? io.AutoSave() : (!io.IsModified() || io.AutoSaveDelete())) {
            settings.recoveryPending = settings.recoveryFailed = false;
            return;
        }
    } catch (...) {
        // Undo history already contains this edit. Retry the recovery write
        // separately, just as for a write that returned false.
    }
    settings.recoveryFailed = true;
    settings.nextRecovery = now + std::chrono::seconds(5);
}

void EngineState::restoreHistory(unsigned int index) {
    auto& history = ProjectHistory::Get(*project);
    // AU3's optional autosave runs before the history restorers. Capture
    // the state after restoration, clearing the autosave at the saved state.
    history.SetStateTo(index, false);
    history.SetDirty(UndoManager::Get(*project).UnsavedChanges());
    syncSelectionFromViewInfo();
    resetRecoveryTimer(true);
    flushPendingRecovery();
}
} // namespace au_studio
