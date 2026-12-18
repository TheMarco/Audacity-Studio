#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/Audacity Studio.app"
ENTITLEMENTS="${ROOT_DIR}/scripts/entitlements.plist"
VERSION="4.0.2"

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Marco van Hylckama Vlieg (3ML6V62AF5)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-AC_PASSWORD}"
DMG_PATH="${DIST_DIR}/Audacity-Studio-${VERSION}-macos-arm64.dmg"
NOTARY_ZIP="${DIST_DIR}/Audacity-Studio-${VERSION}-macos-arm64-notary.zip"

if [ ! -d "${APP_BUNDLE}" ]; then
    echo "ERROR: ${APP_BUNDLE} not found. Run build_app.sh first."
    exit 1
fi

echo "==> [1/6] Bundling all non-system Frameworks & Dylibs (standalone, zero Homebrew refs)..."
python3 - "${APP_BUNDLE}" << 'PYEOF'
import os, re, shutil, subprocess, sys
from pathlib import Path

app = Path(sys.argv[1]).resolve()
fw_dir = app / "Contents" / "Frameworks"
macos_dir = app / "Contents" / "MacOS"

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
HOMEBREW_QT_LIB = Path("/opt/homebrew/opt/qtbase/lib")

def run(cmd, check=True):
    return subprocess.run(cmd, check=check, capture_output=True, text=True)

def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    out = run(["file", "-b", str(path)], check=False).stdout
    return "Mach-O" in out

def otool_deps(path: Path):
    out = run(["otool", "-L", str(path)]).stdout
    deps = []
    for line in out.splitlines()[1:]:
        m = re.match(r"^\s+(.+?)\s+\(compatibility version", line)
        if m:
            deps.append(m.group(1))
    return deps

def otool_rpaths(path: Path):
    out = run(["otool", "-l", str(path)]).stdout
    rpaths = []
    lines = out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 4, len(lines))):
                m = re.match(r"^\s+path\s+(.+?)\s+\(offset", lines[j])
                if m:
                    rpaths.append(m.group(1))
    return rpaths

def ensure_writable(p: Path):
    if p.exists() and not p.is_symlink():
        os.chmod(p, os.stat(p).st_mode | 0o200)

def copy_framework(fw_name: str, src_fw: Path) -> Path:
    dst_fw = fw_dir / f"{fw_name}.framework"
    if dst_fw.exists():
        return dst_fw
    src_real = src_fw.resolve()
    dst_ver_a = dst_fw / "Versions" / "A"
    dst_ver_a.mkdir(parents=True, exist_ok=True)
    # Copy main binary
    shutil.copy2(src_real / "Versions" / "A" / fw_name, dst_ver_a / fw_name)
    ensure_writable(dst_ver_a / fw_name)
    # Copy Resources (Info.plist required for strict codesign)
    src_res = src_real / "Versions" / "A" / "Resources"
    if src_res.exists():
        shutil.copytree(src_res, dst_ver_a / "Resources", symlinks=True)
    # Create standard macOS framework symlinks
    os.symlink("A", dst_fw / "Versions" / "Current")
    os.symlink(f"Versions/Current/{fw_name}", dst_fw / fw_name)
    if (dst_ver_a / "Resources").exists():
        os.symlink("Versions/Current/Resources", dst_fw / "Resources")
    # Set clean install id & rpath pointing to Contents/Frameworks
    bin_path = dst_ver_a / fw_name
    run(["install_name_tool", "-id", f"@rpath/{fw_name}.framework/Versions/A/{fw_name}", str(bin_path)])
    existing_rpaths = otool_rpaths(bin_path)
    for rp in existing_rpaths:
        if rp.startswith("/") and not rp.startswith("/usr/lib"):
            run(["install_name_tool", "-delete_rpath", rp, str(bin_path)], check=False)
    for needed in ("@loader_path/../../..", "@loader_path"):
        if needed not in existing_rpaths:
            run(["install_name_tool", "-add_rpath", needed, str(bin_path)], check=False)
    print(f"  + Bundled framework: {fw_name}.framework")
    return dst_fw

def copy_dylib(src_path: Path) -> str:
    base = src_path.name
    dst = fw_dir / base
    if not dst.exists():
        real = src_path.resolve()
        shutil.copy2(real, dst)
        ensure_writable(dst)
        run(["install_name_tool", "-id", f"@rpath/{base}", str(dst)])
        existing_rpaths = otool_rpaths(dst)
        for rp in existing_rpaths:
            if rp.startswith("/") and not rp.startswith("/usr/lib"):
                run(["install_name_tool", "-delete_rpath", rp, str(dst)], check=False)
        if "@loader_path" not in existing_rpaths:
            run(["install_name_tool", "-add_rpath", "@loader_path", str(dst)], check=False)
        print(f"  + Bundled dylib: {base}")
    return f"@rpath/{base}"

def resolve_dep_source(dep: str, referrer: Path):
    if dep.startswith("/"):
        p = Path(dep)
        return p if p.exists() else None
    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        # Check already bundled
        if (fw_dir / rel).exists():
            return None  # already present
        # Check Homebrew qtbase frameworks & homebrew lib
        for base in [HOMEBREW_QT_LIB, Path("/opt/homebrew/lib")]:
            cand = base / rel
            if cand.exists():
                return cand
        # Check referrer's original rpaths
        for rp in otool_rpaths(referrer):
            if rp.startswith("/"):
                cand = Path(rp) / rel
                if cand.exists():
                    return cand
    if dep.startswith("@loader_path/"):
        rel = dep[len("@loader_path/"):]
        cand = referrer.parent / rel
        if cand.exists():
            return None
    return None

# Fixed-point traversal until zero external non-system dependencies remain
processed = set()
while True:
    all_bins = []
    for root in (macos_dir, fw_dir):
        for p in root.rglob("*"):
            if is_macho(p):
                all_bins.append(p)
    pending = [p for p in all_bins if p not in processed]
    if not pending:
        break

    for binary in pending:
        processed.add(binary)
        ensure_writable(binary)
        deps = otool_deps(binary)
        # Strip any leftover absolute /opt/homebrew or /Users rpaths
        for rp in otool_rpaths(binary):
            if rp.startswith("/opt/homebrew") or rp.startswith("/Users/"):
                run(["install_name_tool", "-delete_rpath", rp, str(binary)], check=False)

        for dep in deps:
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            # Framework dependency (either /opt/homebrew/.../Foo.framework/... or @rpath/Foo.framework/...)
            fw_match = re.search(r"([^/]+)\.framework/", dep)
            if fw_match:
                fw_name = fw_match.group(1)
                target_ref = f"@rpath/{fw_name}.framework/Versions/A/{fw_name}"
                if not (fw_dir / f"{fw_name}.framework").exists():
                    # Locate source .framework
                    src_fw = None
                    if dep.startswith("/"):
                        idx = dep.find(f"{fw_name}.framework")
                        src_fw = Path(dep[:idx + len(f"{fw_name}.framework")])
                    else:
                        cand = HOMEBREW_QT_LIB / f"{fw_name}.framework"
                        if cand.exists():
                            src_fw = cand
                    if src_fw and src_fw.exists():
                        copy_framework(fw_name, src_fw)
                        # Newly added framework will be discovered in next outer iteration
                if dep != target_ref:
                    run(["install_name_tool", "-change", dep, target_ref, str(binary)])
                continue

            # Regular dylib dependency
            if dep.startswith("/opt/homebrew/") or dep.startswith("/usr/local/"):
                src = Path(dep)
                if not src.exists():
                    raise RuntimeError(f"Missing dylib dependency: {dep} (referenced by {binary})")
                new_ref = copy_dylib(src)
                run(["install_name_tool", "-change", dep, new_ref, str(binary)])
            elif dep.startswith("@rpath/"):
                rel = dep[len("@rpath/"):]
                if not (fw_dir / rel).exists():
                    src = resolve_dep_source(dep, binary)
                    if src and src.exists():
                        copy_dylib(src)

# Final verification: ensure ZERO /opt/homebrew or /Users references remain anywhere!
leaks = []
for root in (macos_dir, fw_dir):
    for p in root.rglob("*"):
        if is_macho(p):
            for dep in otool_deps(p):
                if dep.startswith("/opt/homebrew") or dep.startswith("/usr/local") or dep.startswith("/Users/"):
                    leaks.append((str(p), dep))
if leaks:
    print("ERROR: Non-system external dependencies still referenced:", file=sys.stderr)
    for b, d in leaks:
        print(f"  {b} -> {d}", file=sys.stderr)
    sys.exit(1)
print("  ✓ Verified ZERO /opt/homebrew, /usr/local, or /Users Mach-O references!")
PYEOF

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

echo "==> DONE! Signed & Notarized Release Artifacts:"
echo "  App: ${APP_BUNDLE}"
echo "  DMG: ${DMG_PATH}"
