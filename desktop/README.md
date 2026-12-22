# Audacity Studio Desktop Preview

A lightweight, offline multitrack editor for Apple Silicon Macs, Windows x64 and Linux x64. This is a preview of a shared desktop implementation, separate from the full [SwiftUI Studio](../swiftui/) for macOS. It can be installed alongside the Mac app.

## Try it

Choose **Try the demo** for an original four-track session. Press Space to play. Use S on the selected clip to split at the playhead. Drag a clip to move it or its edges inward to trim. Click **FX** for volume, pan and two shelving EQ bands. M and S on track headers control mute and solo. Use Ctrl/⌘ Z to undo and Ctrl/⌘ Shift Z to redo.

Drop a set of WAV stems together to open each on a separate track, aligned at zero. **Record** captures a new take starting at the cursor when the system webview supports microphone access. Stop to add it. **Save** writes a self-contained `.asdp` project with the source samples, mix and edit decisions. Open it with **Import**. **Export** renders the audible mix as a 16- or 24-bit stereo WAV at 48 kHz. Solo and mute affect export.

The preview keeps its audio in memory and is intended for small and medium sessions. Other audio codecs and recording depend on the OS and webview. There is no background playback while recording. Session files are specific to the preview. For interchange use WAV stems. Direct Suno and ElevenLabs connections, the Studio MCP server, spectral editing, AU/VST hosting and native Audacity project support remain outside this preview.

## Software updates

Use **Updates** in the footer to check for new Desktop Preview releases, change the daily check and automatic download settings, or skip a version. Verified updates install when you quit normally. You can cancel a pending update before quitting. If you use a Debian package, update through your package manager or download the new package. Background checks are off during MCP sessions. The full Mac app has a separate release channel.

## Connect an assistant

Configure a local stdio MCP server in your assistant. Use the installed executable as the command, with one argument, `--mcp`. For example on a Mac with the preview in Applications

```json
{
  "mcpServers": {
    "studio-preview": {
      "command": "/Applications/Audacity Studio Preview.app/Contents/MacOS/audacity-studio-desktop",
      "args": ["--mcp"]
    }
  }
}
```

On Windows use the installed `audacity-studio-desktop.exe`. On Linux use the executable or the AppImage. A new editor window opens with **MCP connected** in the footer. Import stems into that window, then ask the assistant to list the tracks, solo the drums or bring a vocal down 3 dB. For an empty window you can ask it to open the built-in demo. It can see track names, clip positions and levels, adjust the mix, control playback, split clips and undo edits. Changes share the manual undo history. File selection, saving and export remain in your hands. Opening Studio normally leaves the connection off.

## Build and test

Use Node 22, Rust stable 1.94 or later, and the [Tauri 2 desktop prerequisites](https://v2.tauri.app/start/prerequisites/) for your OS. From this directory run

```sh
npm ci
npm test
npm run tauri -- dev
```

The UI uses local ES modules. Tauri hosts the editor and handles native file saving. The same Web Audio graph handles playback and offline export. Node's built-in runner tests the timeline, sample conversion and project format.

| System | Packaging command | Output |
| --- | --- | --- |
| macOS 14+, arm64 | `npm run tauri -- build --bundles app,dmg --ci` | .app, .dmg |
| Windows x64 with WebView2 | `npm run tauri -- build --bundles nsis,msi --ci` | setup.exe, .msi |
| Ubuntu 24.04 x64 with WebKitGTK 4.1 | `npm run tauri -- build --bundles deb,appimage --ci` | .deb, .AppImage |

The [desktop workflow](../.github/workflows/studio-desktop.yml) produces development artifacts under GitHub Actions. Local bundles land in `src-tauri/target/release/bundle/`. These builds have no distribution signing or notarization. The workflow does not publish releases or change the full macOS app.
