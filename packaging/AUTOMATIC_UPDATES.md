# Studio software updates

Install the first updater-enabled build manually. The full Mac app and Desktop Preview have separate release channels. Both check GitHub on launch when due and then hourly while running, allowing 24 hours between successful checks. The user can disable background checks, choose notification only, skip a version, download explicitly or cancel a pending installation. A normal quit after the save decision applies a verified update. If installation fails, that version requires an explicit retry.

## Publishing a full Mac update

1. Use a new stable `vX.Y.Z` tag in `TheMarco/Audacity-SwiftUI`. Match the version in `swiftui/scripts/build_app.sh` and `StudioVersion.current`. Increment the bundle build number as well.
2. On the signing Mac, run `bash swiftui/scripts/build_app.sh` and `bash swiftui/scripts/sign_and_notarize.sh` with the same `STUDIO_DIST_DIR`. The release script requires Node.js and the Studio update signing key in addition to the Apple signing and notarization configuration.
3. Upload the stapled DMG, its checksum, `Audacity-Studio-X.Y.Z-macos-arm64.tar.gz` and the matching `.tar.gz.update.json` to the draft. Verify the file names and sizes before publishing as the latest stable release. The archive must contain the stapled `Audacity Studio.app` at its root.
4. The installed app checks the release at `/releases/latest`. Running from an installer volume or a location the user cannot write to requires a manual install. A newer release with only a DMG will offer the download page.

## Publishing Desktop Preview updates

Use `desktop-vX.Y.Z` and mark the GitHub release as a **prerelease** so it stays out of the Mac stable feed. The preview chooses the highest matching numeric version among the most recent 100 published releases. Keep the version aligned in package.json and its lockfile, Cargo.toml and Cargo.lock, tauri.conf.json and the MCP server description. Background checks are disabled for debug builds and MCP sessions.

The preview CI builds test installers. Download the final packages from the trusted build, verify their checksums, and replace the spaces in the product name with hyphens. Finish any platform signing before signing the update files. The Mac archive must contain a Developer ID signed, notarized and stapled `Audacity Studio Preview.app` with bundle ID `org.audacityteam.studio.portable` and team `3ML6V62AF5`. The CI test DMG and zip alone do not enable automatic Mac updates.

| Installation | Required package |
| --- | --- |
| Apple silicon | `Audacity-Studio-Preview-X.Y.Z-macos-arm64.tar.gz` |
| Windows x64 NSIS | `Audacity-Studio-Preview_X.Y.Z_x64-setup.exe` |
| Windows x64 MSI | `Audacity-Studio-Preview_X.Y.Z_x64_en-US.msi` |
| Linux x64 AppImage | `Audacity-Studio-Preview_X.Y.Z_amd64.AppImage` |

Run the following from the repository root, passing only the packages being released.

```sh
node packaging/sign_update.mjs dist/*.AppImage dist/*-setup.exe dist/*.msi dist/*-macos-arm64.tar.gz
```

Publish each file and its adjacent `.update.json` together without renaming or modifying either. The editor matches the running installer type. Windows waits for Studio to exit before starting the installer. Linux AppImages are replaced in place. Debian packages remain managed by the package manager.

## Key custody and rehearsal

The public verification key lives in [desktop/src-tauri/update-key.pub](../desktop/src-tauri/update-key.pub) and is also copied into the signed Mac app. Securely back up the corresponding private PEM at `~/.config/audacity-studio/update-signing-key.pem` outside the repository. Losing it prevents updates for existing installations. Never publish that file. The signer also accepts `AUDACITY_STUDIO_UPDATE_KEY` from a trusted secret store. Only a new distribution creating its first key should ever run `--init`.

Each signature covers the exact asset name, size and SHA-256 digest. The maximum package size is 1 GiB. Both Mac clients verify the bundle and developer identity and require Gatekeeper approval before staging. The full Mac test below uses the real downloader with local responses and swaps only a disposable copy. Set the paths and version to a signed archive, its adjacent signature and an older app.

```sh
cd swiftui/app
STUDIO_REHEARSAL="/absolute/path/to/update-folder" \
STUDIO_TEST_VERSION="4.0.5" \
STUDIO_PREVIOUS_APP="/absolute/path/to/previous/Audacity Studio.app" \
swift test --filter SoftwareUpdateTests
```

For Desktop Preview use `cargo test --locked updates::` in `desktop/src-tauri`. For the optional notarized Mac Preview rehearsal, put the matching public key beside the package as `update-key.pub`, set `STUDIO_TEST_RELEASE` to that directory and `STUDIO_TEST_VERSION` to the numeric version, and run `cargo test --locked update_signed_mac_rehearsal -- --ignored`.
