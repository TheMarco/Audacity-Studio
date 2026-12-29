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
        extras = params.pop("extra_files", {})
        if isinstance(src, list):
            for i, track in enumerate(src):
                shutil.copy(track, folder / f'track-{i}.wav')
        elif src:
            shutil.copy(src, folder / ("input" + src.suffix))
            params["extension"] = src.suffix[1:]
        for name, path in extras.items():
            shutil.copy(path, folder / name)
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
    high, _ = job("convert", src, format="FLAC", bitDepth=24)
    for folder, depth in [(flac, 16), (high, 24)]:
        # FLAC STREAMINFO stores (bits per sample - 1) immediately before
        # the 36-bit sample count. Verify the actual file sent to Save.
        head = (folder / "output.flac").read_bytes()[:26]
        assert head[:4] == b"fLaC" and head[4] & 0x7f == 0
        assert ((int.from_bytes(head[18:26], "big") >> 36) & 31) + 1 == depth
    # Match file copies, then independently reopen the saved audio. A mix of
    # unmeasurable, quiet and peak-limited inputs must produce distinct results.
    original = src.read_bytes()
    _, baseline = job("measure", flac / "output.flac")
    assert "FLAC" in baseline["format"] and baseline["channels"] == 1
    matched, report = job("match", flac / "output.flac", target=-23, ceiling=-1)
    assert report["written"] and not report["warning"] and abs(report["lufs"] + 23) <= .2
    _, actual = job("measure", matched / "output.wav")
    for key in ("lufs", "truePeak", "stats", "rate", "frames", "channels"):
        assert report[key] == actual[key], key
    assert report["sourceLufs"] == baseline["lufs"]
    assert report["frames"] == rate and report["truePeak"] <= -1 and "24" in report["format"]
    for name, count, warning in [("quiet", rate, "below gate"), ("short", rate//4, "400 ms"),
                                 ("limited", rate, "peak limit")]:
        source = root / f"{name}.wav"
        with wave.open(str(source), "wb") as f:
            f.setparams((2, 2, rate, 0, "NONE", ""))
            f.writeframes(b"".join(struct.pack("<hh", 0 if name == "quiet" else int(350*math.sin(i*.4)),
                                                 -32768 if name == "limited" and i == 13001 else 0) for i in range(count)))
        untouched = source.read_bytes()
        folder, report = job("match", source, target=-16, ceiling=-1)
        assert warning in report["warning"], (name, report["warning"])
        assert (folder / "output.wav").exists() == (name == "limited")
        assert source.read_bytes() == untouched
        if name == "limited":
            assert report["stats"][1]["peakAt"] == 13001 and report["truePeak"] <= -.99
    assert src.read_bytes() == original
    print("PASS Match Loudness, FLAC to verified 24-bit WAV, silence, short input and peak-limited stereo")

    # A point marker after the last sample belongs to the timeline only.
    project, _ = job("save", src, markers=[dict(t0=10, t1=10, title="Post-roll")])
    reopened, state = job("project", project / "output.aup3")
    assert sum(t["kind"] == "wave" for t in state["tracks"]) == 1
    assert any(t.get("labels") for t in state["tracks"])
    assert all(abs(x-6000)<5 for x in tones(reopened))
    inv, _ = job("effect", src, plugin="builtin:Invert")
    assert all(abs(x+6000)<5 for x in tones(inv))
    # The desktop worker passes an empty parameter object as a null pointer.
    # A fresh Tone must still have the same pitch and amplitude throughout.
    generated, _ = job("effect", src, plugin="builtin:Tone")
    fundamental, other = tones(generated)
    assert abs(fundamental - 0.8 * 32768) < 5 and abs(other) < 5
    filtered, _ = job("effect", src, plugin="nyquist:spectral-delete", low=1900, high=2600, t0=.1, t1=.9)
    keep, remove = tones(filtered)
    print("Spectral repair 440/2200 Hz:", keep, remove)
    assert abs(keep-6000)<100 and abs(remove)<600
    multi, _ = job("save", [src, inv / "output.wav"], tracks=[
        dict(name="Original", gain=-120, pan=-.2, mute=True),
        dict(name="Inverted", gain=24, pan=.4, solo=True)])
    folder, reopened = job("project", multi / "output.aup3", separate=True, float32=True)
    left, right = reopened["tracks"]
    assert left["name"] == "Original" and left["mute"] and left["gainDb"] == -120
    assert right["name"] == "Inverted" and right["solo"] and abs(right["pan"]-.4)<.001
    assert abs(right["gainDb"]-24)<.001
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

    # Hand off a chapter session with a muted last line, a locked clip, a
    # live bus and an empty template track. Silence in the master must not
    # replace the audio needed when unmuting in the other editor.
    route = dict(output=1, sends=[], pan=[], trim=[[0,-3],[.5,0]], space=[])
    bus = dict(id=1, name="Voices", output=0, gain=-3, mute=True, solo=False)
    fx = dict(bypass=False, slots=[dict(type="gain", db=-18, q=1, hz=0, bypass=False)])
    spoken = [dict(at=0, frames=24000, label="Opening", color=6, locked=True, group=9, clipRack=fx),
              dict(at=24000, frames=24000, label="Alternate", muted=True, group=9)]
    duck = dict(threshold=-42, reduction=12, attack=.15, hold=.18, release=.4,
                voices=["End"], sourceIndexes=[2], points=[[0,.25],[.25,.25],[.75,1]],
                dips=[dict(start=0,end=.2,enabled=True,shift=0,adjustment=0)])
    edit, _ = job("save", [src, src, src],
                  tracks=[dict(name="Voice", clips=spoken, color=4, route=route, duck=duck, extraTail=2.75),
                          dict(name="Guest slot", empty=True, channels=2, color=2),
                          dict(name="End", clips=[dict(at=0, frames=48000)])],
                  grid=dict(mode="musical", bpm=96, beats=3, unit=4), buses=[bus],
                  markers=[dict(t0=.3,t1=.3,title="Chapter",kind=1,pinned=True),
                           dict(t0=.4,t1=.5,title="Speech",kind=3),
                           dict(t0=.5,t1=.6,title="Note",kind=2,anchorTrack=0)])
    folder, project = job("project", edit / "output.aup3", separate=True, float32=True)
    voice, empty, last = project["tracks"]
    assert empty["empty"] and empty["channels"] == 2 and empty["colorIndex"] == 2
    assert not (folder / "track-1.wav").exists() and (folder / "track-2.wav").is_file()
    assert voice["extraTail"] == 2.75
    assert voice["duck"]["points"] == duck["points"]
    assert voice["duck"]["voiceKeys"] == [last["voiceKey"]]
    assert "sourceIndexes" not in voice["duck"] and "sourceIds" not in voice["duck"]
    assert project["tempo"] == 96 and project["beats"] == 3 and project["unit"] == 4
    assert json.loads(project["buses"]) == [bus] and json.loads(voice["route"]) == route
    assert voice["colorIndex"] == 4 and voice["editableMute"]
    opening, alternate = sorted(voice["clips"], key=lambda c:c["start"])
    assert voice["editableClipRack"] and json.loads(opening["clipRack"]) == fx and "clipRack" not in alternate
    assert opening["name"] == "Opening" and opening["colorIndex"] == 6 and opening["timeLocked"]
    assert alternate["name"] == "Alternate" and alternate["muted"] and alternate["end"] == 1
    assert opening["groupId"] == alternate["groupId"] == 9
    assert [(m["cueKind"],m["cueMode"]) for m in project["markers"]] == [(1,1),(3,0),(2,2)]
    assert project["markers"][2]["cueSource"] == alternate["cueSource"]
    wav = (folder / "track-0.wav").read_bytes()
    data = struct.unpack_from("<48000f", wav, wav.index(b"data")+8)
    assert max(data[32000:34000]) > .25, "Hidden audio was lost"
    assert max(data[1000:3000]) > .25, "Clip effects or ducking printed twice"
    print("PASS Blank lane, linked cuts, clip mute/lock, editable inserts, ducking, bus, meter and typed markers")

    stereo = root / "stereo clipped.wav"
    with wave.open(str(stereo), "wb") as f:
        f.setparams((2, 2, rate, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<hh", 0, -32768 if 10000 <= i < 10006 else 0)
                             for i in range(rate)))
    clip_folder, clip_state = job("clipping", stereo)
    assert clip_state["count"] == 1, clip_state
    assert not (clip_folder / "output.wav").exists(), "clipping returns JSON only"
    region, = clip_state["regions"]
    assert [round(region[t] * rate) for t in ("t0", "t1")] == [10000, 10006], region
    _, clean_state = job("clipping", src)
    assert clean_state["count"] == 0 and clean_state["regions"] == [], clean_state
    print("PASS clipping detects right-channel run, clean audio is empty, no output audio")

    # The first flat peak straddles the engine's 65,536-frame read boundary.
    many = root / "many peaks.wav"
    with wave.open(str(many), "wb") as f:
        f.setparams((1, 2, rate, 0, "NONE", ""))
        f.writeframes(bytes(65534 * 2) + struct.pack("<7h", -32768, -32768, -32768, -32768, 0, 0, 0) * 300)
    _, peaks = job("clipping", many)
    assert peaks["count"] == 300 and len(peaks["regions"]) == 256
    assert round(peaks["regions"][0]["t1"] * rate) == 65538
    print("PASS clipping crosses chunk boundaries and limits navigation without losing the total")

    # Single-click Repair gets only the 256 clean frames on each side, as in engine.js.
    for frames, plugin, args in [
        (513, "builtin:Repair", dict(t0=256 / rate, t1=257 / rate)),
        (rate, "builtin:Click removal", dict(params={"Threshold": 200, "Width": 20}))
    ]:
        glitch = root / "click.wav"
        with wave.open(str(glitch), "wb") as f:
            f.setparams((1, 2, rate, 0, "NONE", ""))
            f.writeframes(b"".join(struct.pack("<h", 30000 if i == frames // 2 else
                round(600 * math.sin(2 * math.pi * 440 * i / rate))) for i in range(frames)))
        fixed_dir, _ = job("effect", glitch, plugin=plugin, **args)
        with wave.open(str(fixed_dir / "output.wav"), "rb") as f:
            assert f.getnframes() == frames
            cleaned = struct.unpack(f"<{frames}h", f.readframes(frames))
            assert max(map(abs, cleaned)) < 1200, plugin
    print("PASS single-sample repair and automatic click removal preserve duration")

    bg_rate_hz, bg_amp = 2200, 800
    noise = root / "noise.wav"
    with wave.open(str(noise), "wb") as f:
        f.setparams((1, 2, rate, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", round(bg_amp * math.sin(
            2 * math.pi * bg_rate_hz * i / rate))) for i in range(rate)))
    noisy = root / "noisy.wav"
    with wave.open(str(noisy), "wb") as f:
        f.setparams((1, 2, rate, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", round(
            6000 * math.sin(2 * math.pi * 440 * i / rate)
            + bg_amp * math.sin(2 * math.pi * bg_rate_hz * i / rate)))
            for i in range(rate)))
    den_folder, _ = job("denoise", noisy, extra_files={"noise.wav": noise},
                        params={"Noise Gain": 12, "Sensitivity": 6,
                                "Frequency Smoothing Bands": 6, "Noise Reduction Choice": 0})
    keep, reduce = tones(den_folder)
    assert keep > 4000 and abs(reduce) < bg_amp * 0.5, (keep, reduce)
    print("PASS denoise attenuates background profile tone, keeps length and voice tone")

    flat = root / "flat.wav"
    flat_top = 10000
    with wave.open(str(flat), "wb") as f:
        f.setparams((1, 2, rate, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", max(-flat_top, min(flat_top, round(
            20000 * math.sin(2 * math.pi * 440 * i / rate))))) for i in range(rate)))
    fix_folder, _ = job("effect", flat, plugin="nyquist:clipfix",
                        params={"THRESHOLD": 95, "GAIN": -9})
    with wave.open(str(fix_folder / "output.wav"), "rb") as f:
        assert (f.getnframes(), f.getnchannels(), f.getframerate()) == (rate, 1, rate)
        fixed = struct.unpack("<%dh" % f.getnframes(), f.readframes(f.getnframes()))
    simple_attenuated = flat_top * 10 ** (-9 / 20)
    assert max(map(abs, fixed)) > simple_attenuated + 500, (
        max(map(abs, fixed)), simple_attenuated)
    print("PASS clipfix rebuilds flattened tone above plain -9dB attenuation, frame count matches")
    print("PASS WAV, FLAC, project reopen, invert, spectral repair and independent float stems")
