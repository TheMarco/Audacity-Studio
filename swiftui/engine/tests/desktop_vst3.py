"""Verify that a controller edit reaches the VST3 processor in a separate worker."""
import json
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

runtime, fixture = (Path(p).resolve() for p in sys.argv[1:])
with tempfile.TemporaryDirectory(prefix="Studio VST3 ") as tmp:
    # Only this private worker copy sees the SDK sample.
    root = Path(tmp)
    app = root / "worker"
    shutil.copytree(runtime, app, symlinks=True)
    worker = app / ("studio-engine.exe" if sys.platform == "win32" else "studio-engine")
    plugins = app / ("vst3" if sys.platform.startswith("linux") else "VST3")
    plugins.mkdir()
    if sys.platform != "win32":
        external = root / "External"
        external.mkdir()
        (plugins / "Linked").symlink_to(external, target_is_directory=True)
        for name in ("Return A", "Return B"):
            (external / name).symlink_to(plugins, target_is_directory=True)
    if sys.platform.startswith("linux"):
        # The Linux VST3 loader uses uname's machine name for this directory.
        library = external / "ADelay.vst3" / "Contents" / (platform.machine() + "-linux")
        library.mkdir(parents=True)
        shutil.copy2(fixture / "ADelay.so", library)
    elif sys.platform == "darwin":
        shutil.copytree(fixture / "ADelay.vst3", external / "ADelay.vst3")
    else:
        shutil.copy2(fixture / "ADelay.vst3", plugins)

    def job(op, **args):
        folder = root / op
        folder.mkdir(exist_ok=True)
        (folder / "request.json").write_text(json.dumps(dict(op=op, **args)))
        subprocess.run([worker], cwd=folder, check=True, timeout=60)
        return json.loads((folder / "response.json").read_bytes())

    effect = next((e for e in job("effects") if e["family"] == "VST3" and e["name"] == "ADelay"), None)
    assert effect and effect["effectType"] == 2, "Test VST3 was not discovered"
    plugin = effect["id"]
    controls = job("parameters", plugin=plugin)["params"]
    key = next(p["key"] for p in controls if p["label"] == "Delay")
    folder = root / "effect"
    folder.mkdir()
    with wave.open(str(folder / "input.wav"), "wb") as f:
        f.setparams((2, 2, 48000, 0, "NONE", ""))
        pcm = bytearray(48000 * 4)
        struct.pack_into("<h", pcm, 500 * 4, 24000)
        struct.pack_into("<h", pcm, 1000 * 4 + 2, -12000)
        f.writeframes(pcm)
    job("effect", plugin=plugin, params={key: 0.25})
    with wave.open(str(folder / "output.wav"), "rb") as f:
        assert (f.getnframes(), f.getnchannels(), f.getsampwidth(), f.getframerate()) == (48000, 2, 2, 48000)
        samples = list(struct.iter_unpack("<hh", f.readframes(48000)))
    for channel, start, level in [(0, 500, 24000), (1, 1000, -12000)]:
        peaks = [(i, pair[channel]) for i, pair in enumerate(samples) if abs(pair[channel]) > 100]
        assert len(peaks) == 1 and peaks[0][0] == start + 12000 and abs(peaks[0][1]-level) < 8, peaks[:8]
    print("VST3 ADelay rendered both impulses at exactly 250 ms")
