#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AU4_ROOT="$(cd "${ROOT_DIR}/.." && pwd)"
ENGINE_SRC="${ROOT_DIR}/engine"
ENGINE_BUILD="${ROOT_DIR}/build-engine"
APP_SRC="${ROOT_DIR}/app"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/Audacity Studio.app"

echo "==> [1/4] Building Headless AU3 Engine (libAudacityEngine.dylib)..."
if [ ! -f "${AU4_ROOT}/muse_deps/buildtools/manifest.cmake" ]; then
    echo "ERROR: Submodules (muse, muse_deps) not initialized. Run: git submodule update --init --depth 1"
    exit 1
fi
if [ ! -f "${ENGINE_BUILD}/build.ninja" ]; then
    CMAKE_EXTRA_ARGS=()
    if [ -n "${EXTDEPS_CACHE:-}" ] && [ -d "${EXTDEPS_CACHE}" ]; then
        CMAKE_EXTRA_ARGS+=("-DEXTDEPS_CACHE=${EXTDEPS_CACHE}")
    elif [ -d "${AU4_ROOT}/offline-deps" ]; then
        CMAKE_EXTRA_ARGS+=("-DEXTDEPS_CACHE=${AU4_ROOT}/offline-deps")
    fi
    cmake -S "${ENGINE_SRC}" -B "${ENGINE_BUILD}" -G Ninja \
        -DCMAKE_BUILD_TYPE=RelWithDebInfo \
        "${CMAKE_EXTRA_ARGS[@]}"
fi
cmake --build "${ENGINE_BUILD}" --target AudacityEngine -j "$(sysctl -n hw.ncpu)"

echo "==> [2/4] Building Native SwiftUI + Metal App (AudacityStudio)..."
(cd "${APP_SRC}" && swift build -c release)
SWIFT_BIN_DIR="$(cd "${APP_SRC}" && swift build -c release --show-bin-path)"

echo "==> [3/4] Packaging Audacity Studio.app..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Frameworks"
mkdir -p "${APP_BUNDLE}/Contents/Resources/share"

cp "${SWIFT_BIN_DIR}/AudacityStudio" "${APP_BUNDLE}/Contents/MacOS/AudacityStudio"

# Copy SwiftPM resource bundle (contains compiled default.metallib) to Contents/Resources ONLY
# (Putting bundles in Contents/MacOS violates Apple codesign / notarization layout rules)
if [ -d "${SWIFT_BIN_DIR}/AudacityStudio_AudacityStudio.bundle" ]; then
    cp -R "${SWIFT_BIN_DIR}/AudacityStudio_AudacityStudio.bundle" "${APP_BUNDLE}/Contents/Resources/"
fi

# Copy AudacityEngine and all runtime dylib dependencies
cp -P "${ENGINE_BUILD}/libAudacityEngine.dylib" "${APP_BUNDLE}/Contents/Frameworks/"
if [ -f "${ENGINE_BUILD}/runtime_libs.txt" ]; then
    while IFS= read -r libpath; do
        [ -n "${libpath}" ] && [ -e "${libpath}" ] && cp -P "${libpath}" "${APP_BUNDLE}/Contents/Frameworks/" || true
    done < "${ENGINE_BUILD}/runtime_libs.txt"
fi

# Copy wxwidgets runtime dylibs too (wx_baseu)
for wxlib in "${ENGINE_BUILD}"/_deps/wxwidgets/lib/libwx_baseu*.dylib; do
    [ -e "${wxlib}" ] && cp -P "${wxlib}" "${APP_BUNDLE}/Contents/Frameworks/" || true
done

# Copy Nyquist runtime & all 28+ official Audacity Nyquist plugins
cp -R "${AU4_ROOT}/share/nyquist-runtime" "${APP_BUNDLE}/Contents/Resources/share/"
cp -R "${AU4_ROOT}/share/nyquist-plug-ins" "${APP_BUNDLE}/Contents/Resources/share/"

# Ensure Frameworks rpath on executable & dylib (remove dev build-engine rpath so bundle is self-contained)
install_name_tool -delete_rpath "${ENGINE_BUILD}" "${APP_BUNDLE}/Contents/MacOS/AudacityStudio" 2>/dev/null || true
install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_BUNDLE}/Contents/MacOS/AudacityStudio" 2>/dev/null || true
install_name_tool -add_rpath "@loader_path" "${APP_BUNDLE}/Contents/Frameworks/libAudacityEngine.dylib" 2>/dev/null || true

# Write macOS Info.plist
cat > "${APP_BUNDLE}/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Audacity Studio</string>
    <key>CFBundleExecutable</key>
    <string>AudacityStudio</string>
    <key>CFBundleIdentifier</key>
    <string>org.audacityteam.audacity-studio</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Audacity Studio</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>4.0.2</string>
    <key>CFBundleVersion</key>
    <string>1</string>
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

echo "==> [4/4] Ad-hoc codesigning Audacity Studio.app..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "==> SUCCESS: ${APP_BUNDLE}"
