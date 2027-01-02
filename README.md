<a href="https://themarco.github.io/Audacity-Studio/film/"><img src="website/assets/studio-banner.jpg" width="100%" alt="Audacity Studio — The artist is still you. Watch the 84-second film."></a>

<p align="center">
  <strong><a href="https://github.com/TheMarco/Audacity-Studio/releases/download/v4.1.1/Audacity-Studio-4.1.1-macos-arm64.dmg">Download for Mac</a></strong>
  &nbsp; · &nbsp; <strong><a href="https://themarco.github.io/Audacity-Studio/#desktop-downloads">Download for Windows &amp; Linux</a></strong>
  &nbsp; · &nbsp; <a href="https://themarco.github.io/Audacity-Studio/">Website</a>
  &nbsp; · &nbsp; <a href="https://themarco.github.io/Audacity-Studio/film/">Watch the film</a>
  &nbsp; · &nbsp; <a href="https://themarco.github.io/Audacity-Studio/manual/">Manual</a>
  &nbsp; · &nbsp; <a href="https://github.com/TheMarco/Audacity-Studio/releases">Release notes</a>
</p>

**Audacity Studio is a free, open-source, AI-first audio editor.** Record takes, cut clips, automate a mix and export the master. Mac and Windows/Linux use separate version numbers. Both downloads below are current.

## Neural Creative Suite

**Mac suite 0.2.7** · Connect an agent to the editor and look for `hub_list_providers`. Use `hub_list_tools` and `hub_get_tool_schema` to inspect available workflows. Recognized lookups on trusted servers run automatically. Check the tool’s approval reason and review possible charges or changes in Hub. The agent can propose a plan with `hub_prepare_plan`, check `hub_list_jobs` and withdraw an item with `hub_cancel_job`. Stop recording first. Audition the WAV, then choose **Add Track** or **Discard**.

**Neural Creative Suite 0.2.5** · Choose **Create in Neural Hub…** from Audio Generation on Mac or AI Studio on Windows and Linux. Select an audio tool. Review the returned audio before adding a track. Choose the provider account and review the inputs before you approve **Run once**. Each run may cost credits. If no file arrives, check the provider’s history before trying again.


[Download for Apple silicon](https://github.com/TheMarco/NeuralCreativeSuite/releases/download/v0.2.5/Install-Audacity-Studio-4.2.0-macOS-arm64.zip) · [Install with Neural Hub](https://themarco.github.io/NeuralCreativeSuite/#downloads)

Audacity Studio 4.2.0 for Mac includes [Neural Hub](https://github.com/TheMarco/NeuralCreativeSuite). Use **Audacity Studio → Manage Hub Connections…** even before opening a project. Choose **AI & MCP → AI & MCP Studio (Audio Generation)… → Create in Neural Hub…** to review a 48 kHz reference tone. Accept it to add a track, then use normal undo if needed. Existing Suno, ElevenLabs and local tools keep their own controls.

Audacity Studio 0.6.0 for Windows and Linux has its own update channel. The standalone installers below are Mac 4.1.1 and desktop 0.5.1. Keep project backups and the previous editor.

Try “How do I fade out?” for a walkthrough. Ask “How do I split stems?” to find the instructions for separating parts of a recording. Ask searches the manual and walkthroughs offline. Choose **Show me** to follow a walkthrough. A manual answer shows the relevant passage directly.

The [shared guide system](guides/README.md) adds 18 offline guides. Click the question mark beside Export on Mac or **Ask** on the desktop toolbar. Ask “How do I make those words quieter?” and choose **Show me**. The guide follows the selection to the volume control. Optional Local AI in Neural Hub can highlight a step. Choose **Stuck?** for a check you can try at the current step.

[Release notes, Mac setup and rollback](NEURAL-HUB.md)

**New in [Mac 4.1.1](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.1.1) and [Windows and Linux 0.5.1](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1)**

On **Mac**, this patch fixes a freeze when you press Stop while scrubbing. Joining clips preserves one-sample gaps and gain changes, even if you split and rejoin at the same cut. Stereo punch recordings stay aligned when you paste audio before them.

On **Windows and Linux**, waveform paste keeps clip effects with the copied audio. Resize a loop without resetting the last repeat, and ask an assistant to split one clip without cutting the rest of your selection.

Both editions keep attached markers with the marked audio after a split and protect saved export presets if the collection can’t be read.

[Editor guide](docs/studio-editor.md) · [Working with takes](https://themarco.github.io/Audacity-Studio/manual/#takes) · [Queuing exports](https://themarco.github.io/Audacity-Studio/manual/#delivery)

**Audacity engine updates** · A [daily check](https://github.com/TheMarco/Audacity-Studio/actions/workflows/studio-engine-watch.yml) flags upstream changes for review. We adapt relevant fixes and test them in Studio. See [open findings](https://github.com/TheMarco/Audacity-Studio/issues/1), [review decisions](.github/engine-watch/history.md) and [shipped fixes](docs/engine-updates.md).

[![The multitrack editor with three aligned tracks, an inspector and a live mixer](website/assets/screens/multitrack.webp)](https://themarco.github.io/Audacity-Studio/#studio)

## Split a mix on Mac, Windows or Linux

Right-click a waveform or clip and choose **Split Stems…** to separate vocals and backing, or open four or six parts as aligned tracks. After a one-time model download, separation runs locally without an account or credits.

[Mac](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#split-stems) uses Apple silicon acceleration. [Windows and Linux](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#split-stems) support CPU processing and optional NVIDIA CUDA. Windows also supports DirectML.

## AI Audio Tools for Mac, Windows and Linux

Clean up an interview without a noise print, isolate a voice, restore detail to muffled speech or rebuild clipped peaks. Switch between **Original** and **Result** at the same playback position before applying an edit.

**Neural Quantize** moves recorded notes and drum hits toward the grid or another performance. Link up to 16 tracks to keep the microphones together. One Undo restores the group.

**Model Manager** downloads and verifies the models you choose. Built-in processing works offline after installation. With a local [ComfyUI](docs/local-audio-tools.md#comfyui-on-this-computer) workflow, blend a single result or audition and import up to 12 aligned tracks.

[Interactive tour](https://themarco.github.io/Audacity-Studio/#ai-audio) · [Mac instructions](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#local-audio) · [Windows and Linux instructions](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#local-audio) · [Models and processing](docs/local-audio-tools.md)

## From a song idea to twelve tracks

On Windows and Linux, [open AI Studio → Suno](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#suno) and choose **Vocals + music** or **12 stems** on a finished take.

**On Mac**

1. **Create a song.** Open **AI & MCP Studio**, connect Suno and describe the sound. Bring your own lyrics or start with a song from your library.
2. **Choose a take.** Listen inside Studio, then choose **Get stems** for vocals and accompaniment or twelve individual parts.
3. **Make it yours.** Choose **Open in Multitrack**. The parts land on separate tracks at the same starting point. Mute the original vocal, record a new one and ride the faders.

[Follow the Mac Suno walkthrough](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#suno) · [Try the three-track mixer in your browser](https://themarco.github.io/Audacity-Studio/#mixer-demo)

<p>
  <a href="https://themarco.github.io/Audacity-Studio/manual/?platform=mac#suno"><img width="49%" src="website/assets/screens/suno.webp" alt="Example song prompt and settings in the Suno composer"></a>
  <a href="https://themarco.github.io/Audacity-Studio/manual/?platform=mac#mixing"><img width="49%" src="website/assets/screens/mix.webp" alt="The mixer and track controls in a Studio session"></a>
</p>

## An assistant at the mixer

**“Solo the drums.”** Connect a compatible assistant through [Agent Hub on Mac](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#agent-hub) or the [local MCP server on Windows and Linux](desktop/README.md#connect-an-assistant). Ask it to list the tracks, change the mix or play a passage. The changes happen in the session you have open.

Studio also works as an **MCP client**. Direct a voiceover with ElevenLabs, explore Scenario models, or connect another [compatible provider](https://themarco.github.io/Audacity-Studio/manual/#providers). Recording, editing, mixing and Mac Voices work locally without a provider account. Online services may charge separately for generation, stem separation and downloads.

## Listen closely

**Repair a recording.** [Hear the same take before and after Clip Fix](https://themarco.github.io/Audacity-Studio/#restoration). It estimates the curves of flattened peaks. Heavy distortion can remain. Open **Restore** to fix clipped peaks, reduce hiss, remove clicks and edit a frequency band. On [Mac](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#restoration), work beside the timeline in a sidebar. On [Windows and Linux](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#restoration), a separate window lets you preview a repair before applying it.

Zoom into a quiet waveform or trim a breath at a zero crossing. To remove a whistle without cutting time, [select its frequency range in the spectrogram](https://themarco.github.io/Audacity-Studio/manual/#waveform) and use Band EQ or Spectral Delete. Mac supports Audio Units, VST3 and Nyquist. On Windows and Linux, open **Source FX** to render compatible VST3 effects. Check loudness, stereo phase and true peak before [exporting the mix](https://themarco.github.io/Audacity-Studio/manual/#export).

[![Stereo waveform and frequency detail in the Studio spectrogram](website/assets/screens/spectral.webp)](https://themarco.github.io/Audacity-Studio/manual/#waveform)

## Get Studio

| Edition | Availability |
| --- | --- |
| **Mac · 4.1.1** | [Download the signed and notarized DMG](https://github.com/TheMarco/Audacity-Studio/releases/download/v4.1.1/Audacity-Studio-4.1.1-macos-arm64.dmg) · [SHA-256](https://github.com/TheMarco/Audacity-Studio/releases/download/v4.1.1/Audacity-Studio-4.1.1-macos-arm64.dmg.sha256) · Apple silicon, macOS 14 or later |
| **Windows x64 · 0.5.1** | [Setup EXE](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_x64-setup.exe) · [MSI](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_x64_en-US.msi) · Requires WebView2 |
| **Linux x64 · 0.5.1** | [Debian package](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_amd64.deb) · [AppImage](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/Audacity-Studio-Preview_0.5.1_amd64.AppImage) · Tested on Ubuntu 24.04 |

The Windows and Linux installers are unsigned. Choose one package for your system. [Release notes](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1) · [SHA-256](https://github.com/TheMarco/Audacity-Studio/releases/download/desktop-v0.5.1/SHA256SUMS.txt)

Windows and Linux include the Audacity C++ engine, multitrack recording, spectral repair, reversible VST3 processing, local stem separation, aligned stem export, AI Audio Tools, AI Studio and 28 local MCP tools. Keep your original projects and save editable sessions as .asdp files. [Installation and first mix](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#desktop) · [Windows and Linux guide](desktop/README.md) · [Tested build](https://github.com/TheMarco/Audacity-Studio/actions/runs/52559839727)

Open the DMG and drag **Audacity Studio** into **Applications**. If you’re upgrading from 4.0.4 or earlier, save your work and quit Studio first. Starting with 4.0.5, choose **Audacity Studio → Check for Updates…** to manage automatic updates.

Choose the [Mac manual](https://themarco.github.io/Audacity-Studio/manual/?platform=mac#first-session) or the [Windows and Linux manual](https://themarco.github.io/Audacity-Studio/manual/?platform=desktop#first-session) for your first session. [Compare keyboard shortcuts](https://themarco.github.io/Audacity-Studio/manual/?platform=both#shortcuts) when switching editors.

## Under the hood

The [native Mac editor](swiftui/README.md#build--run) uses the Audacity C++ audio engine, SwiftUI and Metal. The [Windows and Linux editor](desktop/) uses Tauri, a native Rust mixer and CPAL for playback and recording, with Web Audio for compatibility and offline mixdown. Windows and Linux run the same C++ engine in a separate process for formats, Audacity projects, analysis and offline effects. The [website](website/) includes the interactive demo, film and searchable manual.

Audacity Studio is an independent fork of [Audacity 4.0.2](https://github.com/audacity/audacity). Thanks to the Audacity contributors whose work makes Studio possible.

**License** · [GNU GPL v3](LICENSE.txt). Most upstream code is GPL v2 or later. Third-party libraries in `au3/lib-src` and VST3-related code have separate terms. Documentation is CC BY 3.0 unless otherwise noted.
