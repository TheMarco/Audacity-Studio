"""Run the same worker protocol as the editor with only generated audio."""
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import wave

worker = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="Studio audio ") as tmp:
    root = Path(tmp)

    def job(op, src=None, **params):
        folder = root / str(len(list(root.iterdir())))
        folder.mkdir()
        if src:
            shutil.copy(src, folder / ("input" + src.suffix))
            params["extension"] = src.suffix[1:]
        (folder / "request.json").write_text(json.dumps({"op": op, **params}))
        subprocess.run([worker], cwd=folder, check=True, timeout=90)
        return folder, json.loads((folder / "response.json").read_bytes())

    src = root / "two tones.wav"
    rate = 48000
    with wave.open(str(src), "wb") as f:
        f.setparams((1, 2, rate, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", round(6000 * sum(
            math.sin(2 * math.pi * hz * i / rate) for hz in (440, 2200)))) for i in range(rate)))
    def tones(folder):
        with wave.open(str(folder / "output.wav"), "rb") as f:
            assert (f.getnframes(), f.getnchannels(), f.getframerate()) == (rate, 1, rate)
            assert f.getsampwidth() == 2
            samples = struct.unpack("<48000h", f.readframes(rate))
        def power(hz):
            return sum(samples[i] * math.sin(2 * math.pi * hz*i/rate) for i in range(12000,36000))/12000
        return power(440), power(2200)

    flac, _ = job("convert", src, format="FLAC")
    decoded, _ = job("convert", flac / "output.flac")
    assert all(abs(x-6000) < 5 for x in tones(decoded))
    project, _ = job("save", src)
    reopened, state = job("project", project / "output.aup3")
    assert len(state["tracks"]) == 1 and all(abs(x-6000)<5 for x in tones(reopened))
    inv, _ = job("effect", src, plugin="builtin:Invert")
    assert all(abs(x+6000)<5 for x in tones(inv))
    filtered, _ = job("effect", src, plugin="nyquist:spectral-delete", low=1900, high=2600, t0=.1, t1=.9)
    keep, remove = tones(filtered)
    print("Spectral repair 440/2200 Hz:", keep, remove)
    assert abs(keep-6000)<100 and abs(remove)<600
    print("PASS WAV, FLAC, project reopen, invert and spectral repair")
