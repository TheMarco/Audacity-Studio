"""Run the same worker protocol as the editor with only generated audio."""
import json
import math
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
        if isinstance(src, list):
            for i, track in enumerate(src):
                shutil.copy(track, folder / f'track-{i}.wav')
        elif src:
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
    multi, _ = job("save", [src, inv / "output.wav"], tracks=[
        dict(name="Original", gain=-6, pan=-.2, mute=True),
        dict(name="Inverted", gain=3, pan=.4, solo=True)])
    folder, reopened = job("project", multi / "output.aup3", separate=True, float32=True)
    left, right = reopened["tracks"]
    assert left["name"] == "Original" and left["mute"] and abs(left["gainDb"]+6)<.001
    assert right["name"] == "Inverted" and right["solo"] and abs(right["pan"]-.4)<.001
    for i, sign in enumerate((1,-1)):
        wav = (folder / f'track-{i}.wav').read_bytes()
        assert struct.unpack_from("<H",wav,20)[0] == 3, "Intermediate render must be float"
        pcm = struct.unpack_from("<48000f",wav,wav.index(b"data")+8)
        assert abs(sign*pcm[4]-.209)<.005, pcm[4]
    # Keep adjacent cuts separate and restore silence without rippling the next clip.
    cuts = [dict(at=1200, frames=4800),dict(at=6000, frames=6000),dict(at=24000, frames=24000)]
    edit, _ = job("save", [src], tracks=[dict(name="Edits", clips=cuts)],
                  markers=[dict(t0=.25,t1=.5,title="Verse 1 🎵")])
    folder, state = job("project", edit / "output.aup3", separate=True)
    marker, = state["markers"]
    assert marker["title"] == "Verse 1 🎵" and (marker["t0"], marker["t1"]) == (.25,.5), marker
    assert sorted((round(c["start"]*rate), round(c["end"]*rate)) for c in state["tracks"][0]["clips"]) == [
        (1200,6000), (6000,12000), (24000,48000)], state["tracks"][0]["clips"]
    with wave.open(str(folder / "track-0.wav"), "rb") as f:
        samples = struct.unpack("<48000h", f.readframes(rate))
        assert max(map(abs,samples[13000:23000])) < 5 and max(samples[25000:26000]) > 9000
    print("PASS clip boundaries, gaps and Unicode region marker")
    print("PASS WAV, FLAC, project reopen, invert, spectral repair and independent float stems")
