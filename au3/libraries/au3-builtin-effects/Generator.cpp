/**********************************************************************

  Audacity: A Digital Audio Editor

  Generator.cpp

  Effects that generate audio can derive from Generator.

  Dominic Mazzoni
  Vaughan Johnson

**********************************************************************/

#include "Generator.h"
#include "au3-effects/EffectOutputTracks.h"

#include "au3-wave-track/WaveTrack.h"
#include "au3-wave-track/WaveTrackUtilities.h"

#include "au3-track/TimeWarper.h"

bool Generator::Process(EffectInstance&, EffectSettings& settings)
{
    const auto duration = settings.extra.GetDuration();

    // Set up mOutputTracks.
    // This effect needs all for sync-lock grouping.
    EffectOutputTracks outputs { *mTracks, GetType(), { { mT0, mT1 } } };

    // Iterate over the tracks
    bool bGoodResult = true;
    int ntrack = 0;

    outputs.Get().Any().VisitWhile(bGoodResult,
                                   [&](auto&& fallthrough){
        return [&](WaveTrack& track) {
            if (!track.GetSelected()) {
                return fallthrough();
            }

            if (duration > 0.0) {
                // Create a temporary track
                auto copy = WaveTrackUtilities::EmptyCopy(track, WaveTrackUtilities::RealtimeEffectsCopy::Ref);
                // Fill with data
                if (!GenerateTrack(settings, *copy)) {
                    bGoodResult = false;
                }
                if (bGoodResult) {
                    copy->Flush();
                    PasteTimeWarper warper { mT1, mT0 + duration };
                    constexpr auto merge = true;
                    // Use the effect's explicit range, also for headless hosts.
                    track.ClearAndPaste(mT0, mT1, *copy, mPreserveUnderlyingClipBoundaries, merge, &warper);
                } else {
                    return;
                }
            } else {
                // If the duration is zero, there's no need to actually
                // generate anything
                bool moveClips = false;
                track.Clear(mT0, mT1, moveClips);
            }

            ntrack++;
        };
    });

    if (bGoodResult) {
        outputs.Commit();
        mT1 = mT0 + duration; // Update selection.
    }

    return bGoodResult;
}
