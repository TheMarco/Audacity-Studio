"""Note-aware attack detection and pitch-preserving, channel-linked timing edits."""
from dataclasses import dataclass

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

from signal_tools import resample

PITCH_RATE = 22050
PITCH_WINDOW = 43844
PITCH_HOP = 256
PITCH_PAD = 16 * PITCH_HOP
STEP = PITCH_WINDOW - 2 * PITCH_PAD


@dataclass(frozen=True)
class Attack:
    frame: int
    score: float
    tonal: bool = False


def _mono(audio):
    if len(audio) == 1:
        return audio[0]
    mix = audio.mean(axis=0)
    # Antiphase stereo should still supply a useful guide.
    power = (audio * audio).mean(axis=1)
    return audio[power.argmax()] if (mix * mix).mean() < .05 * power.max() else mix


def _peaks(curve):
    x = np.pad(curve, 1, constant_values=-np.inf)
    return np.flatnonzero((curve > x[:-2]) & (curve >= x[2:]))


def neural_notes(x, rate, session, progress):
    """Basic Pitch onset confidence supported by a played note, in source frames."""
    low = resample(x[None], rate, PITCH_RATE)[0]
    padded = np.pad(low, (PITCH_PAD, PITCH_WINDOW))
    notes = []
    for start in range(0, len(low), STEP):
        block = padded[start:start+PITCH_WINDOW]
        frame, onset = session.run(
            ["StatefulPartitionedCall:1", "StatefulPartitionedCall:2"],
            {"serving_default_input_2:0": block.reshape(1, PITCH_WINDOW, 1)})
        # Support is assessed after the attack. Isolated broadband spikes
        # remain the responsibility of the separate transient detector.
        support = sliding_window_view(np.pad(frame[0], ((0, 5), (0, 0))), 6, axis=0).max(axis=2)
        scores = np.max(onset[0] * np.clip(support / .36, 0, 1), axis=1)
        for i in _peaks(scores):
            sample = int(i) * PITCH_HOP - PITCH_PAD
            if scores[i] >= .32 and 0 <= sample < STEP and start + sample < len(low):
                notes.append(Attack(round((start + sample) * rate / PITCH_RATE), float(scores[i]), True))
        progress(min(1, (start + STEP) / len(low)))
    return notes


def transients(x, rate, sensitivity):
    """Local spectral novelty, refined to the leading edge in the waveform."""
    hop = max(1, round(rate * .005))
    size = hop * 4
    frames = sliding_window_view(np.pad(x, (size//2, size//2)), size)[::hop]
    mag = abs(np.fft.rfft(frames * np.hanning(size).astype(np.float32)))
    flux = np.maximum(0, np.diff(np.sqrt(mag), axis=0, prepend=0)).sum(axis=1)
    if not flux.max():
        return []
    area = sliding_window_view(np.pad(flux, 16), 33)
    baseline = np.median(area, axis=1)
    threshold = baseline * (3.2 - 1.7 * sensitivity) + flux.max() * (.085 - .078*sensitivity)
    candidates = []
    for i in _peaks(flux):
        if flux[i] <= threshold[i]:
            continue
        center = int(i) * hop
        a, b = max(0, center - 3*hop), min(len(x), center + 3*hop)
        amplitude = abs(x[a:b])
        peak = float(amplitude.max(initial=0))
        if peak < 1e-5:
            continue
        # Refine a sharp attack to sample precision in the presence of a noise floor.
        floor = float(np.median(amplitude[:hop]))
        level = min(.85 * peak, max(.12 * peak, 3 * floor))
        edge = a + int(np.argmax(amplitude >= level)) if floor < .20 * peak else center
        candidates.append(Attack(edge, float(flux[i] / flux.max())))
    return candidates


def combine(hits, notes, rate):
    # Use the waveform edge for timing where the model recognizes a pitched
    # note close to a detected transient. Retain soft note-only attacks too.
    candidates = list(hits)
    positions = np.array([h.frame for h in hits])
    for note in notes:
        i = int(np.searchsorted(positions, note.frame))
        nearby = range(max(0, i - 1), min(len(hits), i + 1))
        idx = min(nearby, key=lambda j: abs(hits[j].frame - note.frame), default=None)
        if idx is not None and abs(hits[idx].frame - note.frame) <= rate * .055:
            anchor = hits[idx]
            candidates[idx] = Attack(anchor.frame, anchor.score + note.score, True)
        else:
            candidates.append(note)
    kept = []
    for hit in sorted(candidates, key=lambda h: h.frame):
        if kept and hit.frame - kept[-1].frame < rate * .055:
            if hit.score > kept[-1].score:
                kept[-1] = hit
        else:
            kept.append(hit)
    return kept


def detect(audio, rate, session, sensitivity, progress):
    if audio.shape[1] < rate * .12:
        return []
    result = []
    length = audio.shape[1]
    step, padding = 12 * rate, rate // 3
    for begin in range(0, length, step):
        a = max(0, begin - padding)
        b = min(length, begin + step + padding)
        x = _mono(audio[:, a:b])
        if abs(x).max(initial=0) < 1e-5:
            progress(min(1, (begin + step) / length))
            continue
        hits = transients(x, rate, sensitivity)
        notes = neural_notes(x, rate, session, lambda f: progress((begin + min(step, length-begin)*f)/length))
        for h in combine(hits, notes, rate):
            if begin <= a+h.frame < min(length, begin+step):
                result.append(Attack(a+h.frame, h.score, h.tonal))
    return combine(result, [], rate)


def tempo_guess(attacks, rate, preferred):
    """Estimate pulse from repeated inter-onset intervals. Octaves are ambiguous."""
    if len(attacks) < 4:
        return None
    times = np.array([h.frame for h in attacks], np.float64) / rate
    centers = np.arange(55., 211., .25)
    votes = np.zeros(len(centers))
    for gap in range(1, min(9, len(times))):
        intervals = times[gap:] - times[:-gap]
        # Bucket before smoothing to keep long sessions bounded.
        bpms = 60 / intervals
        bpms *= np.exp2(np.rint(np.log2(np.clip(preferred, 70, 175) / bpms)))
        hist, _ = np.histogram(bpms, np.append(centers-.125, centers[-1]+.125))
        votes += hist / np.sqrt(gap)
    if not votes.any():
        return None
    kernel = np.exp(-.5 * (np.arange(-40, 41) / 10.) ** 2)
    peak = np.convolve(votes, kernel, mode="same").argmax()
    return float(centers[peak])


def nearest_grid(frame, spacing, phase, swing):
    # Work in pairs. Only off-beats move, preserving each pair's total duration.
    first = phase + np.floor((frame - phase) / (spacing * 2)) * (spacing * 2)
    return round(min((first, first + 2 * swing * spacing, first + 2 * spacing),
                     key=lambda t: abs(t-frame)))


def timing_map(attacks, length, rate, settings, reference=None):
    spacing = rate * 60 / settings["bpm"] * 4 / settings["division"]
    phase = -settings["start"] * rate
    if settings.get("anchor") == "first" and attacks:
        phase = attacks[0].frame
    swing = settings["swing"] / 100
    limit = round(rate * settings["window"] / 1000)
    points = [(0, 0)]
    targets = np.array([h.frame for h in reference]) if reference is not None else None
    for i, h in enumerate(attacks):
        a = h.frame
        if not 0 < a < length - 1:
            continue
        if targets is not None:
            if not len(targets):
                continue
            k = int(np.searchsorted(targets, a))
            nearest = min(targets[max(0,k-1):k+1], key=lambda p: abs(p-a))
        else:
            nearest = nearest_grid(a, spacing, phase, swing)
        delta = int(nearest) - a
        move = round(delta * settings["amount"]) if abs(delta) <= limit else 0
        # Never reorder hits, collapse a flam, or stretch through a neighbouring
        # protected attack. Bound displacement by the space on either side.
        prev = a - points[-1][0]
        following = (attacks[i+1].frame if i+1 < len(attacks) else length-1) - a
        cap = max(0, int(min(prev, following) * .32))
        move = max(-cap, min(cap, move))
        if abs(move) < .0005 * rate:
            move = 0
        points.append((a, a+move))
    points.append((length-1, length-1))
    return points


def _best_offset(x, ideal, old, reach, size):
    # Normalized correlation with a weak preference for the desired position.
    # Use one offset for every mic and both channels to keep phase relationships.
    lo = max(0, ideal-reach)
    hi = min(len(x)-size, ideal+reach)
    if hi <= lo or old < 0 or old+size > len(x):
        return ideal
    ref = x[old:old+size]
    power = float(ref @ ref)
    if power < 1e-9:
        return ideal
    block = x[lo:hi+size]
    corr = np.correlate(block, ref, "valid")
    energy = np.concatenate(([0.], np.cumsum(block*block, dtype=np.float64)))
    norm = np.sqrt(np.maximum(1e-15, power * (energy[size:] - energy[:-size])))
    bias = (np.arange(lo, hi+1)-ideal) / max(1, reach)
    return int(lo + np.argmax(corr / norm - .06 * bias**2))


def warp(inputs, outputs, points, rate, progress):
    """WSOLA between attacks. Copy the actual transient, with no resampling."""
    n = inputs[0].shape[1]
    base = max(8, round(.012 * rate))
    for (a, u), (b, v) in zip(points, points[1:]):
        src, dst = b-a, v-u
        if src == dst:
            for x, y in zip(inputs, outputs):
                y[:, u:v] = x[:, a:b]
            progress(v / n)
            continue
        # The attack and its leading edge stay at exactly the requested sample.
        # Remaining space is filled with grains aligned by waveform similarity.
        hop = max(1, min(base, min(src, dst)//6))
        protect = min(2*hop, src//4, dst//4)
        guide = inputs[0][0]
        if len(inputs[0]) > 1 and not np.any(guide[a:min(b, a + rate)]):
            guide = inputs[0][1]
        fade = np.arange(1, hop+1, dtype=np.float32) / (hop+1)
        prev = a-u
        for x, y in zip(inputs, outputs):
            y[:, u:u+protect] = x[:, a:a+protect]
        last = v - protect - hop
        for pos in range(u + protect, last, hop):
            size = min(hop, last-pos)
            # The protected attack was copied above. The next grain starts
            # after it, and must leave room for the following crossfade.
            ideal = round(a + protect + (pos-u-protect)*(src-2*protect)/(dst-2*protect))
            ideal = min(ideal, b-size-hop)
            reach = min(hop//2, round(.006*rate), ideal-a-protect, b-ideal-size-hop)
            lead = _best_offset(guide, ideal, pos+prev, reach, size)
            weight = fade if size == hop else np.arange(1, size+1, dtype=np.float32) / (size+1)
            for x, y in zip(inputs, outputs):
                old = x[:, pos+prev:pos+prev+size]
                new = x[:, lead:lead+size]
                y[:, pos:pos+size] = old + (new-old) * weight
            prev = lead-pos
        for x, y in zip(inputs, outputs):
            old = x[:, last+prev:last+prev+hop]
            new = x[:, b-protect-hop:b-protect]
            y[:, last:last+hop] = old + (new-old) * fade
            y[:, v-protect:v] = x[:, b-protect:b]
        progress(v / n)
    for x, y in zip(inputs, outputs):
        y[:, -1] = x[:, -1]
