# Audacity Studio 4.2.0 · Neural Creative Suite preview

The [preview source](https://github.com/TheMarco/Audacity-Studio/tree/codex/neural-hub-preview) adds a shared Neural Hub menu and an offline guide. The [published 4.1.1 installers](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.1.1) keep their independent setup. This preview has no public binary release.

## Try the Mac preview

1. Back up your project and close earlier pilot builds. Use an Apple silicon Mac with macOS 14 or later for this local package. It has a development signature. Keep your regular installation.
2. Open **Install Audacity Studio**. Choose **Install Both** if Neural Hub is missing. Setup verifies and reuses a compatible Hub. Canceling the required step cancels the editor installation. The pilot apps go in **Home → Applications → Neural Hub Pilot**.
3. In the application menu next to the Apple logo, choose **Manage Hub Connections…**. Pick **Connect…** beside any listed provider or **Add MCP Server** for your own endpoint. Hub starts offline and asks before going online. **Help → Neural Hub Help** works offline.

Open **AI & MCP → AI & MCP Studio (Audio Generation)… → Create in Neural Hub…**. Preview a 48 kHz mono reference tone before adding a track. Mac Voices and the existing generation tools stay in Audacity Studio.

## Shared Help development build

This worktree adds **Ask Audacity Studio** on top of the earlier pilot. Choose **Help → Ask Audacity Studio** on Mac or **Ask** on the desktop toolbar. Explore 15 offline guides including recording, removing hiss, mixing music under speech, saving and exporting. Click **Show me**, follow the outline, and choose **Why?** for an explanation. The guide leaves edits to you.

**Local AI** is optional. Neural Hub manages one LFM3-1.7B copy for the suite, with separate model terms and a switch for each editor. The guide works before setup. [Using and building the guide](guides/README.md)

## Compatibility and rollback

The Hub keeps sign-ins for the current session. Connecting lets you inspect a provider’s tools. Only compatible actions appear in the editor. Existing accounts and paid actions remain in their original apps. To return to the published version, quit the pilot, open the regular editor and use your project backup. Leave Hub in place if another pilot editor uses it. Rerun setup to repair a missing Hub.

The separate Windows and Linux source preview is 0.6.0. Its Hub bridge requires the SDK. The [current desktop downloads](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1) remain on 0.5.1. Windows and Linux require separate native builds. This preview kit contains Mac installers only.

Build from the [Hub 0.2.0 instructions](https://github.com/TheMarco/Neural-Hub/blob/main/docs/HANDOFF.md) with the matching SDK and editor branches. See [Using Neural Hub](https://github.com/TheMarco/Neural-Hub/blob/main/docs/Using%20Neural%20Hub.md) for instructions on sharing results between apps.
