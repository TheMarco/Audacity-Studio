"""Stage a self-contained CPython 3.12 x64 worker alongside studio-engine."""
from importlib import metadata
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
windows = sys.platform == "win32"
runtime = "onnxruntime-directml" if windows else "onnxruntime"
destination = root / "src-tauri/studio-runtime/stems"
if sys.version_info[:2] != (3, 12):
    raise SystemExit("Use Python 3.12 for compatibility with the optional CUDA runtime.")

with tempfile.TemporaryDirectory() as work:
    subprocess.run([
        sys.executable, "-m", "PyInstaller", "--name", "studio-stems", "--onedir",
        "--exclude-module", "onnxruntime", "--exclude-module", "sympy",
        "--exclude-module", "torch", "--exclude-module", "scipy",
        "--collect-data", "certifi", "--hidden-import", "platform",
        "--add-data", str(root / "stems/models.json") + ":.",
        "--hidden-import", "importlib.metadata", "--hidden-import", "packaging.version",
        "--hidden-import", "logging", "--hidden-import", "warnings",
        "--distpath", work, "--workpath", str(Path(work) / "build"),
        "--specpath", work, str(root / "stems/worker.py"),
    ], check=True)
    dist = Path(work) / "studio-stems"
    # Keep ORT separate from PyInstaller's module archive. CUDA users load
    # an alternative wheel before the first import, never two DLL sets.
    package = dist / "_internal/ort/onnxruntime"
    source = Path(metadata.distribution(runtime).locate_file("onnxruntime"))
    shutil.copytree(source / "capi", package / "capi", ignore=shutil.ignore_patterns("__pycache__"))
    for file in source.iterdir():
        if file.is_file():
            shutil.copy2(file, package)
    for dep in ("numpy", "onnx", "protobuf", "certifi", "packaging", "ml_dtypes", "soundfile", "cffi"):
        try:
            info = metadata.distribution(dep)
        except metadata.PackageNotFoundError:
            continue
        for item in info.files or ():
            if item.name.lower().startswith(("license", "copying", "notice")):
                folder = dist / "_internal/notices" / dep / item.parent.name
                folder.mkdir(parents=True, exist_ok=True)
                shutil.copy2(info.locate_file(item), folder)
    exe = "studio-stems.exe" if windows else "studio-stems"
    subprocess.run([str(dist / exe), "--self-test"], check=True)
    if destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(dist, destination)
    print("Staged", destination)
