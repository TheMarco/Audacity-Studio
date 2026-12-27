# Audacity engine updates

The Mac editor uses Audacity’s C++ audio engine with a SwiftUI and Metal interface. The [Windows and Linux previews](../desktop/) use the same C++ engine in a local worker for processing. Their live playback, recording and mixing follow different paths, so a fix can affect different platforms in different ways.

## How fixes reach Studio

The [daily engine check](https://github.com/TheMarco/Audacity-Studio/actions/workflows/studio-engine-watch.yml) compares Audacity’s master branch with our [last reviewed revision](../.github/engine-watch/reviewed.txt). Open the latest run for the review list and a downloadable copy. The check flags changes by file path, including fixes whose titles never mention audio. It also watches integration code where Studio has its own implementation.

The comparison job has read-only access. A separate job maintains the [public review issue](https://github.com/TheMarco/Audacity-Studio/issues/1). It lists new candidates and unresolved findings from earlier reviews. A successful run means the check completed. Only the release notes and entries marked **Released** below describe fixes available in a binary. [Maintainer instructions](../.github/engine-watch/README.md)

### December 23, 2026 · Upstream review

**Released.** [Mac 4.0.8](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.0.8) and [Desktop Preview 0.4.2](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.4.2) include the shared engine changes below. The recording recovery controls and Bass and Treble panel apply to the Mac editor. We replayed 322 first-parent commits on Audacity master from the 4.0.2 window through [fe3b398a2](https://github.com/audacity/audacity/commit/fe3b398a2bce240b02d5a8fc5d0090852f99d1a5). Watching import and export, effect services, track editing and recording added 37 candidates to the original 119. The [decision for each of the 156 changes](../.github/engine-watch/history.md) includes work still open. The checkpoint records the end of that review, including deferred work.

- **Plug-in discovery.** Our initial review missed the impact of a [VST3 SDK change](https://github.com/musescore/muse_deps/commit/8df948d2b7aeb68fc960e212085ac85b78d027bb). [Studio’s scanner](../au3/libraries/au3-vst3/VST3EffectsModule.cpp) also followed looping links. It now visits each resolved directory once per scan while retaining support for linked plug-in folders. The SDK pins are unchanged.
- **Export length.** We adapted [2f46eb1c2](https://github.com/audacity/audacity/commit/2f46eb1c2) to Studio’s exporter. Automatic mix length follows the last audible track. [Project tests](../swiftui/engine/tests/project_test.cpp) check late markers, muted, solo and selected tracks, and explicit ranges that intentionally extend into silence.
- **Recovery and recording.** We adapted the [cancelled compaction close guard](https://github.com/audacity/audacity/commit/b54cd7e81) and the [waveform cache fix after failed recording](https://github.com/audacity/audacity/commit/dbf07d358). Studio also retains pending audio for a second Stop after a disk write failure. [Recording tests](../swiftui/engine/tests/recording_test.cpp) limit the test database, restore space and compare both channels sample by sample after retry and Redo.
- **Bass and Treble.** The Mac editor adapts [linked output compensation](https://github.com/audacity/audacity/commit/abc6ba5a4) when adjusting the tone or output sliders.

See the [engine changes](https://github.com/TheMarco/Audacity-Studio/commit/53f84ad08a18058b6f1d0e0fc0af814d81d777e2) and [editor changes](https://github.com/TheMarco/Audacity-Studio/commit/2cee9dce8b68a3b5e385ed09a0436ba0cf42f406).

### Changes we maintain locally

Studio started from [Audacity 4.0.2](https://github.com/audacity/audacity/tree/Audacity-4.0.2). As of Studio 4.0.7, 62 files under `au3/` and `src/` differ from that tag. This includes the upstream backports listed below. A file can contain both local changes and upstream fixes. The daily report marks these paths **Local** so a reviewer can check for overlapping edits.

- [4.0.3](https://github.com/TheMarco/Audacity-Studio/commit/b6a7819081e4d38837e793852e0b961cebd0484d) touched 41 of those paths. The changes cover project recovery, recording, pasting and trimming clips, generators, Nyquist, envelopes, mixing and codec support.
- [4.0.4 import handling](https://github.com/TheMarco/Audacity-Studio/commit/c67b6443dbbf0adc00b39a4f7f9718d36986bca2) and [spectral selections](https://github.com/TheMarco/Audacity-Studio/commit/9080693e59f902e4c8ac0ffd690ff66c61a0fd47) build on two of those paths.
- Later changes cover [VST3 discovery and processing](https://github.com/TheMarco/Audacity-Studio/commit/8f8cdebb19166291158faae45495c804e90ac4f8), [Repair](https://github.com/TheMarco/Audacity-Studio/commit/57c1e52763e98a4708ea10a3b857cae2b4f38af0) and [Click Removal](https://github.com/TheMarco/Audacity-Studio/commit/55ab59ee73fe3c3f788da1732195eba8025bf449).
- **Released in [Mac 4.0.10](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.0.10) · Device discovery.** A Mac editor test stalled in Core Audio during startup. The [Mac build](../swiftui/engine/CMakeLists.txt) now uses software gain and omits PortMixer. In builds without PortMixer, [DeviceManager](../au3/libraries/au3-audio-devices/DeviceManager.cpp) lists devices and channel counts without opening every input. The [temporary sample rate](../au3/libraries/au3-project-rate/QualitySettings.cpp) for Studio on macOS is 48 kHz, so creating a project no longer asks the microphone which rates it supports. Studio still uses the requested or saved project rate. Playback, recording and monitoring open their selected devices on demand. Windows and Linux retain their existing mixer configuration.

## Why does GitHub say “behind”?

GitHub counts commits across both projects. That includes changes to Audacity’s interface, translations and build system. When we bring a fix into Studio independently, it gets a new commit ID. GitHub still counts the original commit as missing, even when both editors contain the fix.

## December 22, 2026 · Mac 4.0.5

**Released in [Studio 4.0.5](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.0.5).** [Studio commit 9b9f08a](https://github.com/TheMarco/Audacity-Studio/commit/9b9f08a0211b7fdcde601ca22403a094cb691969) draws on 21 upstream changes, including the partial backport below. If you use 4.0.4 or earlier, install 4.0.5 manually to get these fixes and enable future in-app updates.

We reviewed the changes between our common ancestor and [Audacity’s December 22 snapshot](https://github.com/audacity/audacity/commit/dbf07d358b883b569557e0422de2123c002902ea) against the files Studio builds. The links below credit the original Audacity work.

| What changed in Studio | Upstream changes |
| --- | --- |
| Open Windows projects containing emoji and other characters that use UTF-16 surrogate pairs. | [Project text decoding](https://github.com/audacity/audacity/commit/810f4de786cea1c6df337643359dcf03bfba569e) |
| Use the intended database page size when copying a project. | [Save As and compaction](https://github.com/audacity/audacity/commit/5200ce0818e85e58b918fd741011b4751cab0281) |
| **Partial.** Studio took only the `mBlockCount.store` update in Sequence.cpp. The remaining checks for damaged projects and guards against modifying them still need review. | [Damaged-project handling](https://github.com/audacity/audacity/commit/2272563d8f02355d4ca055af39d2215b85517ea0) |
| Keep playback timestamps in order as the queue wraps and grows. Avoid unnecessary repositioning when looping is off. | [Queue wrap](https://github.com/audacity/audacity/commit/388afe3bc4e734cc5e3d9193be98a7f388f0f24b) · [Queue growth](https://github.com/audacity/audacity/commit/5c5a6e0ad3b9323a464871844e7b940863a0f8de) · [Playback stutter](https://github.com/audacity/audacity/commit/1cbaf4bf68da230a5ca8f3f256532cda441771f7) |
| Keep the latest scrub position while the audio thread refills its buffers. | [Absolute seeks](https://github.com/audacity/audacity/commit/ca29da74fb81a9aaef96646cf849c2cf9bb5a7b8) · [Overlapping requests](https://github.com/audacity/audacity/commit/b03ace2831f1fc41cf2f90dc448b664157bad563) |
| Place recording gaps using captured frames even if the playhead display falls behind. Keep the audio worker attached to its engine during shutdown. | [Recording dropouts](https://github.com/audacity/audacity/commit/7b412af875df130ae2d8de22acb9bba1e0344659) · [Worker lifetime](https://github.com/audacity/audacity/commit/9189b73dc4aad3cc3a49a6d864110c2416828def) |
| Preserve splits and hidden audio at edit boundaries. Clear stale Amplify output after cancellation. | [Clip edges](https://github.com/audacity/audacity/commit/51775e68bdd5c280794f068a096046e2e8872bc3) · [Trim restoration](https://github.com/audacity/audacity/commit/6561eb91f7a0871cd5f644f8225306a5e36e215a) · [Amplify](https://github.com/audacity/audacity/commit/56c15245b8323117b0af59e5060d9d8223e14c5e) |
| Reduce momentary volume dips when changing the stretch ratio. | [Phase continuity](https://github.com/audacity/audacity/commit/dd00fd8cade8759158eb9f0a200c6d24ae15e842) |
| Preserve the fader level when exporting a mono track to mono, regardless of stereo pan. | [Mono mixdown](https://github.com/audacity/audacity/commit/9aae079d4d98a04afd233eabfd1f44b47c1a6a1e) |
| Preserve artist and year through FFmpeg export and import. Standard fields take precedence over conflicting custom tags. | [Export](https://github.com/audacity/audacity/commit/68029cd6fd10b904109b43a0385749343c765e97) · [Import](https://github.com/audacity/audacity/commit/e08338e5b09ca8fde0f131eedae550a891a4aeae) · [Case handling](https://github.com/audacity/audacity/commit/b6b6d7e2a297ea666682b4b2c2f96663b4d3e0c2) · [Precedence](https://github.com/audacity/audacity/commit/52abd1b9ad438ce8a32eb42be0c49711d8cfbfa9) · [Shared mapping](https://github.com/audacity/audacity/commit/32280858c1b09726f7de0423d420bc165f921097) · [WMA and copyright](https://github.com/audacity/audacity/commit/2a6c9ac8c0ad76d11c8e493ac563ad68ff021f25) |

### How we checked this build

- [Core tests](../swiftui/engine/tests/core_test.cpp) reproduce skipped playback timestamps and a Windows text decoding failure. With a steady 440 Hz test tone, the lowest level measured over 256 samples during stretch changes rose from 0.177 to 0.629 RMS.
- [Project tests](../swiftui/engine/tests/project_test.cpp) check saved database pages, clip boundaries, mono levels, and artist and year round trips through M4A, WMA and custom FFmpeg.
- [Transport tests](../swiftui/engine/tests/engine_smoke_test.cpp) exercise rapid seeking, looping and variable speed on Mac audio output. [Recording tests](../swiftui/engine/tests/recording_test.cpp) simulate capture gaps without a microphone.

Some upstream fixes were already covered by Studio. For example, Studio already [drains recording buffers before resetting channel counts](https://github.com/audacity/audacity/commit/75b5be16d2503d8bb5f095db704016f8f8ce382e) and [generates silence at the selected time](https://github.com/audacity/audacity/commit/6c2198e30bba986e7b93a47be49fbfd160bcd264).
