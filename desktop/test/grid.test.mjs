import test from 'node:test';
import assert from 'node:assert/strict';
import { defaultGrid, snapFrame, gridLabel, gridTicks, editGrid, isMusical } from '../ui/grid.js';
import { pack, unpackSession, makeTrack } from '../ui/session.js';
import { RATE } from '../ui/session.js';

test('default grid is fresh JSON-safe 0.1s time', () => {
  const a = defaultGrid();
  assert.deepEqual(a, { mode: 'time', seconds: 0.1 });
  a.seconds = 9;
  assert.equal(defaultGrid().seconds, 0.1);
  assert.equal(JSON.parse(JSON.stringify(defaultGrid())).seconds, 0.1);
});

test('time snap and labels', () => {
  assert.equal(snapFrame(2400, defaultGrid()), 4800);
  assert.equal(snapFrame(7200, defaultGrid()), 9600);
  assert.equal(gridLabel(defaultGrid()), '100 ms');
  assert.equal(gridLabel({ mode: 'time', seconds: 0.5 }), '500 ms');
});

test('musical snap supports nonintegral bpm, triplets and signatures', () => {
  const eighth = { mode: 'musical', bpm: 120, beats: 4, unit: 4, division: '1/8', triplet: false };
  const q = 60 / 120 * RATE;
  assert.equal(snapFrame(q * 0.26, eighth), Math.round(q / 2));
  assert.equal(gridLabel(eighth), '1/8');
  const odd = { mode: 'musical', bpm: 87.5, beats: 3, unit: 4, division: '1/4', triplet: false };
  const qo = 60 / 87.5 * RATE;
  assert.equal(snapFrame(qo * 1.49, odd), Math.round(qo));
  const trip = { mode: 'musical', bpm: 120, beats: 4, unit: 4, division: '1/8', triplet: true };
  assert.equal(gridLabel(trip), '1/8T');
  assert.equal(snapFrame(q * 0.34, trip), Math.round(q / 3));
  const sixEight = { mode: 'musical', bpm: 120, beats: 6, unit: 8, division: 'bar', triplet: false };
  assert.equal(snapFrame(40000, sixEight), Math.round(3 * q));
  assert.equal(gridLabel(sixEight), 'Bar');
  assert.equal(isMusical(eighth), true);
  assert.equal(isMusical(defaultGrid()), false);
});

test('ticks label bars, bound output, empty for time', () => {
  assert.deepEqual(gridTicks(defaultGrid(), 0, 480000, 0.01), []);
  const g = { mode: 'musical', bpm: 120, beats: 4, unit: 4, division: '1/8', triplet: false };
  const ticks = gridTicks(g, 0, 4 * (60 / 120 * RATE) * 2, 0.05);
  assert.ok(ticks.length > 0 && ticks.length <= 400);
  assert.equal(ticks[0].frame, 0);
  assert.deepEqual(ticks[0], { frame: 0, major: true, label: '1' });
  const bars = ticks.filter(t => t.major);
  assert.ok(bars.length >= 2 && bars.every(t => t.label !== ''));
  assert.ok(ticks.filter(t => !t.major).every(t => t.label === ''));
  // Density: far zoom-out decimates to sparse ticks.
  const sparse = gridTicks(g, 0, RATE * 3600, 0.00001);
  assert.ok(sparse.length <= 400);
});

test('editGrid resolves null without a DOM', async () => {
  assert.equal(await editGrid(defaultGrid()), null);
});

test('project grid round-trips and old files stay grid-free', () => {
  const t = makeTrack('t', [Float32Array.of(0, 0.5)]);
  const g = { mode: 'musical', bpm: 96.5, beats: 3, unit: 4, division: '1/16', triplet: true };
  const buf = pack([t], [], g);
  const out = unpackSession(buf);
  assert.deepEqual(out.grid, g);
  assert.notEqual(out.grid, g);
  const legacy = unpackSession(pack([t], []));
  assert.deepEqual(legacy, { tracks: legacy.tracks, markers: [] });
  assert.ok(!('grid' in legacy));
  assert.throws(() => pack([t], [], { mode: 'nope' }));
});
