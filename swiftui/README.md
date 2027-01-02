# Audacity Studio 4.2.0 for macOS

**Mac suite 0.2.7, build 19.** Connect a local agent and stop recording. Ask for a new sound through Neural Hub. Review any charges, then audition the returned WAV and choose **Add Track** or **Discard**. The standalone and Desktop Preview versions use separate downloads.


**Neural Creative Suite 0.2.5** · Choose **Create in Neural Hub…** from Audio Generation on Mac or AI Studio on Windows and Linux. Select an audio tool. Review the returned audio before adding a track. Choose the provider account and review the inputs before you approve **Run once**. Each run may cost credits. If no file arrives, check the provider’s history before trying again.


**Audacity Studio** is a native macOS **SwiftUI + Metal** audio workstation modeled on **Adobe Audition**, built on **Audacity 4.0.2's C++ AU3 engine** (`libAudacityEngine.dylib`).

[Mac manual](https://themarco.github.io/Audacity-Studio/manual/?platform=mac) · [Keyboard shortcuts](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#shortcuts)

## Neural Hub development build

The Mac installer includes Neural Hub and requires a compatible copy to complete setup. Open **Audacity Studio → Manage Hub Connections…** to connect a provider. Use **AI & MCP → AI & MCP Studio (Audio Generation)… → Create in Neural Hub…** to review a reference tone. Existing provider sign-ins and recording stay in Audacity Studio. The public 4.1.1 download is unchanged.

In the [shared guides](../guides/README.md), click **?** next to Export or choose **Help → Ask Audacity Studio**. To soften a word, ask how to make a phrase quieter and choose **Show me**. Drag over the word in the upper waveform. The guide points to **Range Gain**. Try −3 dB and click **Apply**. The manual runs on this Mac, including when Hub is closed. Build with the matching SDK to include the new reader. Choose **Stuck?** for a check you can try at the current step.

## Fixes in 4.1.1

- Stop works during rapid seeks. This fixes a separate freeze from the one addressed in 4.1.0.
- **Join Clips** keeps short gaps, fades and abrupt level changes. Splitting and joining again at the same edit keeps the levels on either side.
- Pasting before a stereo punch keeps the take aligned. If a join only contains part of the punch, use **Transport → Choose Takes → Copy to Muted Track** to audition it separately.
- Duplicated tracks have independent clip groups. A time lock prevents deleting the track or replacing it during a mixdown. Choose **Mix and Render to New Track** to keep the originals.
- The render queue handles repeated file names more quickly. If Studio cannot read your preset collection, it leaves it untouched and shows a warning when you try to change it.

## Introduced in 4.1.0

Use **Option + Command + K** for Find Commands. Open recordings in separate tabs, save templates or named versions, and preview a source range before inserting it.

- **Transport → Recording Inputs** assigns microphones to tracks. For another pass at one phrase, select it inside a clip and use **Transport → Punch Recording & Loop Takes**. Return to **Choose Takes** to revise the performance. [Comping guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#takes)
- **Edit → Sync by Waveform** aligns two recordings by a fixed offset. Use **Speech Edits** for timed transcripts or pauses, then refresh music ducking. [Speech guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#dialogue)
- **Multitrack** has clip effects, reference picture, routing and sends, track automation and freeze. Time Lock protects a clip’s timing and boundaries. Join checks for incompatible settings and keeps alternate takes. [Mixing guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#routing)
- **File → Export → Render Queue** makes mixes, aligned stems and chapters with the selected output presets. Mac queue stems include master effects. **Analyze → Match Loudness Across Files** checks finished files as a set. [Delivery guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#delivery)

Version 4.1.0 also addressed the [Core Audio Stop freeze](../docs/engine-updates.md#mac-410--stop-freeze). See the [editor guide](../docs/studio-editor.md) for recording and project compatibility.

## Open files from Finder

Control-click a recording or movie and choose **Open With → Audacity Studio**. Studio adds the supported audio streams to the current session. Start a new multitrack session first to keep the recording separate. Open an SRT or VTT file to import timed labels.

Double-click an `.aup3` or `.aup4` project to open it. Finder opens use the same recovery and unsaved-edit prompts as **File → Open Project**. Some audio and movie codecs require FFmpeg.

## Software updates

Open **Audacity Studio → Check for Updates…** to check immediately, adjust the daily check and automatic installation options, or skip a release. Signed updates download in the background and install on the next normal quit. Cancelling quit keeps the session open and the current version in place. Older versions through 4.0.4 need one manual upgrade. See [shipping updates](../packaging/AUTOMATIC_UPDATES.md) for the release procedure.

## Saving a project safely

Since 4.0.11, Studio protects the existing project if a first save fails while replacing it. If a save fails, leave the session open, free up space and use **File → Save Project As…** with a fresh name. Reopen the copy and check the end of the recording before removing any older files.

## Recording recovery

If a close was interrupted and you find `_compact_back` or `_compact_temp` files, back up the whole project folder before reopening it. If you still use 4.0.10, update first. Mac 4.0.11 leaves previous recovery copies and their journals in place.

After a move or an incomplete sync, Studio checks for recovery files from an earlier project with the same name. Leave any `-wal`, `-shm` and `-journal` files intact. If Studio reports a conflict, use **Save Project As…** with another name. See the [illustrated project guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#export).

Press **Stop** before saving, undoing or editing audio. You can add markers and adjust the mix during a take. Closing a project or quitting while recording asks for confirmation.

If **Recording stopped · Take not saved** appears, Studio has stopped capturing audio. Leave the project open, free up disk space, click **Retry** and save. Check the end of your take before continuing. **Discard Recording** permanently removes only the pending take after confirmation.

**Check recording** includes the time of the first detected input dropout. Listen there before continuing. Studio fills known gaps with silence to keep the rest of the take in time. A device may report a dropout without saying how many frames went missing.

## Importing recordings

Supported audio streams in one movie open on separate tracks. Leading silence in the movie’s edit list preserves the timing of delayed dialogue. Fragmented AAC without reliable gapless information can include a little encoder padding. Listen to the start before trimming it.

Studio checks declared media lengths before attaching a decoded track. An incomplete stem cancels the entire group. Download the file again and retry. Some streams do not declare a length, so also check the end of interrupted recordings by ear.

## Export resolution

If you exported AIFF with Mac 4.0.10, re-export from your original project. That release wrote 8-bit AIFF. Changing the bit depth of an existing export cannot restore the missing detail.

Studio defaults to 16-bit PCM for WAV, AIFF and FLAC. The **Bit Depth** menu also offers 24-bit PCM for all three and 32-bit float for WAV and AIFF. The same setting applies to mixes, selections, tracks and markers.

## Architecture

- **`swiftui/engine/`** — Headless C++ / Objective-C++ AU3 engine shared library (`libAudacityEngine.dylib`) + C ABI ([`include/audacity_engine.h`](engine/include/audacity_engine.h)):
  - Links Audacity 4.0.2's `au3/libraries`, `au3/modules/import-export`, `src/effects/builtin_collection`, `libnyquist`, `vst_sdk_3`, `au3-audio-unit`, PortAudio/CoreAudio, SoXR, SoundTouch, SBSMS, and SQLite `.aup3`/`.aup4` project storage without QtQuick/QML or wxWidgets GUI.
  - Registers all built-in C++ effects, generators, and analyzers, all bundled Nyquist `.ny` plugins + Nyquist Prompt IDE, macOS Audio Units (with native Cocoa UI hosting), and VST3 plugins (with native `IPlugView` NSView hosting).
- **`swiftui/app/`** — Native macOS SwiftUI + Metal frontend (`Swift 6.2+`, macOS 14+ Apple Silicon):
  - **120fps Metal GPU Shaders** ([`AudioShaders.metal`](app/Sources/AudacityStudio/Shaders/AudioShaders.metal)) for anti-aliased Peak+RMS waveforms and Adobe Audition Magma/Cyan/Grayscale STFT Spectral Frequency Display.
  - **Multitrack Editor**: Pixel-locked scrolling time ruler, Audition track headers (`M`/`S`/`R`/`I`, pan knob, gain slider, FX badge, mini-meter, automation & spectral toggles), Move / Time Select / Razor / Razor-All / Slip / Envelope / Spectral Box / Time-Stretch tools, fade handles, equal-power crossfades, AU3 volume automation overlays, marker tracks, and drag-and-drop import.
  - **Waveform + Spectral Frequency Editor**: Split dual-channel Metal waveform + spectrogram, Spectral Marquee selection with Spectral Delete/EQ/Noise Print capture, and Audition's floating *Adjust Amplitude* HUD.
  - **Real-Time Multitrack Mixer, Effects Rack & Precision Analysis**: 16-slot per-track & Master Bus real-time FX rack, vertical studio dB faders, live vDSP FFT RTA spectrum, stereo Lissajous phase scope, Dynamics & EQ curve visualizers, Plot Spectrum, WCAG 2.0 Contrast analyzer, Export & Export Multiple, Import Raw, Metadata editor, Macros/Batch processing, and Hardware Preferences.

## Requirements (macOS Apple Silicon)

- macOS 14.0+ (arm64) & Xcode Command Line Tools (Swift 6.2 or newer, `clang++`)
- Python 3 for packaging native libraries, plus `uv` or Python 3.12 for freezing AI Audio Tools. The finished app includes the helper and Qt. Users do not need a Python environment for the built-in tools.
- `cmake`, `ninja`, and Homebrew `qtbase` (for `Qt6::Core`/`Network`/`Gui` used by `au3-strings`, `au3-network-manager`, `au3-musehub`; QtQuick/QML is **not** required):
  ```bash
  brew install cmake ninja qtbase
  ```

## Build & Run

```bash
git clone --recurse-submodules https://github.com/TheMarco/Audacity-Studio.git
cd Audacity-Studio

# Build headless AU3 C++ engine + SwiftUI Metal app + package Audacity Studio.app
./swiftui/scripts/build_app.sh

# Launch the native macOS app
open "swiftui/dist/Audacity Studio.app"
```

Set `STUDIO_DIST_DIR` to an absolute output directory to keep an existing app in `swiftui/dist`. The build and signing scripts use the same directory.

### Editing workspace

The LCD shows project settings even before you add audio. A new session starts at 120 BPM, 4/4 and 48 kHz. Click the tempo area to set the grid tempo and time signature. The LCD does not analyze imported songs for their tempo.

Use **Workspace** to switch between Multitrack, Spectral Edit, Mastering, and Voice / Podcast. The three buttons next to Workspace toggle the sidebar, bottom panel, and Inspector. Drag their dividers to resize, or double-click a divider to restore its default. Focus Editor hides the panels temporarily. The **More tools** (…) menu holds the demo session, Nyquist, macros, audio preferences, AI & MCP Studio, and Agent Hub.

**Save Workspace As…** creates a named layout on this Mac. **Update** saves changes to the current layout. **Save … as Startup** also selects the layout for launch. Layouts remember panel sizes and tabs, editor, rack target, track height, follow mode, grid, time format, spectral settings, and Inspector solo mode. Reset a built-in layout or rename and delete a custom layout from Workspace. Deleting a layout leaves the project open.

Use the magnifying glass in **Media** to filter files and tracks together. Open the **Inspector** on the right to keep Media or the FX Rack visible on the left. Use its (…) menu to move it to the sidebar or switch on **Solo Sections**. Option-click a section header to toggle solo mode for that section. Clip and Selection controls appear when applicable.

| Action | Shortcut |
| --- | --- |
| Waveform or Multitrack | ⌘1 or ⌘2 |
| Toggle Mixer or Meters & Scope | ⌘3 or ⌘4 |
| Focus editor or restore panels | ⌥⌘0 |
| Toggle sidebar | ⌥⌘S |
| Toggle Inspector or show FX Rack | ⌥⌘I or ⌥⌘F |
| Previous or next audio track, keeping the time selection | ⌥⌘↑ or ⌥⌘↓ |
| Go to the previous or next clip on this track | ⌥⌘← or ⌥⌘→ |
| Fit session or zoom to selection | ⌘0 or ⌘E |
| Toggle snapping | G |

The grid menu sets the note division. Drag a clip header to move it, its edges to trim, or the diamonds on a hovered or selected clip to fade. A ruler guide shows the proposed edit position or fade duration. Hold Option to bypass the grid while moving, trimming, or selecting time in Multitrack.

In the Inspector, type gain in dB, pan in percent, or selection endpoints in seconds. Press Return to apply or Escape to cancel. Negative pan values move left. When a slider, knob or fader has keyboard focus, use the arrow keys to adjust it, Return to reset it and Escape to release focus.

### Split a clip into stems on your Mac

Right-click a waveform in **Waveform** or a clip in **Multitrack** and choose **Split Stems…**. Choose 2 parts (vocals and instrumental), 4 (vocals, drums, bass and other) or 6 (adds guitar and piano). This processes the entire clip you clicked, including its trims. The first use downloads a [Demucs](https://github.com/SplitFireAI/demucs-swift) model. The 2- and 4-part options share a model. Your audio stays on your Mac and no provider credits are required.

Studio places each part on a separate stereo track at the clip’s original start time. **Mute original track** also mutes any other clips on that track, so Studio leaves it off by default on multi-clip tracks. With this option off the new tracks start muted. One Undo removes the stems and restores the original track.

#### Acceleration and model choices

Under **Separate**, choose **Vocals & instrumental** or **4 stems** to switch between Standard and Fine-tuned Demucs. The fine-tuned model runs one pass per isolated part. **6 stems** uses its own model. Native inference runs in the bundled **StudioStemWorker** helper with overlapping windows. Studio stops the helper on sustained memory pressure, a stall or cancellation.

On Apple Silicon, leave **Engine** on **Automatic · Apple Silicon** for accelerated local separation with Standard, Fine-tuned and six-stem Demucs. Fine-tuned vocals loads just the vocal model. Fine-tuned four-stem separation runs all four models in sequence and reuses the same Metal Performance Shaders Graph and input spectrum. Both engines use the same download and preserve clip timing. Small numerical differences are expected.

Studio uses the original engine if the installed weights differ from the supported files or acceleration is unavailable at setup. Choose **Original · Demucs** to compare results or retry after a GPU error. For **Lead & backing vocals** and **Individual drums**, the **Demucs engine** setting applies to the first stage. The optional Audio Separator tool runs the second stage. Standalone **BS-RoFormer** uses only Audio Separator.

**Include more clips** queues other project clips. Studio splits them one at a time. **Cancel** stops the current clip and keeps completed ones. **Resume Queue** retries unfinished clips while the sheet remains open. Each completed clip has its own Undo.

The progress bar covers the entire queue. If you mute a soloed source, every clip in that queue inherits Solo on its new tracks. For queues split with 4.0.10, check the Solo buttons on the stems of the second and later clips from that track before exporting. Enable Solo on any missing parts.

The optional local [Audio Separator CLI](https://github.com/nomadkaraoke/python-audio-separator#installation) and FFmpeg enable three more choices. **BS-RoFormer** isolates vocals. **Lead & backing vocals** uses Mel-Band RoFormer on the Demucs vocal track and keeps the instrumental. **Individual drums** runs DrumSep on the Demucs drum track, returning kick, snare, toms, hi-hat, ride, crash and the remaining mix.

With uv installed, use `uv tool install --python 3.12 'audio-separator[cpu]==0.49.2'`. Studio looks in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`. Use **Choose Tool…** to point to another local `audio-separator` executable. The CLI may download models on first use. Review the chosen model’s terms before use.

### AI Audio Tools

The signed app includes the background audio helper. Download models on first use. ComfyUI requires a separate local installation.

When building from source, use `scripts/build_app.sh` to include the helper. SwiftPM by itself builds the editor without that helper. The script creates a Python 3.12 environment under the engine build directory. To use an existing environment with [the required packages](../desktop/stems/requirements.txt), set `STUDIO_AUDIO_PYTHON` to its Python executable.

Select a range inside one clip and choose **Effects → AI Audio Tools…**. Use **Speech Cleanup** without a noise print, **Voice Isolation** for the main speaker, **Speech Detail** for a narrowband source or **Rebuild Peaks** for short flat tops. **Effects → Neural Quantize…** aligns recorded attacks to a rhythmic grid or a reference track. Expand **Detection & linked tracks** to move other microphones with the same timing. One Undo restores every affected clip, including any pitch or speed settings rendered by the edit.

Open **AI & MCP → Model Manager…** to download, verify, repair or remove models. Built-in tools work offline with the required files in place. See the [Mac walkthrough](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#local-audio) or the [processing guide](../docs/local-audio-tools.md) for ComfyUI setup, model sources, limits and test commands.

### Restore audio

**Mac 4.1.1** groups the tools beside the editor. Open **Restore** in the sidebar or choose **Effects → Show Audio Restoration**. Check the named track and range at the top. With no time selection, the panel targets the entire track. Right-click a clip and choose **Restore Audio** to target just that clip or a selection inside it.

**Mac 4.0.6** has individual effects. Select a passage and choose **Effects → Nyquist Plugins → Clip fix**. Choose **Analyze → Quick Clipping Scan (3 Samples)** to mark potential clipping, or see the [Mac restoration guide](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#restoration) for other repairs.

- **Clipping** finds runs of three or more full-scale samples in either channel. Inspect the first 256 regions without changing the selection. Leave some clean audio around the damage. Start with a **Clip threshold** of 95% of the peak level. **Apply Clip Fix** lowers the entire target range by the chosen headroom (9 dB by default) and estimates missing peaks. A clean scan can miss clipping in a recording that was later turned down.
- **Noise Reduction** learns from a short selection of background noise alone. Choose **Capture Noise Print**, then select the passage to clean or click **Clear** for the entire track.
- **Clicks & Pops** removes repeated clicks in passages longer than 4,096 samples. For one glitch, zoom in and select 1–128 damaged samples with clean audio beside them, then choose **Repair**.
- **Spectral Repair** works on a box drawn in the spectrogram. Use **Reduce Band** to turn the sound down or **Spectral Delete** to remove it.

Scanning in the sidebar leaves markers and audio unchanged. After applying a repair, play through both ends of the edit to check for a level change. Compare with **Undo** (⌘Z) and **Redo** (⇧⌘Z).

### Repair a click

In **Waveform**, place the playhead at the click and right-click the waveform to choose **Repair…**. Use **Zoom In on Waveform**, drag across just the damaged samples, then reopen **Repair…** and choose **Repair Selection**. Leave clean audio on at least one side. The limit is 128 samples (about 2.67 ms at 48 kHz).

### Connect Suno

Open **More tools (…) → AI & MCP Studio → Connect → Music & SFX** and choose **Sign in with Suno**. Approve the connection in your browser. Studio opens **Create**. Choose **Song**, type a description or try one of the example prompts, then click **Create song**. Use **My lyrics** for your own words and a separate music style. Instrumentals, sound effects, and loops each have their own settings.

Creating music uses Suno credits. In **Results**, click **Listen** to open Suno’s player inside Studio, then press Play. For clips without a song link, **Play** requests a stream if your connection allows it. Previewing never requests a paid download. **Recent songs** opens the latest songs from your Suno library, including songs from earlier sessions. Use **Get MP3** to bring the full mix into Studio.

For separate tracks, choose **Get stems**, select **Vocals + instrumental** or **12 individual parts**, then approve the song credit charge. Suno returns alternative takes. Pick one take and an available format, then choose **Open in Multitrack**. Studio asks before using a download credit and adds the parts as new tracks at 0:00 in your current session. One Undo removes the entire import. If you stop waiting, Suno may still finish the split. Reopen the same result and check progress to resume it during this Studio session.

The built-in provider uses the [official Suno MCP setup](https://suno.com/mcp) with Streamable HTTP at `https://api.suno.com/mcp` and browser authorization. No API key is required.

### Try a voiceover without an account

In **AI & MCP Studio → Connect → Free / Local**, choose **Open Mac Voices**. Select **Try an example** or type a script. Choose an installed voice or keep the system default, adjust **Words per minute**, then click **Generate speech**. In **Results**, play the take, add it at the playhead or start a new track at 0:00. A normal single-track import and its title undo together.

This built-in MCP runs on your Mac and uses macOS speech synthesis. The separate **Local TTS MCP** connector uses the [mcp-tts executable](https://github.com/blacktop/mcp-tts). Install it before connecting that provider. Its optional cloud voices may use paid services.

### Guided provider screens

Open a connected provider to see the tasks Studio recognizes from its current tool list. **All tools** opens the full browser, including actions without a guided screen. Use **Back to Studio** to return.

- **ElevenLabs** uses **Sign in with ElevenLabs**. Choose your workspace in the browser. For a voiceover, write a script, choose a voice and review the suggested model. **Music & effects** switches between music and sound effects when both are available. Studio uses [hosted client metadata](oauth/client.json) for sign-in. The loopback callback in the app must match the published document.
- **Scenario** users who signed in through the browser can choose a team and project with **Choose project…**. Use **Public models** to search the catalog or **Project models** to search your team's private models. Studio carries this selection into model setup and progress checks.
- **fal.ai, Scenario and Replicate** can show **Find a model**. Search or choose an audio task, then select **Set up**. Studio uses the model ID or version supplied by the provider and loads the model’s input controls where available. If a version is missing, copy the model ID and check the provider’s model details before running.
- **Check price** appears when the provider lists a compatible pricing tool. Scenario can also expose **Run a workflow** for saved workflows. For models with no input description, add the required parameter names, choose their types and click **Add** for each. Use **All tools → JSON** for more complex requests.
- For queued requests, **Check progress** in **Results** fills in the relevant job identifiers. Review the lookup and run it. **Get job output** appears for completed requests when the provider exposes a separate download action.

Provider plans and tool names vary. Only connect services you want to use. Running remote generation, transcription and processing tools may incur charges.

### Browse connected providers

Open **AI & MCP Studio → Browse**. From Suno’s **Create** screen, choose **All Suno tools**. If you connected a provider in an earlier build, use **Connect → Refresh** once to load its current actions.

Search by task or provider across your connections. Select a provider to browse its **Tools**, reusable **Prompts** and **Resources**. Only available categories appear. You can preview a prompt, open a resource directly, or fill in a resource’s fields to find a specific item. When available, **Suggestions…** asks that provider for possible values using the fields you’ve filled in.

For tools, open **More options** for optional settings, use **From results** for recent IDs from the same provider, and expand **Tool details** for its instructions. **JSON** is available for custom arguments. Sign out in **Connect**.

In **Results**, choose **Use in…** next to text or audio to fill in a compatible tool, including one from another provider. For example, send a transcript to a voice tool by choosing it, reviewing the script and running the tool. Choosing the destination alone doesn’t send the result. You can also open linked resources, preview images and save files.

When a result contains 2–24 audio files, **Open in Multitrack** puts them on separate tracks at 0:00 in the current session. One Undo removes the whole import.

### Build for distribution

Homebrew's Qt dependencies may require a newer macOS version than the app targets. The signing script checks the arm64 deployment target of every bundled binary before signing. To use the official Qt macOS SDK, point `STUDIO_QT_PREFIX` at the directory containing `lib/cmake/Qt6`. Use a fresh engine build directory when switching SDKs because CMake caches the SDK location.

```bash
export STUDIO_QT_PREFIX="$HOME/Qt/6.11.2/macos"
export STUDIO_ENGINE_BUILD_DIR="$PWD/swiftui/build-engine/qt-sdk"
export STUDIO_DIST_DIR="$PWD/swiftui/dist/qt-sdk"
./swiftui/scripts/build_app.sh
```

The build checks every bundled Mach-O deployment target against the app’s macOS requirement before signing. If you reuse an engine build, you can set `STUDIO_QT_FRAMEWORKS` to the absolute path of a verified, compatible Qt framework directory. The selected Qt frameworks must match the SDK version. A new engine build with the official SDK also works.

Since 4.0.11, Studio imports mono and stereo AAC and M4A, including Apple Lossless, using AVFoundation. For M4A export and formats such as AC3, WMA and Matroska, install a compatible FFmpeg runtime and restart the app. The available export formats depend on the encoders installed.

### Run the engine and editor tests

After configuring the engine, run these commands from the repository root with the same environment as the build.

```bash
engine_dir="${STUDIO_ENGINE_BUILD_DIR:-swiftui/build-engine}"
cmake --build "$engine_dir" --target audacity_core_test audacity_engine_smoke_test audacity_project_test audacity_meter_test audacity_recording_test
ctest --test-dir "$engine_dir" -R '^studio\.' --output-on-failure
swift build --package-path swiftui/app --product StudioStemWorker
swift test --package-path swiftui/app --filter 'EditorTests|StemWorkerTests|LocalAudioTests'
```

The stem tests use local fixtures by default. To exercise live inference, set `STUDIO_TEST_STEM_MODELS` to a directory containing the cached four- and six-stem Demucs weights. Set `STUDIO_TEST_AUDIO_SEPARATOR` to the absolute path of an installed `audio-separator` executable to exercise the specialist models. The CLI may download about 2 GB of weights. Set `AUDIO_SEPARATOR_MODEL_DIR` to reuse a dedicated model cache.

On Mac, `studio.coreaudio_stop` checks the PortAudio library selected for packaging and the engine that uses it. To stress Stop with an actual audio output, run the following from the repository root. After the normal playback tests play calibration tones, the extra 128 cycles use a low-level test signal. The test requires an output device and does not record from a microphone.

```bash
STUDIO_TEST_STOP_STRESS=1 ctest --test-dir "$engine_dir" -R '^studio\.smoke$' --timeout 180 --verbose
```

The recording test feeds generated samples to the capture track without opening a microphone. The meter test accepts an optional duration in seconds for a real-time stereo endurance run, for example `"$engine_dir/audacity_meter_test" 600`.

On a Mac without FFmpeg, run `"$engine_dir/audacity_engine_smoke_test" "$PWD/share" --without-ffmpeg` to verify the format list and export error handling. Run `"$engine_dir/audacity_project_test" "$PWD/share" --without-ffmpeg` to check native import, mislabeled files and failure handling for stem batches.

## License

Inherits Audacity's GPLv3 license. See [`LICENSE.txt`](../LICENSE.txt) at the repository root.
