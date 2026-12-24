"""Exercise the installed worker with the repository's existing stereo fixture."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave
import numpy as np

worker = Path(sys.argv[1]).resolve()
subprocess.run([str(worker), "--self-test"], check=True, timeout=60)
fixture = Path(__file__).resolve().parents[2] / "au3/tests/samples/FifeAndDrumsStereo.wav"
with wave.open(str(fixture), "rb") as wav:
    assert wav.getnchannels() == 2 and wav.getsampwidth() == 2
    rate = wav.getframerate()
    wav.setpos(13 * rate)
    source = np.frombuffer(wav.readframes(4 * rate), "<i2").reshape(-1, 2) / 32768.
    positions = np.arange(4 * 48000) * rate / 48000
    audio = np.stack([np.interp(positions, np.arange(len(source)), ch) for ch in source.T], 1).astype("<f4")

with tempfile.TemporaryDirectory() as tmp:
    job = Path(tmp)
    audio.tofile(job / "mix.f32")
    cache = os.environ.get("STUDIO_TEST_STEM_MODELS", str(job / "models"))
    subprocess.run([str(worker), "drums", "cpu", str(len(audio))], cwd=job, timeout=210,
                   env={**os.environ, "STUDIO_STEM_CACHE": cache}, check=True)
    parts = [np.fromfile(job / f"part-{i}.f32", "<f4").reshape(audio.shape) for i in range(2)]
    assert all(np.isfinite(p).all() and np.max(abs(p)) > 1e-4 for p in parts)
    np.testing.assert_allclose(parts[0] + parts[1], audio, atol=1e-6)
    progress = json.loads((job / "progress.json").read_text(encoding="utf-8"))
    assert progress["backend"] == "CPU" and progress["fraction"] == 1
    print("Installed Demucs split and recombined", len(audio), "stereo frames")
