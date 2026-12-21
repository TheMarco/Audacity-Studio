# Audacity Studio 4.0.3 for macOS

**Audacity Studio** is a native macOS **SwiftUI + Metal** audio workstation modeled on **Adobe Audition**, built on **Audacity 4.0.2's C++ AU3 engine** (`libAudacityEngine.dylib`).

## Architecture

- **`swiftui/engine/`** — Headless C++ / Objective-C++ AU3 engine shared library (`libAudacityEngine.dylib`) + C ABI ([`include/audacity_engine.h`](engine/include/audacity_engine.h)):
  - Links Audacity 4.0.2's `au3/libraries`, `au3/modules/import-export`, `src/effects/builtin_collection`, `libnyquist`, `vst_sdk_3`, `au3-audio-unit`, PortAudio/CoreAudio, SoXR, SoundTouch, SBSMS, and SQLite `.aup3`/`.aup4` project storage without QtQuick/QML or wxWidgets GUI.
  - Registers all built-in C++ effects, generators, and analyzers, all bundled Nyquist `.ny` plugins + Nyquist Prompt IDE, macOS Audio Units (with native Cocoa UI hosting), and VST3 plugins (with native `IPlugView` NSView hosting).
- **`swiftui/app/`** — Native macOS SwiftUI + Metal frontend (`Swift 5.10+`, macOS 14+ Apple Silicon):
  - **120fps Metal GPU Shaders** ([`AudioShaders.metal`](app/Sources/AudacityStudio/Shaders/AudioShaders.metal)) for anti-aliased Peak+RMS waveforms and Adobe Audition Magma/Cyan/Grayscale STFT Spectral Frequency Display.
  - **Multitrack Editor**: Pixel-locked scrolling time ruler, Audition track headers (`M`/`S`/`R`/`I`, pan knob, gain slider, FX badge, mini-meter, automation & spectral toggles), Move / Time Select / Razor / Razor-All / Slip / Envelope / Spectral Box / Time-Stretch tools, fade handles, equal-power crossfades, AU3 volume automation overlays, marker tracks, and drag-and-drop import.
  - **Waveform + Spectral Frequency Editor**: Split dual-channel Metal waveform + spectrogram, Spectral Marquee selection with Spectral Delete/EQ/Noise Print capture, and Audition's floating *Adjust Amplitude* HUD.
  - **Real-Time Multitrack Mixer, Effects Rack & Precision Analysis**: 16-slot per-track & Master Bus real-time FX rack, vertical studio dB faders, live vDSP FFT RTA spectrum, stereo Lissajous phase scope, Dynamics & EQ curve visualizers, Plot Spectrum, WCAG 2.0 Contrast analyzer, Export & Export Multiple, Import Raw, Metadata editor, Macros/Batch processing, and Hardware Preferences.

## Requirements (macOS Apple Silicon)

- macOS 14.0+ (arm64) & Xcode Command Line Tools (`swift`, `clang++`)
- Python 3 for packaging the app's native libraries. The build includes Qt in the app bundle. Formats provided by FFmpeg use a separately installed FFmpeg runtime.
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

Set `STUDIO_DIST_DIR` to an absolute output directory to keep an existing app in `swiftui/dist`. The build and signing scripts use the same directory.

### Build for distribution

Homebrew's Qt dependencies may require a newer macOS version than the app targets. The signing script checks the arm64 deployment target of every bundled binary before signing. To use the official Qt macOS SDK, point `STUDIO_QT_PREFIX` at the directory containing `lib/cmake/Qt6`. Use a fresh engine build directory when switching SDKs because CMake caches the SDK location.

```bash
export STUDIO_QT_PREFIX="$HOME/Qt/6.11.2/macos"
export STUDIO_ENGINE_BUILD_DIR="$PWD/swiftui/build-engine/qt-sdk"
export STUDIO_DIST_DIR="$PWD/swiftui/dist/qt-sdk"
./swiftui/scripts/build_app.sh
```

The app bundles Qt and its required libraries. For M4A, AC3, WMA and Matroska support, install a compatible FFmpeg runtime separately and restart the app. The available formats depend on the encoders installed.

### Run the engine and editor tests

After configuring the engine, run these commands from the repository root with the same environment as the build.

```bash
engine_dir="${STUDIO_ENGINE_BUILD_DIR:-swiftui/build-engine}"
cmake --build "$engine_dir" --target audacity_engine_smoke_test audacity_project_test audacity_meter_test audacity_recording_test
ctest --test-dir "$engine_dir" -R '^studio\.' --output-on-failure
swift test --package-path swiftui/app --filter EditorTests
```

The recording test feeds generated samples to the capture track without opening a microphone. The meter test accepts an optional duration in seconds for a real-time stereo endurance run, for example `"$engine_dir/audacity_meter_test" 600`. On a machine without FFmpeg, run `"$engine_dir/audacity_engine_smoke_test" "$PWD/share" --without-ffmpeg` to verify the format list and export error handling.

## License

Inherits Audacity's GPLv3 license. See [`LICENSE.txt`](../LICENSE.txt) at the repository root.
