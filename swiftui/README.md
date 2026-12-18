# Audacity Studio — Native macOS SwiftUI + Metal UI for Audacity 4.0.2

**Audacity Studio** is a native macOS **SwiftUI + Metal** audio workstation modeled on **Adobe Audition**, bridged directly to **Audacity 4.0.2's full headless C++ AU3 engine** (`libAudacityEngine.dylib`). Every Audacity 4.0.2 capability is preserved and exposed — nothing is stripped.

## Architecture

- **`swiftui/engine/`** — Headless C++ / Objective-C++ AU3 engine shared library (`libAudacityEngine.dylib`) + C ABI ([`include/audacity_engine.h`](engine/include/audacity_engine.h)):
  - Links Audacity 4.0.2's `au3/libraries`, `au3/modules/import-export`, `src/effects/builtin_collection`, `libnyquist`, `vst_sdk_3`, `au3-audio-unit`, PortAudio/CoreAudio, SoXR, SoundTouch, SBSMS, and SQLite `.aup3`/`.aup4` project storage without QtQuick/QML or wxWidgets GUI.
  - Registers all built-in C++ effects, generators, and analyzers, all bundled Nyquist `.ny` plugins + Nyquist Prompt IDE, macOS Audio Units (with native Cocoa UI hosting), and VST3 plugins (with native `IPlugView` NSView hosting).
- **`swiftui/app/`** — Native macOS SwiftUI + Metal frontend (`Swift 5.10+`, macOS 14+ Apple Silicon):
  - **120fps Metal GPU Shaders** ([`AudioShaders.metal`](app/Sources/AudacityStudio/Shaders/AudioShaders.metal)) for anti-aliased Peak+RMS waveforms and Adobe Audition Magma/Cyan/Grayscale STFT Spectral Frequency Display.
  - **Multitrack Editor**: Pixel-locked scrolling time ruler, Audition track headers (`M`/`S`/`R`/`I`, pan knob, gain slider, FX badge, mini-meter, automation & spectral toggles), Move / Time Select / Razor / Razor-All / Slip / Envelope / Spectral Box / Time-Stretch tools, fade handles, equal-power crossfades, AU3 volume automation overlays, marker tracks, and drag-and-drop import.
  - **Waveform + Spectral Frequency Editor**: Split dual-channel Metal waveform + spectrogram, Spectral Marquee selection with Spectral Delete/EQ/Noise Print capture, and Audition's floating *Adjust Amplitude* HUD.
  - **Real-Time Multitrack Mixer, Effects Rack & Precision Analysis**: 16-slot per-track & Master Bus real-time FX rack, vertical studio dB faders, live vDSP FFT RTA spectrum, stereo Lissajous phase scope, Dynamics & EQ curve visualizers, Plot Spectrum, WCAG 2.0 Contrast analyzer, Export & Export Multiple (all 13 AU3 codecs), Import Raw, Metadata editor, Macros/Batch processing, and Hardware Preferences.

## Requirements (macOS Apple Silicon)

- macOS 14.0+ (arm64) & Xcode Command Line Tools (`swift`, `clang++`)
- `cmake`, `ninja`, and Homebrew `qtbase` (for `Qt6::Core`/`Network`/`Gui` used by `au3-strings`, `au3-network-manager`, `au3-musehub`; QtQuick/QML is **not** required):
  ```bash
  brew install cmake ninja qtbase
  ```

## Build & Run

```bash
git clone --recurse-submodules https://github.com/TheMarco/Audacity-SwiftUI.git
cd Audacity-SwiftUI

# Build headless AU3 C++ engine + SwiftUI Metal app + package Audacity Studio.app
./swiftui/scripts/build_app.sh

# Launch the native macOS app
open "swiftui/dist/Audacity Studio.app"
```

### Run Automated Headless Engine Smoke Tests

```bash
cmake --build swiftui/build-engine --target audacity_engine_smoke_test
./swiftui/build-engine/audacity_engine_smoke_test ./share
```

## License

Inherits Audacity's GPLv3 license. See [`LICENSE.txt`](../LICENSE.txt) at the repository root.
