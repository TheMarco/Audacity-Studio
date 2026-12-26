#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${STUDIO_DIST_DIR:-${ROOT_DIR}/dist}"
APP_BUNDLE="${DIST_DIR}/Audacity Studio.app"
ENTITLEMENTS="${ROOT_DIR}/scripts/entitlements.plist"

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Marco van Hylckama Vlieg (3ML6V62AF5)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-AC_PASSWORD}"

if [ ! -d "${APP_BUNDLE}" ]; then
    echo "ERROR: ${APP_BUNDLE} not found. Run build_app.sh first."
    exit 1
fi

VERSION="$(plutil -extract CFBundleShortVersionString raw "${APP_BUNDLE}/Contents/Info.plist")"
DMG_PATH="${DIST_DIR}/Audacity-Studio-${VERSION}-macos-arm64.dmg"
NOTARY_ZIP="${DIST_DIR}/Audacity-Studio-${VERSION}-macos-arm64-notary.zip"

echo "==> [1/6] Bundling all non-system Frameworks & Dylibs (standalone, zero Homebrew refs)..."
python3 "${ROOT_DIR}/scripts/bundle_runtime.py" "${APP_BUNDLE}"

echo "==> [2/6] Cleaning metadata and signing inside-out with Developer ID + Hardened Runtime..."
chmod -R u+w "${APP_BUNDLE}"
find "${APP_BUNDLE}/Contents/Frameworks" -name "*.prl" -delete
xattr -cr "${APP_BUNDLE}"
find "${APP_BUNDLE}" -name ".DS_Store" -delete

# Remove stale build-time symlinks if any and sign all standalone dylibs in Frameworks/
for dylib in "${APP_BUNDLE}"/Contents/Frameworks/*.dylib; do
    [ -f "${dylib}" ] && [ ! -L "${dylib}" ] || continue
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${dylib}"
done

# Sign all bundled frameworks (inner binary first, then framework bundle)
for fw in "${APP_BUNDLE}"/Contents/Frameworks/*.framework; do
    [ -d "${fw}" ] || continue
    fw_name="$(basename "${fw}" .framework)"
    if [ -f "${fw}/Versions/A/${fw_name}" ]; then
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${fw}/Versions/A/${fw_name}"
    fi
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${fw}"
done

# Sign SwiftPM resource bundle in Contents/Resources if present
if [ -d "${APP_BUNDLE}/Contents/Resources/AudacityStudio_AudacityStudio.bundle" ]; then
    codesign --force --timestamp --sign "${SIGN_IDENTITY}" \
        "${APP_BUNDLE}/Contents/Resources/AudacityStudio_AudacityStudio.bundle"
fi

# Sign the standalone Metal inference process before sealing the app.
codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" \
    "${APP_BUNDLE}/Contents/Helpers/StudioStemWorker"

audio_helper="${APP_BUNDLE}/Contents/Helpers/StudioAudioWorker.app"
bash "${ROOT_DIR}/scripts/sign_audio_worker.sh" "${audio_helper}" --timestamp --sign "${SIGN_IDENTITY}"

# Sign main executable & outer .app bundle with entitlements
codesign --force --options runtime --timestamp --entitlements "${ENTITLEMENTS}" \
    --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/AudacityStudio"
codesign --force --options runtime --timestamp --entitlements "${ENTITLEMENTS}" \
    --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"

echo "==> [3/6] Strict codesign verification..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> [4/6] Submitting Audacity Studio.app to Apple Notary Service (${NOTARY_PROFILE})..."
rm -f "${NOTARY_ZIP}"
ditto -c -k --keepParent "${APP_BUNDLE}" "${NOTARY_ZIP}"
xcrun notarytool submit "${NOTARY_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait

echo "==> [5/6] Stapling notarization ticket to Audacity Studio.app..."
xcrun stapler staple "${APP_BUNDLE}"
xcrun stapler validate "${APP_BUNDLE}"
spctl -a -vvv -t exec "${APP_BUNDLE}"
rm -f "${NOTARY_ZIP}"

echo "==> [6/6] Packaging, signing, notarizing & stapling DMG (${DMG_PATH})..."
DMG_STAGE="$(mktemp -d)"
trap 'rm -rf "${DMG_STAGE}"' EXIT
cp -R "${APP_BUNDLE}" "${DMG_STAGE}/"
ln -s /Applications "${DMG_STAGE}/Applications"
rm -f "${DMG_PATH}"
hdiutil create -volname "Audacity Studio ${VERSION}" -srcfolder "${DMG_STAGE}" \
    -ov -format UDZO "${DMG_PATH}"

codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${DMG_PATH}"
xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
xcrun stapler staple "${DMG_PATH}"
xcrun stapler validate "${DMG_PATH}"
spctl -a -vvv -t open --context context:primary-signature "${DMG_PATH}"

# The updater consumes the stapled application, not the installer disk image.
ARCHIVE="${DIST_DIR}/Audacity-Studio-${VERSION}-macos-arm64.tar.gz"
tar -czf "${ARCHIVE}" -C "${DIST_DIR}" "Audacity Studio.app"
node "${ROOT_DIR}/../packaging/sign_update.mjs" --native "${VERSION}" "${ARCHIVE}"

echo "==> DONE! Signed & Notarized Release Artifacts:"
echo "  App: ${APP_BUNDLE}"
echo "  DMG: ${DMG_PATH}"
echo "  Update: ${ARCHIVE}"
echo "  Signature: ${ARCHIVE}.update.json"
