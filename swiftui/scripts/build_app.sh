#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AU4_ROOT="$(cd "${ROOT_DIR}/.." && pwd)"
ENGINE_SRC="${ROOT_DIR}/engine"
ENGINE_BUILD="${STUDIO_ENGINE_BUILD_DIR:-${ROOT_DIR}/build-engine}"
APP_SRC="${ROOT_DIR}/app"
DIST_DIR="${STUDIO_DIST_DIR:-${ROOT_DIR}/dist}"
APP_NAME="Audacity Studio"
BUNDLE_ID="org.audacityteam.audacity-studio"
if [[ "${STUDIO_UI_PREVIEW:-0}" == "1" ]]; then
    APP_NAME="Audacity Studio UI Preview"
    BUNDLE_ID="${BUNDLE_ID}.ui-preview"
fi
FINAL_BUNDLE="${DIST_DIR}/${APP_NAME}.app"

echo "==> [1/4] Building Headless AU3 Engine (libAudacityEngine.dylib)..."
if [ ! -f "${AU4_ROOT}/muse_deps/buildtools/manifest.cmake" ]; then
    echo "ERROR: Submodules (muse, muse_deps) not initialized. Run: git submodule update --init --depth 1"
    exit 1
fi
if [ ! -f "${ENGINE_BUILD}/build.ninja" ]; then
    CMAKE_EXTRA_ARGS=()
    if [ -n "${STUDIO_QT_PREFIX:-}" ]; then
        CMAKE_EXTRA_ARGS+=("-DCMAKE_PREFIX_PATH=${STUDIO_QT_PREFIX}")
    fi
    if [ -n "${EXTDEPS_CACHE:-}" ] && [ -d "${EXTDEPS_CACHE}" ]; then
        CMAKE_EXTRA_ARGS+=("-DEXTDEPS_CACHE=${EXTDEPS_CACHE}")
    elif [ -d "${AU4_ROOT}/offline-deps" ]; then
        CMAKE_EXTRA_ARGS+=("-DEXTDEPS_CACHE=${AU4_ROOT}/offline-deps")
    fi
    cmake -S "${ENGINE_SRC}" -B "${ENGINE_BUILD}" -G Ninja \
        -DCMAKE_BUILD_TYPE=RelWithDebInfo \
        ${CMAKE_EXTRA_ARGS[@]+"${CMAKE_EXTRA_ARGS[@]}"}
fi
cmake --build "${ENGINE_BUILD}" --target AudacityEngine -j "$(sysctl -n hw.ncpu)"

echo "==> [2/4] Building Native SwiftUI + Metal App (AudacityStudio)..."
export STUDIO_ENGINE_BUILD_DIR="$(cd "${ENGINE_BUILD}" && pwd)"
(cd "${APP_SRC}" && swift build -c release)
SWIFT_BIN_DIR="$(cd "${APP_SRC}" && swift build -c release --show-bin-path)"

echo "==> [3/4] Packaging Audacity Studio.app..."
mkdir -p "${DIST_DIR}"
STAGE="$(mktemp -d "${DIST_DIR}/.studio-build.XXXXXX")"
APP_BUNDLE="${STAGE}/Audacity Studio.app"
cleanup_stage() {
    if [[ -e "${STAGE}/previous.app" && ! -e "${FINAL_BUNDLE}" ]]; then
        mv "${STAGE}/previous.app" "${FINAL_BUNDLE}" || return
    fi
    rm -rf "${STAGE}"
}
trap cleanup_stage EXIT
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Frameworks"
mkdir -p "${APP_BUNDLE}/Contents/Resources/share"

cp "${SWIFT_BIN_DIR}/AudacityStudio" "${APP_BUNDLE}/Contents/MacOS/AudacityStudio"
mkdir -p "${APP_BUNDLE}/Contents/Helpers"
cp "${SWIFT_BIN_DIR}/StudioStemWorker" "${APP_BUNDLE}/Contents/Helpers/StudioStemWorker"
if [[ -z "${STUDIO_AUDIO_PYTHON:-}" ]]; then
    ENV_DIR="${ENGINE_BUILD}/studio-audio-env"
    if command -v uv >/dev/null; then
        [ -x "${ENV_DIR}/bin/python" ] || uv venv --python 3.12 "${ENV_DIR}"
        uv pip install --python "${ENV_DIR}/bin/python" -r "${AU4_ROOT}/desktop/stems/requirements.txt"
    else
        [ -x "${ENV_DIR}/bin/python" ] || python3.12 -m venv "${ENV_DIR}"
        "${ENV_DIR}/bin/python" -m pip install -r "${AU4_ROOT}/desktop/stems/requirements.txt"
    fi
    STUDIO_AUDIO_PYTHON="${ENV_DIR}/bin/python"
fi
"${STUDIO_AUDIO_PYTHON}" "${ROOT_DIR}/scripts/build_audio_worker.py" \
    "${APP_BUNDLE}/Contents/Helpers/StudioAudioWorker.app"
cp "${AU4_ROOT}/desktop/stems/models.json" "${APP_BUNDLE}/Contents/Resources/StudioModels.json"
cp "${AU4_ROOT}/website/assets/restore/comfyui-volume-test.json" \
   "${AU4_ROOT}/website/assets/restore/comfyui-split-channels.json" "${APP_BUNDLE}/Contents/Resources/"
cp "${AU4_ROOT}/desktop/src-tauri/update-key.pub" "${APP_BUNDLE}/Contents/Resources/"
cp "${AU4_ROOT}/LICENSE.txt" "${APP_BUNDLE}/Contents/Resources/"
cp "${APP_SRC}/.build/checkouts/demucs-swift/LICENSE" "${APP_BUNDLE}/Contents/Resources/Demucs-LICENSE.txt"
cp "${ROOT_DIR}/artwork/Studio-Pulse.icns" "${APP_BUNDLE}/Contents/Resources/"

# Copy SwiftPM resource bundle (contains compiled default.metallib) to Contents/Resources ONLY
# (Putting bundles in Contents/MacOS violates Apple codesign / notarization layout rules)
cp -R "${SWIFT_BIN_DIR}/AudacityStudio_AudacityStudio.bundle" "${APP_BUNDLE}/Contents/Resources/"

# Copy AudacityEngine and all runtime dylib dependencies
cp -P "${ENGINE_BUILD}/libAudacityEngine.dylib" "${APP_BUNDLE}/Contents/Frameworks/"
if [ -f "${ENGINE_BUILD}/runtime_libs.txt" ]; then
    while IFS= read -r libpath; do
        [ -n "${libpath}" ] || continue
        cp -P "${libpath}" "${APP_BUNDLE}/Contents/Frameworks/"
    done < "${ENGINE_BUILD}/runtime_libs.txt"
fi

# Copy wxwidgets runtime dylibs too (wx_baseu)
for wxlib in "${ENGINE_BUILD}"/_deps/wxwidgets/lib/libwx_baseu*.dylib; do
    [ -e "${wxlib}" ] || continue
    cp -P "${wxlib}" "${APP_BUNDLE}/Contents/Frameworks/"
done

# Copy Nyquist runtime & all 28+ official Audacity Nyquist plugins
cp -R "${AU4_ROOT}/share/nyquist-runtime" "${APP_BUNDLE}/Contents/Resources/share/"
cp -R "${AU4_ROOT}/share/nyquist-plug-ins" "${APP_BUNDLE}/Contents/Resources/share/"

# A local build also needs Qt and its transitive dependencies on other Macs.
python3 "${ROOT_DIR}/scripts/bundle_runtime.py" "${APP_BUNDLE}"

# Write macOS Info.plist
cat > "${APP_BUNDLE}/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>AudacityStudio</string>
    <key>CFBundleIconFile</key>
    <string>Studio-Pulse.icns</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>4.0.11</string>
    <key>CFBundleVersion</key>
    <string>10</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Audacity Studio needs microphone access to record and monitor audio tracks.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
</dict>
</plist>
EOF

echo "==> [4/4] Signing ${APP_NAME}.app..."
codesign --force --deep --sign - "${APP_BUNDLE}"
# Use the same development signing identity between local previews. The adhoc
# requirement changes with every executable, so Keychain sees a different app.
if [[ "${STUDIO_UI_PREVIEW:-0}" == "1" && -n "${STUDIO_PREVIEW_SIGN_IDENTITY:-}" ]]; then
    codesign --force --timestamp=none --sign "${STUDIO_PREVIEW_SIGN_IDENTITY}" "${APP_BUNDLE}"
fi
codesign --verify --deep --strict "${APP_BUNDLE}"

if [[ -e "${FINAL_BUNDLE}" ]]; then
    mv "${FINAL_BUNDLE}" "${STAGE}/previous.app"
fi
mv "${APP_BUNDLE}" "${FINAL_BUNDLE}"
echo "==> SUCCESS: ${FINAL_BUNDLE}"
