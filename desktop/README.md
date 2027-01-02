# Audacity Studio for Windows and Linux 0.6.0

**Suite 0.2.7 on Windows and Linux** · Start the installed editor with `--mcp` and keep your target tab open. An assistant can request audio from providers connected in Neural Hub. Review paid requests in Hub. Importing a ready take adds a track with Undo.

**Neural Creative Suite 0.2.5** · Choose **Create in Neural Hub…** from Audio Generation on Mac or AI Studio on Windows and Linux. Select an audio tool. Review the returned audio before adding a track. Choose the provider account and review the inputs before you approve **Run once**. Each run may cost credits. If no file arrives, check the provider’s history before trying again.


The 0.6.0 source branch adds Neural Hub integration when built with the shared SDK. The Mac version has its own SwiftUI installer. The 0.5.1 downloads below remain unchanged. Existing account connections stay in this editor.

In the [shared guides](../guides/README.md), click **Ask** near Save. Ask how to soften one word. Choose **Show me**, switch to Waveform, drag below the clip title and click **Gain / Silence**. Try −3 dB and listen again. The installed guide works offline even in a standalone desktop build. Local AI requires a compatible Hub and SDK. Choose **Stuck?** for a check you can try at the current step.

Audacity Studio for Windows x64 and Linux x64 pairs a Tauri editor with a local worker built from [Studio’s Audacity C++ engine](../swiftui/engine/). The [native Mac app](../swiftui/#open-files-from-finder) has a separate interface and project format. The separate Mac Tauri build exercises the portable interface without the packaged engine.

[Windows and Linux manual](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop) · [Keyboard shortcuts](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#shortcuts)

## Install Audacity Studio

Choose a [Windows or Linux installer](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1). The [0.5.1 build](https://github.com/TheMarco/Audacity-Studio/actions/runs/52559839727) passed the Windows and Linux installer checks. [SHA-256 checksums](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/SHA256SUMS.txt) are available for all four packages.

- **Windows x64** — Run the [setup EXE](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_x64-setup.exe) or [MSI](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_x64_en-US.msi). Use one installer. WebView2 is required.
- **Linux x64** — On Ubuntu 24.04, install the [.deb](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_amd64.deb) with your package manager, or make the [AppImage](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_amd64.AppImage) executable and run it. The AppImage uses the host GTK 3 and WebKitGTK 4.1 stack (libwebkit2gtk-4.1-0 on Ubuntu) and the audio libraries listed in [engine.conf.json](src-tauri/engine.conf.json). AppImage mount support depends on your distribution. Use APPIMAGE_EXTRACT_AND_RUN=1 when FUSE is unavailable.

The Windows and Linux installers are unsigned. Studio verifies signed update manifests for the EXE, MSI and AppImage. Keep original projects and save editable sessions as .asdp files.

## Try it

Choose **Try the demo** for an original four-track session. Press Space to play. Use S on the selected clip to split at the playhead. Drag a clip to move it or its edges inward to trim. Click **FX** for volume, pan and two shelving EQ bands. M and S on track headers control mute and solo. Use Ctrl/⌘ Z to undo and Ctrl/⌘ Shift Z to redo.

Switch to **Waveform** (W) to focus a single track. Drag across audio to select a range, then play it, process it or delete it. Drag the clip title to move it. Press Escape to clear the selection. Horizontal zoom automatically enlarges quiet passages. Choose a fixed vertical scale in the footer to compare levels. This only affects the display.

The **Edit** menu supports cut, copy, paste, duplicate and zoom to selection. In Waveform mode, paste replaces the selected range or inserts samples at the playhead when the channel counts match. In Multitrack mode, paste adds a new track aligned to the cursor. Duplicate keeps the original timing.

Use **Mixer** (Ctrl/⌘ 3) to balance tracks and **Meters & Scope** (Ctrl/⌘ 4) to see peak level, stereo waveforms, RMS and phase correlation. Choose a clip, then open its **FX** inspector and enter fade durations in seconds. A gold line shows the fade. For custom volume automation, press V and click on the waveform to set points. Shift-click a point to remove it and press V again to return to editing. A cut through a fade preserves its level at the split. Press M to mark the cursor or the selected range. Use **Markers** to jump to a section, rename it or delete it.

### Fixes in 0.5.1

- Waveform paste keeps clip effects with their audio. For a muted clip, use ordinary **Paste** or unmute it before using **Paste Special**.
- A resized loop retains edits on its last repeat. Attached markers stay with their source after splitting, moving and extending a clip.
- **Waveform** resets the channel choice to **Both** when an assistant switches stereo tracks. The MCP split command acts on its named clip. State replies report frozen tracks without embedding the rendered audio.
- Compatibility playback and export respect trim boundaries and the first sample of a fade. The queue avoids reserved Windows names. A settings warning after an export means you should check the output file and reselect settings next time.

### Introduced in 0.5.0

Press **Ctrl + Shift + P** to find a command or change its shortcut. Choose **Media → Open recordings in tabs** to work on separate documents. Import adds recordings to the active session. Use **Media → Templates and versions** for repeat work.

- **Record another pass.** Set inputs with the arrow beside Record. Select one passage and choose **Edit → Punch recording and loop takes**. Record several passes, choose whole takes or drag across lanes for individual phrases, preview joins and save the session as .asdp. [Illustrated take guide](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#takes)
- **Tighten an interview.** Use **Edit → Sync by waveform** for a fixed offset between recorders. Open **Edit → Speech edits** to scan pauses or import timed words. Check which tracks will move before closing gaps. [Speech edits](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#dialogue)
- **Share a reverb.** Open **Edit → Routing & sends**. Add a room return and send each voice to it. Use **Track automation** for rides. Freeze from the track inspector to reduce playback load. [Mixer](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#routing)
- **Prepare deliveries.** Open **Media → Render queue**. Review each source and preset together. Stems include muted tracks and routed returns, and skip the master rack. Mixes and chapters follow mute and solo and include master effects. [Render queue](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#delivery)

See [editing workflows and project differences](../docs/studio-editor.md) before exchanging files with the Mac app.

### Edit, arrange and mix

- Open the **Audacity Studio ▾** menu after loading audio. Pick Multitrack, Mixing, Waveform or Analysis, resize the mixer and inspector by dragging their dividers, and save the layout by name. Double-click a divider to reset it. Alt + Up/Down selects a track. Alt + Left/Right moves between clips.
- Click the interval beside **Snap** to choose a time interval or musical grid with BPM, time signature and note division. G toggles snapping. Hold Alt during a drag for free positioning.
- Press **R** for the razor and click a clip to split it. Shift-click cuts every track at that point. **Shift + S** splits all tracks at the playhead. Escape exits the razor. Shift-drag a trimmed clip to slip the audio underneath it.
- Processing a clip keeps the material behind the trim handles of other clips. If several clips share the same source audio, only the edited copy needs separate samples. Save as an **.asdp** session to keep editing those trims later.
- Drag a gold corner handle to fade. Hand-drawn envelopes stay editable with **V**. Overlap two clips on one track, then choose **Edit → Crossfade overlap** for an equal-power transition. For pitch-preserving time stretch, Shift-drag the right trim edge or choose **Edit → Stretch clip**. Stretch renders the clip with the Audacity Change Tempo effect and leaves neighboring clips in place.
- Choose **FX → Realtime FX** or **Mixer → Master FX**. Each track and the master bus can hold 16 built-in filters, including parametric EQ, trim, high-pass, low-pass and notch. Change their order, bypass individual slots and listen. Start with a preset such as Voice clarity or Gentle presence, then save your own named chain. Presets work on both tabs. Rack changes are undoable. **Meters & Scope → Spectrum** shows a live FFT.

### Keep an editable copy of a processor

Choose **FX → Source FX → Add processor** to render an Audacity effect or a compatible installed VST3 on the whole source before clip fades and mixing. The inspector lets you edit, bypass, reorder or remove up to 16 processors. Choose **Hear original** to compare while playing. To change sample data or duration, choose **Keep current sound** or **Restore original** first. Both choices support Undo.

Source FX uses the engine’s parameter controls and renders on change. There are no live vendor plug-in windows. Sessions with Source FX use the new ASDP v2 layout and store the original and rendered samples, so the track plays on machines without the plug-in. Editing the chain requires the processors. Sessions without Source FX still save in v1 format.

When a VST3 moves to another folder or computer, Studio looks for the same plug-in by class ID. If several installations match, choose one by its path in **Edit**. If none match, choose a replacement or cancel to keep the rendered sound.

### Record and export

An imported multichannel WAV or FLAC can produce several numbered tracks. Stereo pairs remain together when the decoder supplies them as a pair. Check the individual channels with Solo and set levels and pan for the stereo mix. The editor has a stereo output bus. One Undo removes all tracks in an import. If an incomplete source is detected, replace that file and retry the whole batch.

Drop WAV stems together to open each on a separate track at zero. Click **Audio** in the footer to select devices, an output pair and a mono input or adjacent stereo pair. Auto selects a supported rate independently for each device. A manual rate requests the same rate on both devices. The native interface supports 32, 44.1, 48, 88.2, 96, 176.4 and 192 kHz when available. The mixer and project clock stay at 48 kHz. Start with Auto for the buffer size and use Compatibility if your device cannot open.

Set the cursor, then click **Record** to overdub while listening to the existing tracks. Stop adds a separate track. Use headphones. Input monitoring is off on launch and can be enabled for the current session. Driver timestamps align the take with playback. If your interface records late, use a positive correction in milliseconds to move takes earlier. A negative correction moves them later. Compatibility mode uses the system webview and pauses playback while recording.

**Waiting for audio input…** means the native device is starting up. Wait for **Recording** and the clock to advance before you play. The backing track waits for the first input buffer. If a Linux driver reports missing or stale timing, Studio estimates the delay from the audio buffers. If you see **Input latency estimated**, check the new take against your backing track before mixing.

If you see **Still recording input**, the output stalled but the input is working. Finish the take and press Stop. Studio keeps recording without the backing track or monitoring until you stop. Check the timing before you start another take.

If native recording stops and **Recording captured** appears, keep Studio open. **Retry** adds the take to the timeline. **Save WAV…** writes a separate 32-bit float file from the recorder without loading the whole take into the editor. Choose a drive with free space. Cancelling the save keeps the take available. **Discard Take…** permanently removes it after confirmation. Takes too large for standard WAV use RF64. Reopen the saved file with **Import**. Studio reads it in small blocks, but the decoded tracks still need enough memory. Keep the original file if you need to open it on another machine.

If Compatibility mode cannot open the take, choose **Save Original…** to keep the encoded recording. Studio asks before discarding a take. If you use the browser editor, confirm that the file downloaded or click **Cancel** to try again.

**Save** writes a self-contained `.asdp` session with source samples, edits, grid and racks. Reopen it with **Import**. **Export** offers the full mix, the selected time across audible tracks, or the current track alone. WAV supports 16-bit, 24-bit and 32-bit float at 44.1, 48, 88.2 or 96 kHz. Rate conversion happens after the 48 kHz mix.

Studio adds the matching extension when saving a session or exporting. If an earlier Linux build saved a Studio session without its extension, drop it onto the editor or add `.asdp` to its name.

**Export → FLAC → Resolution** offers both 16-bit and 24-bit PCM at 48 kHz.

If you close or replace a modified session, choose **Save Project** to save before continuing. Canceling the file picker or encountering a write error leaves your edits open. **Discard** continues without saving.

### Local stem separation

Right-click a clip in Multitrack or Waveform and choose **Split Stems…**. You can also use **Edit → Split Stems…**. The entire trimmed clip is processed, even with a shorter time selection.

- Choose **Vocals & instrumental**, **Drums & backing**, **4 stems** or **6 stems**. The first three share the standard Demucs model (84 MB). Six stems adds separate guitar and piano tracks (55 MB). Fine-tuned vocals and four stems share a 336 MB download. Fine-tuned four stems runs four passes.
- **Automatic** tries DirectML on Windows. Linux starts on CPU and tries CUDA after you install the optional runtime by selecting **CUDA · NVIDIA** once. CUDA requires compatible NVIDIA drivers, CUDA 12 and cuDNN 9. Allow another 215 MB on Windows or 283 MB on Linux for the runtime download. Choose **CPU** to avoid GPU use. CPU work is limited to four threads.
- The editor downloads models once to its cache. Audio stays local. Allow temporary disk space for the clip and each stereo stem, plus memory for the new tracks. Cancel leaves the project intact. A successful split opens Multitrack with the stems aligned to the original clip. **Mute original track** affects every clip on that track. Leave it off to keep the current mix and start the stems muted. Undo once to revert the split.
- Mono clips return mono stems and stereo clips return stereo stems. This keeps the original pan behavior when you switch between a voice recording and its separated parts. The worker still needs stereo scratch space. CPU separation now processes the model in smaller batches to reduce peak memory. If memory is tight, try **Standard** before **Fine-tuned**.

### Export existing tracks

Choose **Export → WAV → All tracks as stems** for a ZIP of numbered, aligned stereo files. Every track starts at zero and runs to the session end. Each file includes track gain, pan, fades and effects. Mute, solo and the shared master rack are ignored. Use 32-bit float to preserve peaks above full scale. The WAV and ZIP formats used here have a 4 GB limit.

### AI Audio Tools

Select a clip or a passage in Waveform view and choose **Edit → AI Audio Tools…**. Preview speech cleanup without a noise print, voice isolation, speech detail or peak reconstruction. Compare **Original** and **Result** before applying. Resolve any Source FX on the affected track first.

Choose **Edit → Neural Quantize…** to move attacks toward a beat grid or another performance. Use **Detection & linked tracks** to apply the same moves to aligned microphones. The reference stays intact. **Ctrl+Z** restores the group in one step.

Use **Edit → Model Manager…** for local downloads, verification, repair and removal. These tools share the packaged stem worker. See the [Windows and Linux walkthrough](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#local-audio) or the [processing guide](../docs/local-audio-tools.md) for supported models, optional ComfyUI workflows and limits. The installer includes the processing worker. Models download on first use. ComfyUI requires a separate local installation.

### Restore audio

**Version 0.5.1** has a separate **Restore Audio** window. Select a clip and click **Restore** or press **H**. You can also right-click a clip and choose **Restore Audio…**. The panel starts with the current waveform selection or the entire clip. Drag on its waveform or enter start and end times in seconds relative to the clip. **Fit view** changes the zoom. **Entire clip** changes the edit range.

**Version 0.4.0** has individual tools. Select a clip or range and press **E** for **Effects**. Search for **Clip Fix**, **Click Removal** or **Repair**. Use **Spectrum** (**B**) to capture a noise print or edit a frequency band. [Follow the Windows and Linux instructions](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#restoration).

- **Clipping** scans for runs of three or more full-scale samples in either channel. Step through the first 256 results without changing the edit range. Include clean audio around a damaged peak. Start with a **Clip threshold** of 95% of the peak level. **Clip Fix** lowers the whole edit range by the chosen headroom (9 dB by default) and estimates the missing peaks. A recording that was turned down after clipping may still sound distorted after a clean scan.
- **Noise Reduction** learns from a short selection of background noise alone. Choose **Capture Noise Print** with at least 2,048 samples, then select the passage to clean or click **Entire clip**. The print stays available for other clips in this session.
- **Clicks & Pops** removes repeated clicks in passages longer than 4,096 samples. To repair an isolated glitch, zoom in and select 1–128 samples with clean audio beside them, then choose **Single glitch**.
- **Spectral Repair** opens the spectrogram for the chosen range. Draw around the unwanted sound and preview a gain change or spectral deletion.

Use **Play Original** and **Preview** to compare up to ten seconds. The blue button applies the repair to the full range. Listen across both boundaries for a level change. Press **Ctrl Z** to undo. If the clip uses Source FX, keep the render or return to the original before changing its samples.

### Work with the Audacity engine

Select a clip and open **Effects** (E) to measure loudness, preview a processor or apply it. In **Spectrum** (B), drag across time and frequency, then apply spectral delete or band EQ. Undo restores the original samples. The engine runs in a separate process for each operation. Native live playback and input use the Rust mixer and CPAL. Native WAV and stem exports use the same mixer as playback. Compatibility mode and other export formats use Web Audio for mixing.

For broadband noise, open **Spectrum**, highlight a noise-only time range and choose **Capture noise print**. Select the portion to clean, adjust strength and preview it. Apply to the time range or whole clip, then use Undo to compare. Noise reduction analyzes all frequencies in the selected time interval.

**Import** can read Audacity projects as separate rendered tracks. For interchange, choose **Export → Audacity project** to write an .aup3 file. Markers, volume, mute, solo and compatible cuts and gaps carry over.

Studio offers **Stereo mix** when the source project has active master effects. This renders the audible mix with those effects applied once. **Separate tracks** bypasses shared effects so you can edit the individual parts. Check levels before playback, especially with a limiter on the original mix.

Imported tracks preserve the wider Audacity fader range, including silent channels. On export, Studio translates pan to Audacity balance. It renders the mono level adjustment or stereo channel blend needed to keep the same sound. The balance number may differ from the original pan. Imported Audacity tracks use **Balance** even after you save and reopen the .asdp. The editor renders track effects and clip fades into the audio. A shared master rack cannot be split across independent tracks. Studio asks before exporting an Audacity project without those master effects. For overlapping clips or audible effect tails in gaps, it keeps a continuous track to preserve the sound. Keep the original .asdp file to retain source samples and editable fades. The native engine also supplies FLAC, MP3 and Ogg export.

### Create and import audio

Open **AI Studio** and select Suno, ElevenLabs, Scenario, fal.ai or a custom HTTPS MCP server. Complete sign-in in your browser if prompted. Connections live until disconnect or quit. Available tools and costs depend on your provider and plan. Check the selected tool before running it. Generation, separation and downloads may use credits.

With Suno, open **Create a song** and describe an idea, supply lyrics or choose an instrumental where available. When a song is ready, use **Listen**, **Import song**, **Vocals + music** or **12 stems** if the server offers these actions. Confirm the separation request, then import a take. The parts are placed on separate tracks at zero once every file has loaded. Use **Recent results** to return to the last ten results for this connection without repeating the request. They are cleared at disconnect or quit.

With ElevenLabs, use **Create voiceover**. If the workspace exposes the lookup tools, **Choose voice** lets you select a speaker by name and **Use recommended model** fills in the model for the current task. Other services can return playable audio files or inline audio.

Scenario tools can offer named team, project, model and workflow choices. Compatible fal tools can offer model search. A provider's reusable prompts, readable resources and common resource templates appear alongside its tools when advertised. Use **Use in…** on a result to prefill text or an HTTPS audio link on another connected service. Review the new form and choose Run to send it.

### System requirements and limitations

Native playback caches channels larger than 2 MiB in temporary files with a read-ahead buffer. Recording, native WAV rendering, stem export and project saves use bounded transfers. Keep space available on the temporary drive. The editor still holds decoded audio, completed takes, edits and undo history in memory. Source FX and compressed exports can need additional memory. Changes to the rack or timeline can briefly interrupt playback. The desktop edition does not preserve arbitrary Audacity project structure, plug-in windows or Mac Audio Units. A service that requires a proprietary login, a local command or custom media delivery may need additional integration. Provider tests use simulated replies and do not certify live account access.

## Software updates

Use **Updates** in the footer to check for new versions of Audacity Studio, change the daily check and automatic download settings, or skip a version. Verified updates install when you quit normally. You can cancel a pending update before quitting. If you use a Debian package, update through your package manager or download the new package. Background checks are off during MCP sessions. The native Mac app has a separate release channel.

## Connect an assistant

In the Windows and Linux 0.2.7 suite, ask the assistant to list connected audio tools, make one short effect and add the result to the active tab. The assistant calls `hub_list_providers`, `hub_list_tools` and `hub_get_tool_schema`, then proposes a request with `hub_execute_tool`. Review the estimate in Hub. Use `hub_job_status` and `hub_import_result` with the same job ID. A verified WAV becomes a new track. Undo removes it. The assistant never needs an account token or an audio file path. If a job loses its reply, check Hub Activity and provider history before sending another request.

Configure a local stdio MCP server in your assistant. Use the installed executable as the command, with one argument, `--mcp`. On Linux, the Debian package uses the following command.

```json
{
  "mcpServers": {
    "audacity-studio": {
      "command": "/usr/bin/audacity-studio-desktop",
      "args": ["--mcp"]
    }
  }
}
```

On Windows use the installed `audacity-studio-desktop.exe`. On Linux use the executable or the AppImage. A new editor window opens with **MCP connected** in the footer. Import stems into that window, then ask the assistant to list the tracks, solo the drums or bring a vocal down 3 dB. For an empty window you can ask it to open the built-in demo. It can see track names, clip positions and levels, adjust the mix, control playback, split, move, duplicate and trim clips, set fades, add markers, rename tracks and undo or redo edits. The Windows and Linux builds expose 28 tools, including musical grid settings, splitting all tracks, slip, crossfade, rack editing, pitch-preserving stretch, loudness analysis and spectral edits. Use `studio_mix_peak` for a sample peak check of the audible mix at the export rate, and `studio_source_fx` to add a reversible processor or compare versions. Changes share the manual undo history. File selection, saving and export remain in your hands. Opening Studio normally leaves the connection off.

## Build and test

Use Node 22, Rust stable 1.94 or later, and the [Tauri 2 desktop prerequisites](https://v2.tauri.app/start/prerequisites/) for your OS. From this directory run

```sh
npm ci
npm test
npm run tauri -- dev
```

For the optional browser checks, run `python test/editor_interactions.py` with Python Playwright and its Chromium browser installed. Add `--chrome` to use an existing Chrome installation. These checks use a muted browser, temporary audio and a loopback server. They exercise track renaming, drag cancellation, Undo and Redo, and playback ending during a slow save.

On Linux, include the ALSA development headers (`libasound2-dev` on Ubuntu). For a native build, initialize the repository submodules and use the Qt, compiler and OS dependencies in the [engine workflow](../.github/workflows/studio-engine.yml). Set QT_ROOT_DIR to the Qt kit directory and make Qt available to CMake. From the repository root on Linux or in an MSVC developer shell on Windows, run

```sh
cmake -S swiftui/engine -B build-engine -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build-engine --target studio-engine --parallel 4
python swiftui/engine/stage_desktop.py build-engine desktop/src-tauri/studio-runtime
```

For development, set STUDIO_DEV_ENGINE to the absolute path of the staged studio-engine executable (.exe on Windows). For local separation, use a clean x64 Python 3.12 virtual environment and run these commands from `desktop/` after staging the engine. The installer bundles the worker and its dependencies. Users do not need Python.

```sh
python -m pip install -r stems/requirements.txt
python test/stem_worker.py
python test/audio_tools.py
python scripts/build_stems.py
```

For debug builds, set STUDIO_DEV_STEMS to the absolute path of `src-tauri/studio-runtime/stems/studio-stems` (.exe on Windows). With both workers staged, build the installers from this directory.

| System | Packaging command | Output |
| --- | --- | --- |
| macOS 14+, arm64 | `npm run tauri -- build --bundles app,dmg --ci` | .app, .dmg |
| Windows x64 with WebView2 | `npm run tauri -- build --bundles nsis,msi --ci --config src-tauri/engine.conf.json` | setup.exe, .msi |
| Ubuntu 24.04 x64 with WebKitGTK 4.1 | `npm run tauri -- build --bundles deb,appimage --ci --config src-tauri/engine.conf.json` | .deb, .AppImage |

On Linux, finish the AppImage with the direct launcher used in CI. This needs squashfs-tools and dpkg-deb.

```sh
bundle=src-tauri/target/release/bundle
stage=$(mktemp -d)
dpkg-deb -x "$bundle"/deb/*.deb "$stage"
scripts/package-linux.sh "$bundle"/appimage/*.AppImage "$stage"
```

The [desktop workflow](../.github/workflows/studio-desktop.yml) produces development artifacts under GitHub Actions. Local bundles land in `src-tauri/target/release/bundle/`. These builds have no distribution signing or notarization. The workflow does not publish releases or change the full macOS app.
