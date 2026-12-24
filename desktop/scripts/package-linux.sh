#!/usr/bin/env bash
# Build a host-WebKit AppImage from the Tauri runtime and app executable.
# Keep the same GTK, WebKit and audio stack as the tested Debian install.
# Launch directly so an MCP client's arguments and stdio reach the editor.
set -euo pipefail
image=$(realpath "$1")
debian=$(realpath "$2")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
chmod +x "$image"
offset=$("$image" --appimage-offset)
[[ "$offset" =~ ^[0-9]+$ && "$offset" -gt 0 ]]
(cd "$work" && "$image" --appimage-extract >/dev/null)
exe=audacity-studio-desktop
root="$work/Studio.AppDir"
mkdir "$root"
cp -a "$debian/usr" "$root/"
# Retain Tauri's AppImage bundle marker for the platform updater.
test -x "$work/squashfs-root/usr/bin/$exe"
install -m755 "$work/squashfs-root/usr/bin/$exe" "$root/usr/bin/$exe"
desktop=$(find "$root/usr/share/applications" -name '*.desktop' -print -quit)
test -n "$desktop"
cp "$desktop" "$root/"
icon=$(sed -n 's/^Icon=//p' "$desktop" | head -n 1)
test -n "$icon"
png=$(find "$root/usr/share/icons" -type f -name "$icon.png" -print -quit)
test -n "$png"
cp "$png" "$root/$icon.png"
ln -s "$icon.png" "$root/.DirIcon"
cat > "$root/AppRun" <<'LAUNCH'
#!/bin/sh
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
exec "$here/usr/bin/audacity-studio-desktop" "$@"
LAUNCH
chmod 755 "$root/AppRun"
# Preserve the unmodified type-2 runtime from this build, replacing its
# compressed filesystem only. Never write a partial output over the original.
head -c "$offset" "$image" > "$work/Studio.AppImage"
# The type-2 runtime in this toolchain decodes zstd and zlib.
mksquashfs "$root" "$work/app.squashfs" -quiet -noappend -all-root -comp zstd -b 1M
cat "$work/app.squashfs" >> "$work/Studio.AppImage"
chmod 755 "$work/Studio.AppImage"
test "$("$work/Studio.AppImage" --appimage-offset)" = "$offset"
mkdir "$work/verify"
(cd "$work/verify" && "$work/Studio.AppImage" --appimage-extract >/dev/null)
cmp "$root/AppRun" "$work/verify/squashfs-root/AppRun"
worker=$(find "$work/verify/squashfs-root" -type f -path '*/engine/stems/studio-stems' -print -quit)
"$worker" --self-test
mv "$work/Studio.AppImage" "$image"
