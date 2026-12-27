"""Shared, single-job local audio worker. No user audio is sent to model hosts."""
import json
import math
import os
from pathlib import Path
import shutil
import sys
import time

os.environ["OPENBLAS_NUM_THREADS"] = "1"
os.environ["OMP_NUM_THREADS"] = "1"
os.environ["VECLIB_MAXIMUM_THREADS"] = "2"

import numpy as np

import comfy_audio
from enhance import enhance
from peak_repair import CONTEXT, MAX_PLATEAU, repair
from signal_tools import chunked
from studio_models import MODELS, model, report
from timing import detect, tempo_guess, timing_map, warp

TOOLS = ("speech", "isolate", "clarity", "timing", "repair", "workflow")


def number(settings, key, default, low, high):
    n = settings.get(key, default)
    if type(n) not in (int, float) or not math.isfinite(n) or not low <= n <= high:
        raise ValueError(f"Invalid {key}. Choose a value between {low} and {high}.")
    return n


def session(ort, file, key):
    opts = ort.SessionOptions()
    opts.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
    opts.intra_op_num_threads = 1
    if key == "isolate":
        # On larger Apple Silicon Macs five threads speed up the matrix
        # multiplies without changing the model or increasing the window.
        cores = os.cpu_count() or 2
        large_mac = sys.platform == "darwin" and os.uname().machine == "arm64" and cores >= 10
        opts.intra_op_num_threads = 5 if large_mac else min(3, max(1, cores // 2))
    opts.inter_op_num_threads = 1
    opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
    # Tiny streaming frames are faster on a single CPU core. Keep peak memory
    # predictable for the heavier attention layers as well.
    opts.enable_cpu_mem_arena = key != "isolate"
    return ort.InferenceSession(str(file), opts, providers=["CPUExecutionProvider"])


def progress(stage):
    previous = 0.

    def send(value):
        nonlocal previous
        now = time.monotonic()
        if now - previous > .12 or value >= 1:
            report(stage, float(min(1, value)), "CPU")
            previous = now
    return send


def buffers(frames, count, planar, output):
    result = []
    for i in range(count):
        name = f"part-{i}" if output else ("mix" if i == 0 else f"mix-{i}")
        path = Path(name + ".f32")
        if not output and path.stat().st_size != 8 * frames:
            raise ValueError("Incomplete audio. Select a complete region and try again.")
        shape = (2, frames) if planar else (frames, 2)
        data = np.memmap(path, mode="w+" if output else "r", dtype="<f4", shape=shape)
        result.append(data if planar else data.T)
    return result


def quantize(req, inputs, outputs, rate, net, summary):
    length = inputs[0].shape[1]
    settings = dict(start=number(req, "start", 0, -86400, 86400*30),
                    amount=number(req, "amount", .75, 0, 1),
                    window=number(req, "window", 70, 1, 200),
                    swing=number(req, "swing", 50, 50, 75),
                    division=number(req, "division", 8, 4, 32),
                    bpm=number(req, "bpm", 120, 20, 400),
                    anchor=req.get("anchor", "project"))
    sensitivity = number(req, "sensitivity", .5, 0, 1)
    hits = detect(inputs[0], rate, net, sensitivity, progress("Finding notes and attacks"))
    if not hits:
        raise ValueError("No clear attacks found. Select a longer passage or increase sensitivity.")
    guess = tempo_guess(hits, rate, settings["bpm"])
    if req.get("autoTempo") and settings["anchor"] != "reference":
        if guess is None:
            raise ValueError("Too few attacks to estimate tempo. Enter the BPM or select a longer passage.")
        settings["bpm"] = guess
    reference = None
    if settings["anchor"] == "reference":
        reference = detect(inputs[-1], rate, net, sensitivity, progress("Listening to the reference track"))
        if not reference:
            raise ValueError("No clear hits on the reference track. Try another reference.")
        inputs = inputs[:-1]
    points = timing_map(hits, length, rate, settings, reference)
    changes = [(int(a), int(b)) for a, b in points if a != b]
    summary.update(attacks=len(hits), notes=sum(h.tonal for h in hits), moved=len(changes),
                   tempo=guess, bpm=settings["bpm"] if reference is None else None,
                   maxShift=max((round(abs(a-b) * 1000 / rate, 1) for a, b in changes), default=0),
                   markers=changes[::max(1, math.ceil(len(changes)/400))])
    warp(inputs, outputs, points, rate, progress("Aligning attacks"))


def fix_peaks(pcm, out, rate, req, summary):
    threshold = number(req, "threshold", .95, .1, 1)
    amount = number(req, "amount", 1, 0, 1)
    update = progress("Learning from intact peaks")
    found = learned = 0
    frames = pcm.shape[1]
    span = rate * 12
    # Copy each sample once before any predictor writes it. Only the window
    # containing a peak's first sample gets to replace that entire peak.
    copied = 0
    for start in range(0, frames, span):
        stop = min(start + span, frames)
        a, b = max(start - CONTEXT, 0), min(stop + MAX_PLATEAU + CONTEXT, frames)
        out[:, copied:b] = pcm[:, copied:b]
        copied = b
        for ch in range(len(pcm)):
            _, count, trained = repair(pcm[ch, a:b], rate, threshold, amount,
                                       owned=(start-a, stop-a), destination=out[ch, a:b])
            found += count
            learned += trained
        update(stop/frames)
    summary.update(repaired=found, learned=learned)


def process(req, cache, runtime):
    mode = req["tool"]
    frames, rate = req["frames"], req["rate"]
    channels = req["channels"]
    reference = req.get("anchor") == "reference" and mode == "timing"
    count = len(channels) - int(reference)
    if (mode not in TOOLS or type(frames) is not int or type(rate) is not int
            or not 8000 <= rate <= 192000 or not 1 <= frames <= min(2**31-1, rate*86400)
            or not 1 <= count <= (16 if mode == "timing" else 1)
            or any(c not in (1, 2) for c in channels)):
        raise ValueError("Choose mono or stereo audio between 8 and 192 kHz.")
    if mode == "workflow":
        count = req.get("outputCount", 1)
        if type(count) is not int or not 1 <= count <= 12:
            raise ValueError("Choose a ComfyUI workflow with 1–12 outputs.")
        if frames > min(rate * 600, 48000 * 600) or frames * count > 144_000_000:
            raise ValueError("Choose a shorter range for this many ComfyUI tracks.")
    split = mode == "workflow" and count > 1
    if shutil.disk_usage(".").free < frames * 8 * count + (16 << 20):
        raise ValueError("Not enough free space for the result. Shorten the selection or free some space.")
    planar = req.get("planar", False)
    inputs = buffers(frames, len(channels), planar, False)
    for audio in inputs:
        for i in range(0, frames, 131072):
            if not np.isfinite(audio[:, i:i+131072]).all():
                raise ValueError("The selected audio contains invalid samples.")
    amount = number(req, "amount", .85, 0, 1)
    if mode == "clarity" and rate < 22050:
        raise ValueError("Use a track at 22.05 kHz or higher to hold the estimated high frequencies.")
    if mode == "isolate" and rate < 32000:
        raise ValueError("Use Speech Cleanup for narrowband audio. Voice Isolation needs at least 32 kHz.")
    net = None
    if mode == "timing" or (mode in ("speech", "isolate", "clarity") and amount):
        key = "speechHQ" if mode == "speech" and req.get("quality") == "studio" else mode
        file = model(cache, key)
        report("Loading " + MODELS[key]["engine"])
        net = session(runtime(), file, key)
    outputs = buffers(frames, count, planar, True)
    summary = {"frames": frames, "rate": rate}
    pcm, out = inputs[0][:channels[0]], outputs[0][:channels[0]]
    if mode == "timing":
        quantize(req, inputs, outputs, rate, net, summary)
    elif mode == "repair":
        fix_peaks(pcm, out, rate, req, summary)
    elif split:
        summary.update(comfy_audio.process(pcm, rate, req.get("workflow"), req.get("port", 8188), report, outputs))
    elif mode == "workflow":
        result = comfy_audio.process(pcm, rate, req.get("workflow"), req.get("port", 8188), report)
        if amount == 1:
            out[:] = result
        else:
            # Do the wet/dry blend in the mapped output. A long stereo
            # selection can otherwise create several full-size temporaries.
            np.subtract(result, pcm, out=out)
            np.multiply(out, amount, out=out)
            np.add(pcm, out, out=out)
        del result
    else:
        wind = number(req, "wind", 0, 0, 1) if mode == "speech" else 0
        room = number(req, "room", 0, 0, 1) if mode == "speech" else 0
        label = {"speech": "Cleaning speech", "isolate": "Isolating the speaker", "clarity": "Extending speech detail"}[mode]
        def effect(block, callback):
            return enhance(block, rate, mode, net, amount, room, wind, callback)
        # Large attention activations dominate the isolation model. Keep that
        # window short even on machines where RAM is plentiful.
        window = 3 if mode == "isolate" else (4 if mode == "clarity" else 16)
        for start, result in chunked(pcm, rate, effect, progress(label), seconds=window):
            out[:, start:start+result.shape[1]] = result
    report("Checking result")
    changed = split
    peak = 0.
    for i, audio in enumerate(outputs):
        if not split and channels[i] == 1:
            audio[1] = audio[0]
        # Blend only inside selection boundaries; never change neighbouring
        # samples. Keeping clip edges unblended preserves attacks at frame 0.
        fade = min(round(.004 * rate), frames // 4)
        # Repair already requires intact shoulders. Fading those repairs
        # would change the shape of peaks near the ends of a selection.
        if fade and not split and mode != "repair":
            ramp = np.linspace(0, 1, fade, dtype=np.float32)
            for edge, weight, field in ((slice(0, fade), ramp, "fadeIn"), (slice(-fade, None), ramp[::-1], "fadeOut")):
                if req.get(field, False):
                    original = inputs[i][:, edge]
                    audio[:, edge] = original + weight * (audio[:, edge] - original)
        for j in range(0, frames, 131072):
            block = audio[:, j:j+131072]
            if not np.isfinite(block).all():
                raise ValueError("Processing produced invalid audio. No changes were made.")
            if mode == "repair":
                peak = max(peak, float(np.max(np.abs(block))))
            if not changed and not np.array_equal(block, inputs[i][:, j:j+131072]):
                changed = True
        audio.flush()
    summary["changed"] = changed
    if mode == "repair" and peak:
        # Keep floating-point headroom. Never turn down unrelated samples.
        summary["peakDBFS"] = 20 * math.log10(peak)
    return summary


def run(runtime):
    req = json.loads(Path("lab.json").read_text(encoding="utf-8"))
    action = req.get("action", "process")
    cache = Path(os.environ["STUDIO_STEM_CACHE"])
    if action in ("install", "verify", "remove"):
        key = req["model"]
        if key not in MODELS:
            raise ValueError("Unknown audio model.")
        model(cache, key, action)
        result = {"model": key, "action": action}
    elif action == "process":
        result = process(req, cache, runtime)
    else:
        raise ValueError("Unknown audio tool.")
    Path("result.json").write_text(json.dumps(result, allow_nan=False), encoding="utf-8")
    report("Ready", 1)


def main():
    def native_runtime():
        import onnxruntime as ort
        return ort
    if sys.argv[1:] == ["--self-test"]:
        ort = native_runtime()
        if "CPUExecutionProvider" not in ort.get_available_providers() or not MODELS:
            raise RuntimeError("Incomplete Studio audio worker.")
        if "FLAC" not in comfy_audio.sf.available_formats():
            raise RuntimeError("Missing FLAC support.")
        print("Studio audio ready", len(MODELS), "models")
        return
    try:
        run(native_runtime)
    except Exception as error:
        Path("failure").write_text(str(error)[:450] or "Could not process this clip.", encoding="utf-8")
        raise


if __name__ == "__main__":
    main()
