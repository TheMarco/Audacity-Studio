# Local audio tools

**Preview compatibility.** Local restoration, stem separation and Neural Quantize still run in Studio. The Neural Hub preview adds a separate reference tone workflow. You can use local audio tools without signing in or granting access to a provider.

The [shared Help preview](../guides/README.md) uses a separate optional text model in Neural Hub. Its Local AI switch only affects step highlighting. Audio processing tools and their model files remain independent.

AI Audio Tools first shipped with version 4.0.10 on Mac and version 0.4.4 on Windows and Linux. The installers include the processing worker. Only the models you use need a separate download. [Explore the tools](https://themarco.github.io/Audacity-Studio/#ai-audio) or follow the illustrated steps for [Mac](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#local-audio) or [Windows and Linux](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#local-audio).

| Action | Mac | Windows and Linux |
| --- | --- | --- |
| Clean a voice or rebuild peaks | Effects → AI Audio Tools | Edit → AI Audio Tools |
| Align recorded audio | Effects → Neural Quantize | Edit → Neural Quantize |
| Manage downloads without a project | AI & MCP → Model Manager | Edit → Model Manager |
| Restore the last applied group | ⌘Z | Ctrl+Z |

Right-clicking a waveform or clip also opens the tools. Start with a time range inside a single mono or stereo clip. With no range selected, the target is the clip. The header shows exactly which interval is in scope. The built-in tools run locally. The optional ComfyUI path has separate requirements below.

## Choose a timing or speech tool

Version 4.1.0 on Mac and version 0.5.0 on Windows and Linux introduced these editing workflows. In 4.1.1 on Mac and 0.5.1 on Windows and Linux, a marker attached to a word follows the section containing its start after a split. Pin the marker instead if it should stay at a fixed time while you move the recording.

- To align a separate recorder with a camera, choose [Sync by Waveform](https://themarco.github.io/Audacity-Studio/manual/#sync) in Edit. It estimates a single offset and leaves pitch and speed unchanged. Use Neural Quantize for individual beats that need to move.
- To shorten pauses or remove a repeated line, open [Speech Edits](https://themarco.github.io/Audacity-Studio/manual/#dialogue) in Edit. Use Speech Cleanup for plosives, breaths and sibilance within words you want to keep.
- For a performance assembled from passes, [choose the takes](https://themarco.github.io/Audacity-Studio/manual/#takes) and save the editable project before processing. Use Split Stems to separate instruments in a mixed file. Use the [render queue](https://themarco.github.io/Audacity-Studio/manual/#delivery) to export existing tracks.

## First listen

On Mac, Control-click a recording in Finder and choose **Open With → Audacity Studio** to add it to the session. Select a clip or time range before applying a processor.

1. Select a phrase with an audible pause. Choose **Speech Cleanup → Fast**. Use **Download & Preview** on first use. Leave **Reduce room** and **Wind & rumble** at zero for the first listen.
2. Switch between **Original** and **Result** while listening. The playhead stays at the same position. Click the waveform to seek. Use **Replay** to reuse the render. Changing controls clears the result.
3. Check quiet consonants, breaths and the ends of words. Ease back if the voice thins out. Try the **Studio** filter for a difficult background. For steady noise with a clean sample, compare the existing **Restore → Noise Reduction** workflow.
4. Apply when satisfied. Preview covers the first 12 seconds at most. Apply reuses an unchanged preview that covers the whole range and processes the entire range otherwise. Longer renders may differ slightly at the preview boundary. Cancel leaves the project unchanged.

### Picking a processor

| Tool | How it works | Limits |
| --- | --- | --- |
| Speech Cleanup | Recurrent speech enhancement with compensated delay. Independent controls use delayed prediction for room reflections and adaptive low-frequency filtering for wind. | With noise reduction at zero, the room and wind controls work without downloading weights. Room reduction needs enough audio to estimate reflections. |
| Voice Isolation | Estimates the leading voice against other sounds. | Use 32 kHz or higher. CPU and memory use are much higher than Speech Cleanup. It cannot guarantee separation of overlapping speakers. |
| Speech Detail | Estimates upper-band content from a narrowband version of the recording and blends it where high-frequency detail is weak. | Use 22.05 kHz or higher, preferably 44.1 or 48 kHz. The inferred detail is synthetic. The project rate stays unchanged. |
| Rebuild Peaks | Learns short peak shapes from intact examples within the recording, with slope interpolation as a fallback. | Targets short repeated flat tops with rising and falling shoulders. The threshold is a fraction of digital full scale. Only the flattened samples change. If the repaired peak exceeds 0 dBFS, Studio retains the floating-point peak and reports its level. Lower the gain before playback or export to avoid clipping. |
| Neural Quantize | Combines Basic Pitch note onset estimates with transient detection and waveform alignment. | Works best on clear attacks. Dense mixes and sustained or heavily reverberant sounds can produce extra or missing hits. |

## Align a performance

Choose a steady kick or close microphone. Try **Project grid**, the project's BPM and **1/8** with **Strength** at 50%. **First attack** places the grid origin on the first recognized attack. **Another track** uses the actual hit positions in a reference performance. The reference stays untouched.

- **Detect** estimates a pulse from repeated intervals. Check for half- or double-time readings and enter a BPM manually when needed. The detected BPM in a preview carries into Apply. The project tempo itself stays unchanged.
- **Swing** moves the offbeat of a pair. At 50% the pair is even. Triplets use fixed spacing. **Catch within** is the maximum distance from an eligible beat or reference hit. Increasing it may catch intentional offbeats.
- **Detection & linked tracks** offers sensitivity and other clips covering the entire range. Include every microphone that needs the same moves. A group can contain up to 16 edited tracks, plus a separate reference. The Mac requires matching sample rates. Desktop operates at 48 kHz.
- Yellow lines in the preview indicate shifts. The renderer protects the starts of attacks, limits movement near other attacks and the edges, and combines overlapping waveform segments between hits. It keeps the sample count fixed and aims to preserve pitch. One Undo restores the entire group.

Audio is processed before playback gain and mixer effects. On Mac, applying renders pitch and speed changes on the affected clips and retains their volume envelopes. On desktop, resolve Source FX in the track inspector before editing. Wait for a recording to finish or recover before starting an edit.

## Checking separated tracks

Since Mac 4.0.11 the progress bar covers the entire queue. When you split multiple clips from one soloed track and mute the original, Solo follows each clip to its new tracks. If you split the queue with 4.0.10, check Solo on the second and later groups before exporting.

Since 0.4.5, the Windows and Linux editor keeps mono sources mono during local separation. Its CPU worker uses smaller batches to reduce peak memory. If memory is tight, try Standard before Fine-tuned. Allow room for temporary audio as well as the finished tracks. [See the controls for each editor](https://themarco.github.io/Audacity-Studio/manual/#split-stems).

## Models and storage

Use **Model Manager** to download only what you need, check installed files with **Verify**, replace an invalid file with **Repair**, or remove a model. Existing audio in projects stays intact. Studio verifies the SHA-256 digest of each model against the [catalog](../desktop/stems/models.json) before use. The catalog records the exact source URL, file size and digest used by the build.

| Processor | Download | Source |
| --- | ---: | --- |
| Speech Cleanup, Fast | 10.5 MB | [Ceva DPDFNet 2](https://huggingface.co/Ceva-IP/DPDFNet) |
| Speech Cleanup, Studio | 14.9 MB | [Ceva DPDFNet 8](https://github.com/ceva-ip/DPDFNet) |
| Voice Isolation | 256.8 MB | [Inworld Voice Isolator](https://huggingface.co/inworld/voice-isolator) and [Younicorn ONNX export](https://huggingface.co/Younicorn/voice-isolator-ONNX) |
| Speech Detail | 229 KB | [NovaSR](https://huggingface.co/YatharthS/NovaSR) and [OpenVoiceOS ONNX export](https://huggingface.co/OpenVoiceOS-Model-Exports/novasr) |
| Neural Quantize | 230 KB | [Spotify Basic Pitch](https://github.com/spotify/basic-pitch) |
| Split Stems, standard / six / fine-tuned | 84 / 55 / 336 MB | [Demucs](https://github.com/facebookresearch/demucs) and [converted weights](https://huggingface.co/set-soft/audio_separation/tree/main/Demucs) |

The hosted weights are downloaded on demand. See each linked source for its model card and terms. Rebuild Peaks fits the recording itself and needs no weight download. The optional Audio Separator command on Mac continues to manage its specialist models separately.

Mac stores speech and timing models under `~/Library/Application Support/Audacity Studio/Models` and shares `~/Library/Caches/demucs-rs` with the native stem separator. Windows and Linux use the application's cache directory under `stems`. Clearing a system cache can require another download.

Model Manager downloads to a temporary file in the model folder. It checks for the size of the incoming file plus 8 MiB of free space on that drive. During a repair the old file stays in place until the replacement passes verification. Leave additional room for temporary audio renders and the edited project.

## ComfyUI on this computer

Use a trusted [ComfyUI](https://github.com/Comfy-Org/ComfyUI) installation with your chosen nodes and models already working. Start the server on your computer. In **AI Audio Tools → ComfyUI**, open the **Workflow** menu. Choose **Volume −6 dB** for a quick connection check or **Split left and right** on a stereo clip. Both examples use built-in nodes. You can also [inspect the volume example](../website/assets/restore/comfyui-volume-test.json).

1. For your own workflow, export API JSON from ComfyUI. Start with one **Load Audio** node and connect each result to its own **Save Audio** node. Both the legacy FLAC node and **Save Audio (Advanced)** with FLAC are supported. Each output must contain one mono or stereo file with the original duration.
2. Choose a file or example in **Workflow**, enter the port (usually 8188) and confirm that you trust the workflow and its nodes. Studio supplies the WAV input and output prefix. Other node settings come from the file.
3. Preview a short range. A single output gives you a **Wet mix** slider. Blend the effect with the original and apply the edit. A range longer than the preview runs a second job when applied.

### Separate a clip into tracks

Use the [stereo channel example](../website/assets/restore/comfyui-split-channels.json) on a stereo clip to try the workflow without custom nodes. It places the left and right channels on separate mono tracks. For instrument separation, use your ComfyUI separator and connect each instrument to a separate **Save Audio**. Rename those nodes to give the tracks useful names such as Vocals, Bass and Drums.

- Studio detects 2–12 outputs and changes **Apply** to **Add Tracks** with the track count. Use **Preview**, then **Listen to** to audition parts at the same playback position. Switching parts reuses the preview.
- The new tracks start at the clip or selection start. They start muted so the original mix stays intact. For a whole clip you can choose **Mute original track** instead. That mutes every clip on that track. A selection inside a clip always leaves the original alone.
- Each part keeps its channel count. Studio checks every output before changing the session. One Undo removes the group and restores the original track’s mute and solo state.
- The range limit is ten minutes or 28.8 million frames per output, whichever comes first. All outputs together can contain up to 144 million frames. At 48 kHz, that means 8 min 20 s with six parts or 4 min 10 s with twelve. Shorten a selection or request fewer parts if needed.

**Preview works but Apply hits an upload limit.** Studio streams one 32-bit float WAV to ComfyUI. A minute of stereo at 48 kHz is about 22 MiB. A server with a 100 MiB limit can take about 4 min 33 s of that audio, even when Studio allows a longer selection. Select a shorter range or, if you start ComfyUI from a terminal, use `--max-upload-size 256` to allow the full ten minutes at this rate. The number of outputs does not affect the input WAV size.

Studio contacts the local server at `127.0.0.1`. Custom nodes may call other services or spend provider credits. Files can stay in the ComfyUI input and output directories. Cancelling in Studio stops waiting and prevents the edit. It leaves the ComfyUI queue alone so it cannot interrupt another job.

## Build and verify

Mac packaging uses [build_app.sh](../swiftui/scripts/build_app.sh) and a self-contained background helper. The Windows and Linux packages add the same processing code to the existing desktop stem worker. See the [Mac](../swiftui/README.md#build--run) and [desktop](../desktop/README.md#build-and-test) build instructions.

From the repository root with a Python 3.12 environment containing [the worker requirements](../desktop/stems/requirements.txt), run the focused offline checks.

```sh
python desktop/test/audio_tools.py
python desktop/test/stem_worker.py
node --test desktop/test/audio-edits.test.mjs desktop/test/stems.test.mjs desktop/test/restoration.test.mjs
```

To check a packaged executable, run `python desktop/test/installed_audio.py /path/to/worker`. Use the installed `studio-stems` or `studio-stems.exe` on desktop. On Mac the worker is inside `Audacity Studio.app/Contents/Helpers/StudioAudioWorker.app/Contents/MacOS/StudioAudioWorker`. The test uses a temporary cache. It fetches the speech and timing models unless `STUDIO_TEST_AUDIO_MODELS` points to a folder containing `voice.onnx` and `nmp.onnx`.

For the Mac editor integration check, set `STUDIO_TEST_AUDIO_WORKER` to the packaged helper and `STUDIO_TEST_AUDIO_MODELS` to the prepared test folder. Run `swift test --package-path swiftui/app --filter 'EditorTests.testEditorCommands|LocalAudioTests'` with the same engine directory as the build. Set `STUDIO_TEST_COMFY_PORT` to the port of a local ComfyUI server to include the stereo example, part switching, aligned import and Undo. The test generates its own stereo pulses. These overrides are available only in debug builds.
