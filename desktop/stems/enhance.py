"""Offline speech restoration at 48 kHz with compensated model latency."""
import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

from signal_tools import resample, spectrum, synthesize

RATE = 48000
HOP = 480
VORBIS = np.sin(.5 * np.pi * np.sin(np.pi * (np.arange(960) + .5) / 960) ** 2).astype(np.float32)
HANN = np.hanning(2049)[:-1].astype(np.float32)


def denoise(samples, session, progress):
    # Ceva DPDFNet's recurrent state includes nonzero frequency statistics.
    # State is private to each channel and resets at every overlap window.
    meta = session.get_modelmeta().custom_metadata_map
    state = np.zeros(int(meta["state_size"]), np.float32)
    erb = np.fromstring(meta["erb_norm_init"], np.float32, sep=",")
    scale = np.fromstring(meta["spec_norm_init"], np.float32, sep=",")
    state[:len(erb)] = erb
    state[len(erb):len(erb)+len(scale)] = scale
    delay = 4
    bins = spectrum(np.pad(samples, (0, HOP * delay)), VORBIS, HOP)
    restored = np.empty_like(bins[:len(bins)-delay])
    for i, row in enumerate(bins):
        prediction, state = session.run(None, {
            "spec": row.view(np.float32).reshape(1, 1, 481, 2), "state_in": state})
        if i >= delay:
            restored[i - delay] = prediction.view(np.complex64).reshape(-1)
        if i % 32 == 0:
            progress(i / len(bins))
    return synthesize(restored, VORBIS, HOP, len(samples))


def isolate(samples, session):
    # Inworld predicts a complex correction, not the isolated waveform.
    bins = spectrum(samples, HANN, HOP)
    block = np.ascontiguousarray(bins.T)
    feed = block.view(np.float32).reshape(1, 1025, len(bins), 2)
    delta = session.run(None, {"spectrum": feed})[0]
    correction = np.ascontiguousarray(delta).view(np.complex64).reshape(block.shape).T
    return samples + synthesize(correction, HANN, HOP, len(samples))


def detail(samples, session):
    # NovaSR expects 16 kHz. Retain the low band and add only the model's
    # high-frequency estimate. Context padding flushes the final four samples.
    low = resample(samples[None], RATE, 16000)[0]
    x = np.pad(low, 512, mode="reflect").reshape(1, 1, -1)
    estimated = session.run(None, {"audio_16k": x})[0].reshape(-1)[1536:1536+len(samples)]
    bins = spectrum(samples, HANN, HOP)
    added = spectrum(estimated, HANN, HOP)
    ramp = np.clip((np.fft.rfftfreq(2048, 1 / RATE) - 6700) / 1200, 0, 1).astype(np.float32)
    # Leave existing high-band energy intact where the original already
    # contains more detail. Synthetic detail cannot recover lost information.
    mix = ramp * np.clip(1 - abs(bins) / (abs(added) + 1e-7), 0, 1)
    return synthesize(bins + mix * (added - bins), HANN, HOP, len(samples))


def remove_room(samples, amount):
    """Weighted delayed linear prediction of late reflections in each bin."""
    delay, taps = 4, 8
    spec = spectrum(samples, HANN, HOP)
    if len(spec) < 4 * (delay + taps):
        return samples
    start = delay + taps - 1
    target = spec[start:]
    past = sliding_window_view(spec[:-delay], taps, axis=0)
    clean = spec.copy()
    # Process a band at a time to bound the temporary complex matrices.
    for low in range(0, spec.shape[1], 64):
        band = slice(low, low+64)
        x = past[:, band, :].transpose(1, 0, 2).copy()
        y = target[:, band].T[..., None]
        current = y
        for _ in range(2):
            power = np.abs(current) ** 2
            power = (power + np.roll(power, 1, axis=1) + np.roll(power, -1, axis=1)) / 3
            weights = 1 / (power + .015 * power.mean(axis=1, keepdims=True) + 1e-8)
            weighted = (x * weights).conj().transpose(0, 2, 1)
            corr = weighted @ x
            ridge = .015 * np.trace(corr, axis1=1, axis2=2).real / taps + 1e-5
            corr[:, np.arange(taps), np.arange(taps)] += ridge[:, None]
            predictor = np.linalg.solve(corr, weighted @ y)
            current = y - x @ predictor
        clean[start:, band] = current[..., 0].T
    # Constrain unstable bins, and fade in after the prediction warm-up.
    gain = np.minimum(1, (1.2 * abs(spec) + 1e-6) / (abs(clean) + 1e-7))
    ramp = np.clip((np.arange(len(spec), dtype=np.float32) - start) / 6, 0, 1)
    mixed = spec + amount * ramp[:, None] * (clean * gain - spec)
    return synthesize(mixed, HANN, HOP, len(samples))


def reduce_wind(samples, amount):
    spec = spectrum(samples, HANN, HOP)
    power = np.abs(spec) ** 2
    rumble = power[:, :6].sum(axis=1)
    speech = power[:, 6:90].sum(axis=1)
    ratio = rumble / (rumble + speech + 1e-8)
    severity = np.convolve(np.pad(ratio, (3, 3), mode="edge"), np.ones(7)/7, mode="valid")
    cutoff = 55 + 135 * np.clip((severity - .12) / .75, 0, 1)
    freq = np.fft.rfftfreq(2048, 1 / RATE)
    mask = 1 - amount / (1 + (freq[None] / cutoff[:, None]) ** 6)
    return synthesize(spec * mask.astype(np.float32), HANN, HOP, len(samples))


def enhance(audio, rate, mode, session, amount, room, wind, progress):
    if not amount and not room and not wind:
        return audio.copy()
    pcm = resample(audio, rate, RATE)
    out = np.empty_like(pcm)
    for ch, original in enumerate(pcm):
        if ch and np.array_equal(original, pcm[0]):
            out[ch] = out[0]
            continue
        if not np.any(original):
            out[ch] = original
            continue
        result = reduce_wind(original, wind) if wind else original
        if room:
            result = remove_room(result, room)
        if amount:
            if mode == "isolate":
                cleaned = isolate(result, session)
            elif mode == "clarity":
                cleaned = detail(result, session)
            else:
                cleaned = denoise(result, session, lambda f: progress((ch + f) / len(pcm)))
            result = result + amount * (cleaned - result)
        # Convert only the difference back to the project rate. This avoids
        # filtering the dry signal twice, especially on 96/192 kHz sessions.
        out[ch] = result - original
        progress((ch + 1) / len(pcm))
    return audio + resample(out, RATE, rate, audio.shape[1])
