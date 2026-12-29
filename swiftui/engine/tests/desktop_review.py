"""Exercise the same review worker the Desktop installers ship, with synthetic defects."""
import array
import json
import math
from pathlib import Path
import random
import subprocess
import sys
import tempfile

RATE = 48000
WORKER = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path("swiftui/build-engine/studio-engine").resolve()


def run(channels, query=(), **request):
    with tempfile.TemporaryDirectory() as name:
        root = Path(name)
        src = array.array("f")
        for c in [*channels, query]:
            src.extend(c)
        (root / "input.f32").write_bytes(src.tobytes())
        job = dict(op="review", frames=len(channels[0]), rate=RATE, channels=len(channels),
                   exampleFrames=len(query), **request)
        (root / "request.json").write_text(json.dumps(job))
        p = subprocess.run([WORKER], cwd=root, capture_output=True, timeout=30)
        if p.returncode:
            raise RuntimeError(p.stderr[-500:])
        result = json.loads((root / "response.json").read_text())
        if request["action"] in ("scan", "fit"):
            assert not (root / "output.f32").exists()
        else:
            data = array.array("f")
            data.frombytes((root / "output.f32").read_bytes())
            assert len(data) == len(src)
            result["pcm"] = data
        return result


def detectors():
    n = RATE * 4
    left = array.array("f", [0.]) * n
    right = left[:]
    left[12000] = .8
    left[23998:24000] = array.array("f", [.91, .97])
    left[24052:24054] = array.array("f", [.97, .91])
    left[24000:24052] = array.array("f", [1.] * 52)
    left[48000] = -.88
    rng = random.Random(49)
    for j in range(9600):
        # A low plosive, high-frequency hiss, and quiet band-limited air.
        if j < 4800:
            right[1000+j] = .45*math.sin(2*math.pi*89*j/RATE)
        right[24000+j] = .16*rng.uniform(-1, 1)
    for j in range(48000, 60000):
        right[j] = .60*right[j-1] + .016*rng.uniform(-1, 1)
    for j in range(64000, 64220):
        right[j] = .07*rng.uniform(-1, 1)
    hits = run([left, right], action="scan")["events"]
    kinds = {h["kind"] for h in hits}
    print("Candidates", [(h["kind"], h["channel"], h["first"], h["end"]) for h in hits[:15]])
    assert {"click", "clip", "pop", "ess", "breath", "mouth"} <= kinds
    chosen = [h for h in hits if h["channel"] == 0 and h["first"] < 30000]
    changed = run([left, right], action="repair", edits=chosen, strength=1)
    output = changed["pcm"]
    assert changed["changed"] == 2 and abs(output[12000]) < .001 and output[24010] != 1
    assert output[48000] == left[48000] and output[n:] == right
    # Ignore protects a sound even when a larger accepted event in another
    # category overlaps it. The opposite channel stays independently editable.
    constant = array.array("f", [.25])*4800
    wide = [dict(kind="breath", first=100, end=4600, channel=i) for i in [0,1]]
    guard = [dict(kind="click", first=1200, end=1250, channel=0)]
    safe = run([constant,constant], action="repair", edits=wide, preserve=guard, strength=1)["pcm"]
    assert safe[1200:1250] == constant[1200:1250]
    assert safe[1199] > .249 and safe[1250] > .249 and safe[900] < .025
    assert safe[4800+1200] < .025
    assert output[:12000] == left[:12000] and output[12001:24000] == left[12001:24000]
    for kind in ["ess", "mouth", "pop", "breath"]:
        hit = next(h for h in hits if h["kind"] == kind and h["channel"] == 1)
        edited = run([left, right], action="repair", edits=[hit])["pcm"]
        a, b = hit["first"], hit["end"]
        assert edited[:n] == left and edited[n:n+a] == right[:a] and edited[n+b:] == right[b:]
        assert sum(v*v for v in edited[n+a:n+b]) < sum(v*v for v in right[a:b])


def similar():
    query = array.array("f", [.2*math.sin(.045*i + .000054*i*i) for i in range(4800)])
    ch = array.array("f", [0.]) * (RATE*12)
    rng = random.Random(98)
    for offset, gain in [(2400, 1.), (48000, .5), (502080, -.45)]:
        ch[offset:offset+len(query)] = array.array("f", [x*gain for x in query])
    ch[148000:152800] = array.array("f", [.13*rng.uniform(-1,1) for _ in query])
    hits = run([ch], query, action="scan")["events"]
    times = [h["first"] for h in hits]
    print("Example matches", times)
    assert len(hits) == 3 and all(abs(a-b) <= 240 for a, b in zip(times,[2400,48000,502080]))
    output = run([ch], action="repair", edits=[hits[1]])["pcm"]
    assert output[3000] == ch[3000] and output[503000] == ch[503000]
    assert abs(output[50000]) < abs(ch[50000]) * .2


def mask():
    n = RATE * 2
    # Rising whistle against a second tone throughout the word.
    y = lambda f: math.log(f/20) / math.log(RATE/40)
    signal = array.array("f", [.3*math.sin(2*math.pi*(2100*i+600*i*i/RATE)/RATE)
                               +.2*math.sin(2*math.pi*460*i/RATE) for i in range(n)])
    guide = array.array("f", [.1]*n)
    stroke = dict(dt=1800, dy=.012, points=[[i,y(2100+1200*i/RATE)] for i in range(24000,72001,600)])
    a, b = 32000, 63000
    def energy(c):
        return math.sqrt(sum(v*v for v in c[a:b])/(b-a))
    for op in ["reduce","interpolate","solo"]:
        out = run([signal,guide],action="spectral",strokes=[stroke],
                  operation=op,feather=.45,gain=-36,channel=0)["pcm"]
        residual = [out[i]-(.3*math.sin(2*math.pi*(2100*i+600*i*i/RATE)/RATE) if op=="solo" else
                            .2*math.sin(2*math.pi*460*i/RATE)) for i in range(n)]
        print(op, "rms error", energy(residual))
        assert energy(residual) < .02
        if op=="solo":
            assert not any(out[:20000]) and not any(out[75000:])
        else:
            assert out[:20000] == signal[:20000] and out[75000:n] == signal[75000:] and out[n:] == guide
    # Two disjoint strokes must not alter the gap between them, even if
    # they are closer together than the FFT window. A fine dot should work
    # between normal analysis columns when zoomed in.
    dots = [dict(dt=410,dy=.036,points=[[t,y(2100+1200*t/RATE)]]) for t in (24576,25600)]
    out = run([signal],action="spectral",strokes=dots,operation="reduce",gain=-24)["pcm"]
    assert out[24986:25190] == signal[24986:25190], "Unpainted gap was changed"
    assert out[24200:24800] != signal[24200:24800]
    tiny = dict(dt=60,dy=.04,points=[[24832,y(2720)]])
    out = run([signal],action="spectral",strokes=[tiny],operation="reduce",gain=-24)["pcm"]
    assert out[24772:24892] != signal[24772:24892]
    for data,gain in [(array.array("f",[0.])*n,-18),(signal,0)]:
        same = run([data],action="spectral",strokes=[tiny],operation="reduce",gain=gain)
        assert same["changed"] == 0 and same["pcm"] == data
    assert out[:24772] == signal[:24772] and out[24892:] == signal[24892:]
    try:
        run([signal], action="spectral",strokes=[stroke,{**stroke,"dy":.06,"dt":6000,"erase":True}],operation="reduce")
        raise AssertionError("erased mask passed")
    except RuntimeError as e:
        assert "painted" in str(e)


def joins():
    samples = array.array("f", [0.] * (RATE*10))
    rng = random.Random(36)
    burst = array.array("f", [.1*rng.uniform(-1,1) for _ in range(1200)])
    for pos in range(0,len(samples), RATE//2):
        samples[pos:pos+len(burst)] = burst
    for duration in [6., 6.173, 12.]:
        result = run([samples],action="fit",target=duration,bpm=120,intro=.5,outro=1)
        assert result["inTime"] == (duration != 6.173)
        assert len(result["joins"])>1
        for j in result["joins"]:
            a = j["seam"]
            assert a % .5 == 0 and min(a,a+10-duration)>.5 and min(10,duration)-a>1
        if result["inTime"]:
            assert result["joins"][0]["score"]>.95
    print("Fit to duration, exact and fractional targets passed")


if __name__ == "__main__":
    detectors()
    similar()
    mask()
    joins()
