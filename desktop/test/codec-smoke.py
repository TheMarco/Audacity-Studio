"""Exercise the lossy export options on the actual packaged worker."""
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import wave

worker = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="Studio codecs ") as directory:
    folder = Path(directory)
    source = folder / "input.wav"
    with wave.open(str(source), "wb") as stream:
        stream.setparams((2, 2, 48000, 0, "NONE", ""))
        stream.writeframes(b"".join(struct.pack("<hh",
            round(12000 * math.sin(2 * math.pi * 440 * i / 48000)),
            round(6000 * math.sin(2 * math.pi * 760 * i / 48000)))
            for i in range(48000)))
    for codec in ("mp3", "ogg"):
        spec = {"op": "convert", "format": codec.upper()}
        (folder / "request.json").write_text(json.dumps(spec))
        subprocess.run([worker], cwd=folder, timeout=45, check=True)
        encoded = (folder / f"output.{codec}").read_bytes()
        assert len(encoded) > 512
        # These are also the signatures used by Studio's native Save dialog.
        if codec == "mp3":
            assert encoded.startswith((b"ID3", b"\xff\xfb", b"\xff\xfa")), encoded[:8]
        else:
            assert encoded.startswith(b"OggS"), encoded[:8]
        (folder / f"input.{codec}").write_bytes(encoded)
        (folder / "request.json").write_text(json.dumps({"op": "convert", "extension": codec}))
        subprocess.run([worker], cwd=folder, timeout=45, check=True)
        with wave.open(str(folder / "output.wav"), "rb") as stream:
            assert stream.getnchannels() == 2 and stream.getframerate() == 48000
            assert 46000 <= stream.getnframes() <= 52000, stream.getnframes()
            stream.setpos(12000)
            pcm = struct.unpack("<48000h", stream.readframes(24000))
            left, right = (max(pcm[i::2]) for i in range(2))
            assert 10000 < left < 14000 and 4800 < right < 7200, (left, right)
        (folder / "output.wav").unlink()
        print("Stereo encode and decode passed", codec)

    # The timeline stretch control uses this exact Audacity effect and key.
    spec = {"op":"effect", "plugin":"builtin:Change Tempo", "params":{"Percentage":25,"SBSMS":False}}
    (folder / "request.json").write_text(json.dumps(spec))
    subprocess.run([worker], cwd=folder, timeout=45, check=True)
    with wave.open(str(folder / "output.wav"), "rb") as stream:
        n = stream.getnframes()
        assert abs(n-38400)<1200 and stream.getnchannels()==2
        pcm = struct.unpack(f"<{2*n}h",stream.readframes(n))
        for i,expected in enumerate([440,760]):
            samples=pcm[i::2]
            frequency=sum(a<=0<b for a,b in zip(samples,samples[1:]))*48000/n
            assert abs(frequency-expected)<8,(expected,frequency)
    print("Pitch-preserving timeline stretch passed")
