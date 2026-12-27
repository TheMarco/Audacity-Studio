"""Stereo 48 kHz editor files, bounded 28-second windows, 44.1 kHz Demucs."""
from contextlib import ExitStack
import numpy as np
from numpy.lib.stride_tricks import sliding_window_view
from network import Graph, LENGTH, FINE, parameters

MODES = {
    "vocals": ("htdemucs", (3,)),
    "drums": ("htdemucs", (0,)),
    "four": ("htdemucs", (3, 0, 1, 2)),
    "six": ("htdemucs_6s", (3, 0, 1, 4, 5, 2)),
    "fineVocals": ("htdemucs_ft", (3,)),
    "fineFour": ("htdemucs_ft", (3, 0, 1, 2)),
}
HANN = np.hanning(4097)[:-1].astype(np.float32)
RATE = 48000
WINDOW, OVERLAP = 28 * RATE, 2 * RATE


def resample(audio, count, source, target):
    # The editor and network rates have a 160:147 ratio. Compute the
    # six-zero-crossing sinc kernel once for each fractional phase.
    scale = .99 * min(source, target) / source
    width = int(np.ceil(6 / scale))
    phases = np.arange(target)
    centers = (phases.astype(np.float32) / target).astype(np.float64) * source
    starts = phases * source // target
    x = (starts[:, None] + np.arange(-width, width + 1) - centers[:, None]) * scale
    taps = np.where(abs(x) < 6, np.sinc(x) * np.cos(x * np.pi / 12) ** 2 * scale, 0).astype(np.float32)
    result = np.empty((len(audio), count), np.float32)
    samples = sliding_window_view(np.pad(audio, ((0, 0), (width, width))), width * 2 + 1, axis=1)
    for phase, origin in enumerate(starts[:count]):
        dst = result[:, phase::target]
        np.einsum("ijk,k->ij", samples[:, origin::source][:, :dst.shape[1]], taps[phase], out=dst)
    return result


def normalize(x):
    mean = x.mean()
    centered = x - mean
    std = np.sqrt(np.sum(centered * centered) / (x.size - 1))
    return np.ascontiguousarray(centered / (std + 1e-5)), (std, mean)


def prepare(audio):
    time = np.pad(audio, ((0, 0), (0, LENGTH - audio.shape[1])))
    reflected = np.pad(time, ((0, 0), (1536, 1620)), mode="reflect")
    frames = sliding_window_view(reflected, 4096, axis=1)[:, ::1024]
    spectrum = np.fft.rfft(frames * HANN, norm="ortho")[:, :, :2048]
    freq = np.stack([spectrum.real, spectrum.imag], 1).reshape(1, 4, 336, 2048).swapaxes(2, 3)
    f, fs = normalize(freq)
    t, ts = normalize(time.reshape(1, 2, 1, LENGTH))
    return {"freq": f, "time": t}, fs, ts


def restore(outputs, head, fs, ts, count):
    freq, time = outputs
    pairs = freq[0, 4 * head:4 * head + 4].transpose(0, 2, 1) * fs[0] + fs[1]
    spec = pairs[::2] + 1j * pairs[1::2]
    frames = np.fft.irfft(spec, n=4096, norm="ortho") * (HANN / 1.5)
    result = np.zeros((2, 335 * 1024 + 4096), np.float32)
    for i in range(336):
        result[:, i * 1024:i * 1024 + 4096] += frames[:, i]
    return result[:, 1536:1536 + count] + time[0, 2 * head:2 * head + 2, 0, :count] * ts[0] + ts[1]


def load(mode, path):
    model, heads = MODES[mode]
    if model == "htdemucs_ft":
        passes = [(FINE[i], [i]) for i in heads]
    else:
        passes = [("5c90dfd2" if mode == "six" else "955717e8", heads)]
    # Keep the four fine-tuned models mapped in their original precision.
    # A single-pass model can reuse one float32 copy across every window.
    weights = [(dict(parameters(path, prefix, mapped=len(passes) > 1)), selected)
               for prefix, selected in passes]

    def build_graph(*, cpu):
        return Graph(weights[0][0], mode == "six", cpu=cpu).build()

    return build_graph, weights


def separate_window(audio, predict, passes, progress):
    frames = audio.shape[1]
    length = (frames * 147 + 159) // 160
    data = resample(audio, length, 160, 147)
    step = LENGTH * 3 // 4
    chunks = 1 + (max(0, length - LENGTH) + step - 1) // step
    total = np.zeros((sum(len(heads) for _, heads in passes) * 2, length), np.float32)
    sums = np.zeros(length, np.float32)
    for i in range(chunks):
        start = i * step
        segment = data[:, start:start + LENGTH]
        count = segment.shape[1]
        inputs, fs, ts = prepare(segment)
        weight = 1
        if chunks > 1:
            # Include the outermost samples, where there is no other window
            # to cover a zero weight. Match the Metal worker's triangle.
            ramp = np.arange(1, count + 1, dtype=np.float32)
            weight = np.minimum(ramp, ramp[::-1]) / ((count + 1) // 2)
        sums[start:start + count] += weight
        index = 0
        for j, (params, heads) in enumerate(passes):
            if len(passes) > 1:
                params = {name: np.asarray(a, dtype=np.float32) for name, a in params.items()}
            outputs = predict({**params, **inputs})
            del params
            for head in heads:
                part = restore(outputs, head, fs, ts, count)
                total[index:index + 2, start:start + count] += part * weight
                index += 2
            del outputs
            progress((i + (j + 1) / len(passes)) / chunks)
    total /= sums
    return resample(total, frames, 147, 160)


def process(directory, frames, mode, separate, progress):
    """Keep only one window and the overlap in memory, even on long takes."""
    count = max(2, len(MODES[mode][1]))
    with ExitStack() as stack:
        src = stack.enter_context((directory / "mix.f32").open("rb"))
        files = [stack.enter_context((directory / f"part-{i}.f32").open("wb")) for i in range(count)]
        blend = np.arange(1, OVERLAP + 1, dtype=np.float32) / (OVERLAP + 1)
        start = 0
        previous = None
        while start < frames:
            end = min(frames, start + WINDOW)
            keep = 0 if end == frames else OVERLAP
            src.seek(8 * start)
            audio = np.fromfile(src, dtype="<f4", count=2 * (end - start)).reshape(end - start, 2).T
            if not np.isfinite(audio).all():
                raise ValueError("The clip contains invalid samples.")
            done = start + (OVERLAP if start else 0)
            planes = separate(audio, lambda p: progress((done + (end - done) * p) / frames))
            if previous is not None:
                planes[:, :OVERLAP] = previous * (1 - blend) + planes[:, :OVERLAP] * blend
            n = end - start - keep
            previous = planes[:, n:].copy()
            if count == 2:
                planes = np.vstack([planes, audio - planes])
            if not np.isfinite(planes).all():
                raise ValueError("The separation produced invalid audio. Try CPU processing.")
            for i, file in enumerate(files):
                planes[2 * i:2 * i + 2, :n].T.astype("<f4", copy=False).tofile(file)
            start += n
