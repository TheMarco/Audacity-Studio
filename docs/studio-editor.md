# Editing and recording in Audacity Studio

**Neural Hub.** In Audacity Studio 4.2.0 for Mac, choose **Audacity Studio → Manage Hub Connections…** to see the shared list of providers. Use the Audio Generation panel to create and review a reference tone. Other generation tools continue to use their existing accounts.

**Shared Help preview.** Open **Ask Audacity Studio** in Help on Mac or click **Ask** in the desktop toolbar. Try “Why can’t I hear anything?” or “How do I remove hiss?” and click **Show me**. The guide shows the next control and explains missing steps. **Why?** gives a listening tip. Choose **Ask about this** for follow-ups or **Done** to stop. [Guide details](../guides/README.md) Choose **Stuck?** for a check you can try at the current step.

These workflows are available in [Mac 4.1.1](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.1.1) and [Windows and Linux 0.5.1](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1). Use the illustrated [Mac manual](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#takes) or [Windows and Linux manual](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#takes) for the controls in your edition.

## Start here

On macOS, choose **Find Commands** with **Option + Command + K**. On Windows and Linux, use **Ctrl + Shift + P**. Search by task, such as “cut without closing the gap.” Click a shortcut to change it. Check the active selection and transport if an action is unavailable.

| What to try | How to use it |
| --- | --- |
| Organize a session | Drag track headers to reorder them. Use the clip controls to rename, color, mute, lock, type a position or nudge. Pick the snap targets you need. Move a trimmed clip to another track and extend its edges. |
| Check an edit | Select a hesitation and audition the cut before deleting anything. Use temporary solo to check one voice, then clear solos. Use Mono and Dim to check the monitor mix. The export retains its original channels and level. |
| Reuse work | Pin a project in Recent. Use Locate if it moves. Open a second file in a new tab. Each tab keeps its own editing history. Save a template for repeat work or save a named version for level-matched listening and opening a separate copy. |
| Place audio | Preview a file, set In and Out and insert that passage. Drop files onto a lane or stack stems at one time. Pair two mono tracks as left and right. |
| Edit a waveform | Use Paste Special to insert, overwrite or mix at independent levels. Paste to New creates a document. Choose a single stereo channel for same-length changes. Collect separate ranges for one gain or silence edit. |
| Edit across tracks | Select and group clips. Choose which tracks and markers should follow a ripple edit. Shape both sides of a crossfade, loop a phrase or fit a music bed to a duration and audition the join. |
| Edit a conversation | Import timed captions or word data. Search a phrase, audition the proposed cuts and choose which to apply. Include every speaking microphone in silence detection. Refresh ducking after moving dialogue. |
| Clean up sound | Review individual defects, listen to the change, mark or skip uncertain repairs, and find similar sounds using an example. Use speech cleanup for sibilance, plosives, clicks and breaths. Use the spectral brush to target a smaller area. |
| Mix | Reuse an effects rack, process one clip, create a submix and send shared effects. Arm Touch or Latch before riding a parameter. Freeze a processed track to reduce playback load and unfreeze to revise it. |
| Record | Assign inputs to tracks, check the metronome and set a punch range. Record multiple passes and choose phrases from takes. On Mac these commands are under **Transport**. |
| Synchronize | Turn on J/K/L shuttle for reverse, stop and forward. Pin a marker to time or attach it to a clip. Use a muted reference picture and step frames. Waveform alignment estimates a fixed offset. Check drift before accepting a long take. |
| Deliver | Check selection statistics, save an edited audio copy, reuse an export preset or queue mixes, stems and marked ranges. For batch loudness matching check the measured output and any warnings before delivery. |

## Keep clips in sync

**Time Lock** protects a clip’s position, source offset and boundaries. Unlock the clip before moving, slipping, trimming, splitting, joining or removing it. A ripple edit or an insertion earlier in the session can also move a locked clip. Studio stops the edit if that would happen. You can still mute the clip, adjust its gain or silence audio in place without changing its timing.

An attached marker follows the section containing its start after a split. If you move that section, then extend the other section to reveal the same source audio, the marker stays with the section you moved. Pinned markers stay at their timeline positions.

On Mac, **Join** keeps shared clip settings, alternate takes and attached markers. It preserves one-frame gaps and gain changes, including when you split and join again at the same cut. If the clips have different mute states, colors, effects or groups, resolve those differences before joining. Convert loops to ordinary clips first.

Duplicating a Mac track creates independent clip groups. Time Lock protects the track from removal, stereo pairing and replacement during mixdown. Choose **Mix and Render to New Track** to keep the originals.

When Join or an effect such as Normalize renders a pitch or speed change into the audio, Studio keeps the original recorded passes as detached takes. You can copy a pass to a muted track at the adjusted punch position. Studio disables direct replacement because the original recording may no longer line up with the processed audio.

Pasting audio before a stereo punch shifts the take by the inserted duration. You can switch takes after joining both original sections of a punch back together. If part was replaced or removed, copy the detached take to a muted track instead.

On Windows and Linux, **Copy**, **Cut** and **Duplicate** keep the clip’s mute state and recorded takes. **Split Cut** leaves a gap in the selected clip. Other clips that overlap that time range stay intact. Use **Paste** to keep clip effects or mute. **Paste Special** requires an unmuted source and destination.

## Review the render queue

Check source names and output presets before rendering. Both editors number duplicate names, and the Windows and Linux editor also prefixes Windows device names with an underscore. If saved export presets cannot be read, neither editor replaces them with an empty collection. You can still choose settings manually. On Windows and Linux, check the destination before repeating an export that reported a settings warning.

## Move a session between editors

Keep the original project with its alternate passes. Use a Mac Audacity project or an .asdp session on Windows or Linux to resume editing in the same editor. Export aligned WAV tracks and a reference mix for a handoff. Import those files at the same start time. A rendered handoff carries audio but leaves editable take choices, plug-in settings and routing in the original project.

| Task | Mac | Windows and Linux |
| --- | --- | --- |
| Record a replacement | Transport → Punch Recording & Loop Takes | Edit → Punch recording and loop takes |
| Combine passes | Transport → Choose Takes | Edit → Choose takes |
| Route tracks and write automation | Multitrack → Routing & Sends or Track Automation | Edit → Routing & sends or Track automation |
| Freeze a track | Multitrack → Freeze Track | Track inspector → Freeze |
| Render several files | File → Export → Render Queue | Media → Render queue |
| Match finished files | Analyze → Match Loudness Across Files | Media → Match loudness across files |

In both queues a stem can include a muted track. Review the source list. Mac queue stems include master processing. On Windows and Linux, queued stems include their buses and returns and bypass the master rack. A reference mix helps the next editor hear the intended result.

Before recording a live session, check the selected channel on each armed input, monitor on headphones and play back a short test. Audio interface and driver combinations vary, particularly on Windows and Linux.
