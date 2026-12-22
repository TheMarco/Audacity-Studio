# Audacity engine updates

The Mac editor uses Audacity’s C++ audio engine with a SwiftUI and Metal interface. We review upstream changes, adapt fixes that apply to Studio and test them against our editor. The [Desktop Preview](../desktop/) uses a separate Web Audio engine.

## Why does GitHub say “behind”?

GitHub counts commits across both projects. That includes changes to Audacity’s interface, translations and build system. When we bring a fix into Studio independently, it gets a new commit ID. GitHub still counts the original commit as missing, even when both editors contain the fix.

## December 22, 2026 · Mac 4.0.5

**Released in [Studio 4.0.5](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.0.5).** [Studio commit 9b9f08a](https://github.com/TheMarco/Audacity-Studio/commit/9b9f08a0211b7fdcde601ca22403a094cb691969) adapts 21 upstream changes. If you use 4.0.4 or earlier, install 4.0.5 manually to get these fixes and enable future in-app updates.

We reviewed the changes between our common ancestor and [Audacity’s December 22 snapshot](https://github.com/audacity/audacity/commit/dbf07d358b883b569557e0422de2123c002902ea) against the files Studio builds. The links below credit the original Audacity work.

| What changed in Studio | Upstream changes |
| --- | --- |
| Open Windows projects containing emoji and other characters that use UTF-16 surrogate pairs. | [Project text decoding](https://github.com/audacity/audacity/commit/810f4de786cea1c6df337643359dcf03bfba569e) |
| Use the intended database page size when copying a project and keep the audio block count current while loading. | [Save As and compaction](https://github.com/audacity/audacity/commit/5200ce0818e85e58b918fd741011b4751cab0281) · [Block accounting](https://github.com/audacity/audacity/commit/2272563d8f02355d4ca055af39d2215b85517ea0) |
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
