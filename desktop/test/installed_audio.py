"""Run the packaged audio tools with an isolated cache and synthetic test signals."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import numpy as np

exe = Path(sys.argv[1]).resolve()
preload = os.environ.get("STUDIO_TEST_AUDIO_MODELS")
with tempfile.TemporaryDirectory() as tmp:
    parent = Path(tmp)
    cache = parent / "models"
    cache.mkdir()
    if preload:
        for name in ("nmp.onnx", "voice.onnx"):
            shutil.copy2(Path(preload) / name, cache / name)

    def run(spec, inputs=(), *, bad=False):
        with tempfile.TemporaryDirectory(dir=tmp) as folder:
            job = Path(folder)
            for i, audio in enumerate(inputs):
                filename = "mix.f32" if not i else f"mix-{i}.f32"
                (audio if spec.get("planar") else audio.T).astype("<f4").tofile(job / filename)
            (job / "lab.json").write_text(json.dumps(spec), encoding="utf-8")
            result = subprocess.run([str(exe), "--audio-tools"], cwd=job, capture_output=True,
                                    timeout=90, env=dict(os.environ, STUDIO_STEM_CACHE=str(cache)))
            error = (job / "failure").read_text(encoding="utf-8") if (job / "failure").exists() else ""
            if bad:
                assert result.returncode and "Repair" in error, (error, result.stderr[-700:])
                return
            assert result.returncode == 0, (error, result.stderr[-700:])
            report = json.loads((job / "result.json").read_text(encoding="utf-8"))
            outputs = []
            for path in sorted(job.glob("part-*.f32")):
                data = np.fromfile(path, "<f4")
                data = data.reshape(2, -1) if spec.get("planar") else data.reshape(-1, 2).T
                assert data.shape == inputs[0].shape and np.isfinite(data).all()
                outputs.append(data)
            return report, outputs

    # A partial edit may exceed full scale, but must not turn down the rest
    # of either channel. The clipped peak crosses the worker's 12 s seam.
    join = 12 * 48000
    signal = np.full((2, join + 256), .125, dtype="f")
    signal[0, join-6:join+6] = [.2, .5, .7, .92, .97, .97, .97, .97, .92, .7, .5, .2]
    repair = dict(tool="repair", frames=signal.shape[1], channels=[2], rate=48000, fadeIn=True, fadeOut=True)
    report, (rebuilt,) = run(repair, [signal])
    assert report["repaired"] == 1 and report["peakDBFS"] > 0 and rebuilt[0, join] > 1
    intact = signal < .95
    np.testing.assert_array_equal(rebuilt[intact], signal[intact])
    print("Peak repair kept the untouched samples and preserved floating-point headroom.")

    run({"action": "install", "model": "timing"})
    run({"action": "verify", "model": "timing"})
    rate = 48000
    n = 3*rate
    positions = np.arange(rate//2, n, rate//2)
    click = np.zeros((2, n), "f")
    click[0, positions] = .85
    click[1] = -click[0]
    late = np.roll(click, 1300, axis=1)
    base = dict(tool="timing", frames=n, rate=rate, channels=[2, 2], amount=1, bpm=120)
    for planar in [False, True]:
        settings = dict(base, planar=planar)
        inputs = [late, late*.5]
        if planar:
            inputs.append(click)
            settings.update(anchor="reference", channels=[2, 2, 2])
        report, parts = run(settings, inputs)
        assert report["changed"] and report["moved"] == len(positions), report
        assert len(parts) == 2
        np.testing.assert_array_equal(parts[0], click)
        np.testing.assert_array_equal(parts[1], click*.5)
    print("Linked and reference timing edits matched the expected sample positions in both layouts.")

    scratch = cache / "nmp.onnx"
    scratch.write_bytes(bytes(scratch.stat().st_size))
    run({"action": "verify", "model": "timing"}, bad=True)
    run({"action": "remove", "model": "timing"})
    assert not scratch.exists()

    rng = np.random.default_rng(19)
    noise = np.repeat(rng.uniform(-.08, .08, (1, 44101)).astype("f"), 2, axis=0)
    spec = dict(tool="speech", frames=noise.shape[1], channels=[1], rate=44100, amount=.9)
    report, (clean,) = run(spec, [noise])
    assert report["changed"] and np.std(clean) < .55 * np.std(noise)
    np.testing.assert_array_equal(clean[1], clean[0])
    run({"action": "verify", "model": "speech"})
    print("Speech cleanup preserved 44,101 samples with matching mono channels.")
