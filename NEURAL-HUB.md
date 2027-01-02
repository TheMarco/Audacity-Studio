# Audacity Studio 4.2.0 · Neural Creative Suite

**Neural Creative Suite 0.2.5** · Choose **Create in Neural Hub…** from Audio Generation on Mac or AI Studio on Windows and Linux. Select an audio tool. Review the returned audio before adding a track. Choose the provider account and review the inputs before you approve **Run once**. Each run may cost credits. If no file arrives, check the provider’s history before trying again.


The [Hub integration](https://github.com/TheMarco/Audacity-Studio/tree/codex/neural-hub) adds a shared Neural Hub menu and an offline guide. The [published 4.1.1 installers](https://github.com/TheMarco/Audacity-Studio/releases/tag/v4.1.1) keep their independent setup. [Download the Mac installer](https://github.com/TheMarco/NeuralCreativeSuite/releases/download/v0.2.5/Install-Audacity-Studio-4.2.0-macOS-arm64.zip) or open **Neural Hub → Apps** to install Audacity Studio.

[Neural Creative Suite](https://themarco.github.io/NeuralCreativeSuite/) · [All five manuals](https://themarco.github.io/NeuralCreativeSuite/#guides)

## Windows and Linux with Neural Creative Suite

**Audacity Studio 0.6.0** can connect to Hub when installed from the [suite downloads](https://themarco.github.io/NeuralCreativeSuite/#downloads). Choose the kit for your computer, extract the whole folder and run **Install Neural Hub**. On Linux use the Ubuntu 24.04 instructions in the kit. Keep a backup of projects that you also edit with an older version.

Open **Neural Hub → Apps** and launch Audacity Studio. Open **AI Studio**, then choose **Manage Hub Connections…**. Sign in through your browser and check which tools the service offers. You can close and reopen your editor without signing in again. Remembered accounts reconnect when Hub opens online. If access expires, reconnect from **Connections**.

Use **Hub → Apps → Check for Updates** for this installation. Quit Hub and the editors before installing a newer kit. Existing standalone downloads have separate installers. A test profile or a loose copy cannot enroll itself in your suite. Keep the two editions separate when you test a project.

Maintainers can run the installed executable with `--check-neural-hub` to check that Hub recognizes this copy and can report local help status. A successful check exits with code 0, even without the optional model. It leaves your projects and AI settings alone. The integration workflow checks both the enrolled copy and an identical copy outside the installation. It produces no public download.

## Set up on Mac

1. Back up your project and quit earlier versions. Use an Apple silicon Mac with macOS 14 or later. Apple has notarized the signed Mac installers.
2. Open **Install Audacity Studio**. Choose **Install Both** if Neural Hub is missing. Setup verifies and reuses a compatible Hub. Canceling the required step cancels the editor installation. Setup offers **Applications → Neural Creative Suite** for all users or **Home → Applications → Neural Creative Suite** for your account.
3. In the application menu next to the Apple logo, choose **Manage Hub Connections…**. Pick **Connect…** beside any listed provider or **Add MCP Server** for your own endpoint. Hub starts offline and asks before going online. **Help → Neural Hub Help** opens the connection guide.
4. Choose **Help → Audacity Studio Help** for the editor manual. In the complete Mac kit, **All guides** opens any of the five manuals offline.

Open **AI & MCP → AI & MCP Studio (Audio Generation)… → Create in Neural Hub…**. Preview a 48 kHz mono reference tone before adding a track. Mac Voices and the existing generation tools stay in Audacity Studio.

## Ask and walkthroughs

This version adds **Ask Audacity Studio** to the linked Mac and portable builds. Choose **Help → Ask Audacity Studio** on Mac or **Ask** on the desktop toolbar. Explore 17 offline guides including recording, removing hiss, mixing music under speech, saving and exporting. Click **Show me**, follow the outline, and choose **Why?** for an explanation. The guide leaves edits to you. Choose **Stuck?** for a check you can try at the current step.

**Local AI** is optional. Neural Hub manages one LFM3-1.7B copy for the suite, with separate model terms and a switch for each editor. The guide works before setup. [Using and building the guide](guides/README.md)

## Compatibility and rollback

The Hub keeps sign-ins for the current session. Connecting lets you inspect a provider’s tools. Only compatible actions appear in the editor. Existing accounts and paid actions remain in their original apps. To return to the earlier version, quit this version, open the regular editor and use your project backup. Leave Hub in place if another editor uses it. Rerun setup to repair a missing Hub.

The Windows and Linux version is 0.6.0. Its Hub bridge requires the SDK. The [earlier standalone downloads](https://github.com/TheMarco/Audacity-Studio/releases/tag/desktop-v0.5.1) remain on 0.5.1.

Build from the [Hub 0.2.0 instructions](https://github.com/TheMarco/NeuralCreativeSuite/blob/main/docs/HANDOFF.md) with the matching SDK and editor branches. See [Using Neural Hub](https://github.com/TheMarco/NeuralCreativeSuite/blob/main/docs/Using%20Neural%20Hub.md) for instructions on sharing results between apps.
