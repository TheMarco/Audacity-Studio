import test from 'node:test';
import assert from 'node:assert/strict';
import {
  buildChangedParams,
  coerceParamValue,
  copyPlanar,
  editEffects,
  effectCategories,
  filterProcessEffects,
  formatLoudness,
  initialValues,
  isProcessEffect,
  matchesQuery,
  normalizeParam,
  paramOptions,
  selectDefaultEffect,
} from '../ui/effects.js';

const entry = (over) => ({ id: 'x', name: 'X', effectType: 2, supportsSpectral: false, ...over });

test('catalog keeps only process type 2 and drops spectral, keeping VST3 and Nyquist', () => {
  const list = [
    entry({ id: 'builtin:normalize', name: 'Normalize', category: 'Amplitude & Compression' }),
    entry({ id: 'vst3:comp', name: 'VST3 Comp', family: 'VST3', category: 'VST3 (Acme)' }),
    entry({ id: 'nyquist:delay', name: 'Nyquist Delay', family: 'Nyquist' }),
    entry({ id: 'gen:tone', name: 'Tone', effectType: 1 }),
    entry({ id: 'tool:click', name: 'Click Removal', effectType: 4 }),
    entry({ id: 'an:beat', name: 'Beat Finder', effectType: 3 }),
    entry({ id: 'sp:blur', name: 'Spectral Blur', supportsSpectral: true }),
    entry({ id: 'legacy', name: 'Legacy', effectType: 0 }),
    null,
  ];
  const kept = filterProcessEffects(list).map((e) => e.id);
  assert.deepEqual(kept, ['builtin:normalize', 'vst3:comp', 'nyquist:delay']);
  assert.equal(isProcessEffect(entry({ effectType: '2' })), true);
  assert.equal(isProcessEffect(entry({ effectType: 2, supportsSpectral: 1 })), false);
  assert.deepEqual(filterProcessEffects(null), []);
});

test('default effect prefers Normalize and search/categories behave', () => {
  const list = [entry({ id: 'vst3:eq', name: 'EQ' }), entry({ id: 'builtin:norm', name: 'Normalize' })];
  assert.equal(selectDefaultEffect(list).id, 'builtin:norm');
  assert.equal(selectDefaultEffect([list[0]]).id, 'vst3:eq');
  assert.equal(selectDefaultEffect([]), null);
  assert.ok(matchesQuery(list[1], 'norm'));
  assert.ok(!matchesQuery(list[0], 'norm'));
  assert.deepEqual(effectCategories([{ category: 'EQ & Filter' }, {}]), ['Effects', 'EQ & Filter']);
});

test('params use real C++ shapes: Nyquist without default, VST3 enum, builtin numerics', () => {
  const nyquistInt = normalizeParam({ key: 'decay', type: 'int', value: 3, min: 0, max: 10, step: 1 });
  assert.equal(nyquistInt.default, 3);
  const vstEnum = normalizeParam({ key: 'vst3_7', type: 'enum', value: 2, default: 0, options: ['A', 'B', 'C'] });
  assert.deepEqual(vstEnum.options, ['A', 'B', 'C']);
  assert.equal(vstEnum.value, 2);
  const legacyChoices = normalizeParam({ key: 'mode', type: 'enum', value: 'B', choices: ['A', 'B'] });
  assert.equal(legacyChoices.value, 1);
  assert.deepEqual(paramOptions({ choices: ['x'] }), ['x']);
  assert.equal(normalizeParam({ key: 'on', type: 'bool', value: true }).default, true);
  assert.equal(normalizeParam({ key: 'gain', value: 1.5 }).type, 'double');
});

test('coercion is precise per type and rejects garbage', () => {
  const gain = { key: 'gain', type: 'double', min: -60, max: 12 };
  assert.equal(coerceParamValue(gain, '-3.5'), -3.5);
  assert.equal(coerceParamValue(gain, '99'), 12);
  assert.throws(() => coerceParamValue(gain, 'loud'));
  const count = { key: 'n', type: 'int', min: 0, max: 5 };
  assert.equal(coerceParamValue(count, '2.6'), 3);
  assert.equal(coerceParamValue(count, '-9'), 0);
  const mode = { key: 'm', type: 'enum', options: ['A', 'B'] };
  assert.equal(coerceParamValue(mode, '9'), 1);
  assert.throws(() => coerceParamValue(mode, 'zzz'));
  assert.equal(coerceParamValue({ key: 'b', type: 'bool' }, 'off'), false);
  assert.equal(coerceParamValue({ key: 'b', type: 'bool' }, true), true);
  assert.equal(coerceParamValue({ key: 's', type: 'string' }, 7), '7');
  assert.throws(() => coerceParamValue({ type: 'double' }, '1'));
});

test('apply payload omits unchanged values but allows duration keys', () => {
  const params = [
    normalizeParam({ key: 'gain', type: 'double', value: -3, default: 0, min: -60, max: 12 }),
    normalizeParam({ key: 'mode', type: 'enum', value: 0, default: 0, options: ['A', 'B'] }),
  ];
  const start = initialValues(params);
  assert.deepEqual(buildChangedParams(start, { ...start }), {});
  assert.deepEqual(
    buildChangedParams(start, { ...start, gain: -6 }),
    { gain: -6 },
  );
  assert.deepEqual(
    buildChangedParams(start, { ...start, __duration: 2.5 }),
    { __duration: 2.5 },
  );
  const nanStart = { gain: NaN };
  assert.deepEqual(buildChangedParams(nanStart, { gain: NaN }), {});
});

test('copies are new planar arrays and loudness uses engine field names', () => {
  const src = [Float32Array.of(0.1, -0.2), Float32Array.of(0.3)];
  const before = src.map((ch) => ch.slice());
  const out = copyPlanar(src);
  assert.ok(out.every((ch) => ch instanceof Float32Array));
  assert.ok(out.every((ch, i) => ch !== src[i] && ch.length === src[i].length));
  out[0][0] = 9;
  assert.deepEqual(src, before);
  assert.throws(() => copyPlanar([]));
  const text = formatLoudness({
    integratedLufs: -14.2, loudnessRangeLu: 6.1, samplePeakMaxDbfs: -1.5,
    truePeakMaxDbtp: -1.1, hasSignal: true,
  });
  for (const bit of ['-14.2', '6.1', '-1.5', '-1.1']) assert.ok(text.includes(bit), text);
  assert.ok(formatLoudness(null).includes('no signal'));
});

test('editEffects needs a browser DOM and valid callbacks', async () => {
  await assert.rejects(() => editEffects({}), /browser DOM/);
});
