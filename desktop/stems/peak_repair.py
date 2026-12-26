"""Reconstruct short flat tops using clean peaks from this recording.

A small, deterministic single-hidden-layer network learns a map from the
two shoulders of a peak to its interior. Use slope interpolation when
there aren't enough comparable intact examples. Never replace clean spans.
"""
import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

CONTEXT = 6
MAX_PLATEAU = 96


def plateaus(x, threshold, maximum):
    # Require repeated samples, not simply samples louder than the threshold.
    mask = (x[1:] == x[:-1]) & (np.abs(x[:-1]) >= threshold)
    edges = np.flatnonzero(np.diff(mask.astype(np.int8), prepend=0, append=0))
    starts, stops = edges[::2], edges[1::2] + 1
    valid = ((starts >= CONTEXT) & (stops + CONTEXT <= len(x))
             & (stops - starts >= 3) & (stops - starts <= maximum))
    starts, stops = starts[valid], stops[valid]
    # A sustained digital level or a square pulse is not a clipped peak.
    # Require two rising shoulders with the same polarity as the flat top.
    level = x[starts]
    l, r = x[starts - 1] / level, x[stops] / level
    rising = ((l > .15) & (l < 1) & (x[starts-2]/level < l)
              & (r > .15) & (r < 1) & (x[stops+1]/level < r))
    return starts[rising], stops[rising]


def _features(windows, scale):
    left = windows[:, :CONTEXT]
    right = windows[:, -CONTEXT:][:, ::-1]
    return np.concatenate((left, right), axis=1).astype(np.float64) / scale[:, None]


def _learn(x, clean, size, desired):
    """Fit the output layer of a random-feature network by ridge regression."""
    possible = clean[(clean >= CONTEXT + size) & (clean < len(x) - CONTEXT - size)]
    if len(possible) < 32:
        return None
    if len(possible) > 3072:
        possible = possible[np.linspace(0, len(possible)-1, 3072, dtype=int)]
    examples = sliding_window_view(x, size + 2 * CONTEXT)[possible - CONTEXT - size//2]
    # Simulate a clipped interval of the same length around intact peaks.
    sign = np.sign(x[possible])
    normalized = examples * sign[:, None]
    inside = normalized[:, CONTEXT:-CONTEXT]
    shoulders = np.maximum(normalized[:, CONTEXT-1], normalized[:, -CONTEXT])
    tops = np.minimum(inside[:, 0], inside[:, -1])
    scale = (shoulders + tops) * .5
    use = ((scale > .005) & (tops >= shoulders * .92) & (inside.min(axis=1) >= .85 * scale)
           & (normalized.max(axis=1) <= 1.8 * scale) & (np.abs(normalized).max(axis=1) < .999))
    if use.sum() < 32:
        return None
    features = _features(normalized[use], scale[use])
    target = inside[use] / scale[use, None] - 1
    features = np.concatenate((features, np.roll(features, CONTEXT, axis=1)))
    target = np.concatenate((target, target[:, ::-1]))
    rng = np.random.default_rng(size)
    weights = rng.normal(0, .7, (2*CONTEXT, 32))
    bias = rng.normal(0, .3, 32)

    def layer(inp):
        return np.column_stack((np.ones(len(inp)), inp, np.tanh((inp - 1) @ weights + bias)))
    hidden = layer(features)
    solve = hidden.T @ hidden + .02 * np.eye(hidden.shape[1])
    estimated = layer(desired) @ np.linalg.solve(solve, hidden.T @ target)
    return estimated.astype(np.float32)


def repair(x, rate, threshold, amount, owned=None, destination=None):
    """Repair whole plateaus starting in the owned range, including their tails.

    A shared destination must already contain the original samples. The extra
    context can supply shoulders, but never votes in this window's predictor.
    """
    starts, stops = plateaus(x, threshold, max(3, min(MAX_PLATEAU, round(rate * .0015))))
    y = x.copy() if destination is None else destination
    training = x
    if owned is not None:
        first, last = owned
        keep = (starts >= first) & (starts < last)
        starts, stops = starts[keep], stops[keep]
        training = x[first:last]
    if not amount or not len(starts):
        return y, 0, 0
    magnitude = abs(training)
    clean = np.flatnonzero((magnitude[1:-1] > magnitude[:-2]) & (magnitude[1:-1] > magnitude[2:])
                           & (magnitude[1:-1] > .01) & (magnitude[1:-1] < threshold)) + 1
    repaired = learned = 0
    for size in np.unique(stops - starts):
        begin = starts[stops-starts == size]
        windows = sliding_window_view(x, size + 2*CONTEXT)[begin-CONTEXT]
        scale = x[begin]
        context = _features(windows, scale)
        left = np.maximum(0, context[:, CONTEXT-1] - context[:, CONTEXT-2])
        right = np.maximum(0, context[:, -1] - context[:, -2])
        t = np.arange(1, size+1) / (size+1)
        # Cubic Hermite interpolation with local slope limits.
        span = size+1
        shape = t * (1-t) * span * (left[:, None]*(1-t) + right[:, None]*t)
        curve = shape + context[:, CONTEXT-1, None]*(1-3*t*t+2*t**3) + context[:, -1, None]*(3*t*t-2*t**3) - 1
        predicted = np.zeros(len(begin), dtype=bool)
        prediction = _learn(training, clean, int(size), context)
        if prediction is not None:
            plausible = (prediction.min(axis=1) > -.12) & (prediction.max(axis=1) < .8)
            curve[plausible] = curve[plausible] * .35 + prediction[plausible] * .65
            predicted = plausible
        indices = begin[:, None] + np.arange(size)
        y[indices] = scale[:, None] * (1 + amount * np.clip(curve, 0, .8))
        changed = np.any(y[indices] != x[indices], axis=1)
        repaired += int(changed.sum())
        learned += int((changed & predicted).sum())
    return y, repaired, learned
