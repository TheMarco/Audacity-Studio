"""Freeze the shared ONNX audio tools as a self-contained background Mac helper."""
import importlib.metadata as packages
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = root / "desktop/stems"
dest = Path(sys.argv[1]).resolve()
if sys.version_info[:2] != (3, 12) or sys.platform != "darwin":
    raise SystemExit("Use the macOS Python 3.12 environment with desktop/stems/requirements.txt.")
if dest.exists():
    raise SystemExit("Stage the audio helper in a new directory.")
name = "StudioAudioWorker"
with tempfile.TemporaryDirectory() as tmp:
    build = Path(tmp)
    subprocess.run([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--windowed", "--onedir",
        "--target-arch", "arm64", "--name", name, "--osx-bundle-identifier",
        "org.audacityteam.audacity-studio.audio-worker",
        "--exclude-module", "onnx", "--exclude-module", "sympy", "--exclude-module", "torch",
        "--exclude-module", "scipy", "--exclude-module", "matplotlib", "--exclude-module", "tkinter",
        "--collect-data", "certifi", "--add-data", str(source / "models.json") + ":.",
        "--distpath", tmp, "--workpath", str(build / "build"), "--specpath", tmp,
        str(source / "studio_audio.py")
    ], check=True)
    app = build / (name + ".app")
    # The Python binding links its own runtime. The separate C SDK dylib
    # collected by the default hook is unused and duplicates 25 MB.
    for library in (app / "Contents/Frameworks/onnxruntime/capi").glob("libonnxruntime.*.dylib"):
        library.unlink()
    info = app / "Contents/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist["LSBackgroundOnly"] = True
    plist["LSMinimumSystemVersion"] = "14.0"
    info.write_bytes(plistlib.dumps(plist))
    notices = app / "Contents/Resources/Notices"
    for dep in ("numpy", "onnxruntime", "cffi", "soundfile", "certifi", "packaging", "pyinstaller"):
        dist = packages.distribution(dep)
        for item in dist.files or []:
            if item.name.lower().startswith(("license", "copying", "notice", "thirdpartynotices")):
                folder = notices / dep / item.parent.name
                folder.mkdir(parents=True, exist_ok=True)
                shutil.copy2(dist.locate_file(item), folder)
    license_file = Path(sys.base_prefix) / "lib/python3.12/LICENSE.txt"
    if license_file.exists():
        shutil.copy2(license_file, notices / "Python.txt")
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    subprocess.run([app / "Contents/MacOS" / name, "--self-test"], check=True, timeout=45)
    shutil.copytree(app, dest, symlinks=True)
    print("Staged", dest)
