"""Small, rate-independent signal primitives. Channels are the first axis."""
from functools import lru_cache
from math import gcd

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view


@lru_cache(maxsize=8)
def _kernel(source, target):
    # Band-limited fractional delay. Bound the table even for unusual rates.
    scale = .96 * min(1, target / source)
    width = int(np.ceil(12 / scale))
    phases = min(target, 1024)
    centers = np.arange(phases + 1, dtype=np.float64)[:, None] / phases
    t = (np.arange(-width, width + 1) - centers) * scale
    taps = np.where(abs(t) < 12, np.sinc(t) * np.cos(t * np.pi / 24) ** 2, 0.)
    return (taps / taps.sum(axis=1, keepdims=True)).astype(np.float32), width


def resample(channels, source, target, frames=None):
    if frames is None:
        frames = (channels.shape[1] * target + source - 1) // source
    if source == target:
        return channels[:, :frames]
    common = gcd(source, target)
    source, target = source // common, target // common
    taps, width = _kernel(source, target)
    out = np.empty((len(channels), frames), dtype=np.float32)
    windows = sliding_window_view(np.pad(channels, ((0, 0), (width, width)), mode="edge"),
                                  width * 2 + 1, axis=1)
    if target <= 1024:
        for phase in range(min(target, frames)):
            dest = out[:, phase::target]
            # Each output phase has a different fractional *source* position.
            # They only coincide for integer upsampling.
            start, fraction = divmod(source * phase, target)
            np.einsum("ijk,k->ij", windows[:, start::source][:, :dest.shape[1]], taps[fraction], out=dest)
    else:
        for i in range(0, frames, 8192):
            index, phase = np.divmod(np.arange(i, min(frames, i + 8192)) * source, target)
            kernel = taps[(phase * 1024 + target // 2) // target]
            np.einsum("ijk,jk->ij", windows[:, index], kernel, out=out[:, i:i+8192])
    return out


def spectrum(samples, window, hop):
    half = len(window) // 2
    # Include a final window beyond the last complete hop for short tails.
    padded = np.pad(samples, (half, half + (-len(samples)) % hop), mode="reflect")
    return np.fft.rfft(sliding_window_view(padded, len(window))[::hop] * window).astype(np.complex64)


def synthesize(spec, window, hop, length):
    blocks = np.fft.irfft(spec, n=len(window)) * window
    out = np.zeros((len(blocks) - 1) * hop + len(window), np.float32)
    norm = np.zeros_like(out)
    squared = window * window
    for i, block in enumerate(blocks):
        out[i * hop:i * hop + len(window)] += block
        norm[i * hop:i * hop + len(window)] += squared
    sl = slice(len(window) // 2, len(window) // 2 + length)
    return out[sl] / np.maximum(norm[sl], 1e-8)


def chunked(audio, rate, effect, progress, *, seconds=18, overlap=1):
    """Read bounded windows and write only finalized samples into a caller's buffer."""
    n = audio.shape[1]
    width, fade = seconds * rate, overlap * rate
    if n <= width:
        yield 0, effect(audio, progress)
        return
    tail = None
    for start in range(0, n, width - fade):
        stop = min(start + width, n)
        finalized = stop if stop == n else stop - fade
        def update(amount):
            progress((start + (finalized - start) * amount) / n)
        result = effect(audio[:, start:stop], update)
        if tail is not None:
            t = np.arange(1, fade + 1, dtype=np.float32) / (fade + 1)
            result[:, :fade] = tail + t * (result[:, :fade] - tail)
        if stop == n:
            yield start, result
            return
        tail = result[:, -fade:].copy()
        yield start, result[:, :-fade]
        del result
