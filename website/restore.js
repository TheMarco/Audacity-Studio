'use strict';

(() => {
  const demo = document.querySelector('.comparison');
  const waves = demo.querySelector('.compare-waves');
  const player = demo.querySelector('.compare-player');
  const versions = [...waves.querySelectorAll('button')];
  const play = player.querySelector('button');
  const progress = player.querySelector('progress');
  const status = demo.querySelector('[role=status]');
  let context, tracks, loading, frame, started;
  let active = 0, offset = 0;
  let sources = [];

  async function load(button) {
    const response = await fetch(button.dataset.audio);
    if (!response.ok) throw new Error('Missing audio');
    const buffer = await context.decodeAudioData(await response.arrayBuffer());
    // Match RMS on the two mono excerpts. Keep the downloadable originals untouched.
    const samples = buffer.getChannelData(0);
    let power = 0;
    for (const value of samples) power += value * value;
    const gain = context.createGain();
    gain.connect(context.destination);
    return {buffer, gain, level: 0.10 / Math.sqrt(power / samples.length)};
  }

  function mix() {
    tracks.forEach(({gain, level}, i) => {
      gain.gain.setTargetAtTime(i === active ? level : 0, context.currentTime, 0.004);
    });
  }

  versions.forEach((button, i) => button.addEventListener('click', () => {
    active = i;
    versions.forEach((version, j) => version.setAttribute('aria-pressed', i === j));
    if (sources.length) mix();
  }));

  function tick() {
    progress.value = context.currentTime - started;
    frame = requestAnimationFrame(tick);
  }

  function stop(pause = false) {
    loading = null;
    cancelAnimationFrame(frame);
    offset = pause && sources.length ? Math.max(0, context.currentTime - started) : 0;
    if (offset >= progress.max) offset = 0;
    progress.value = offset;
    for (const source of sources) {
      source.onended = null;
      source.stop();
      source.disconnect();
    }
    sources = [];
    play.setAttribute('aria-label', 'Play comparison');
    play.querySelector('use').setAttribute('href', '#play');
    status.textContent = '';
  }

  async function start() {
    const request = loading = {};
    status.textContent = tracks ? '' : 'Loading audio…';
    play.setAttribute('aria-label', 'Pause comparison');
    play.querySelector('use').setAttribute('href', '#pause');
    try {
      context ??= new AudioContext();
      await context.resume();
      if (loading !== request) return;
      const ready = tracks || await Promise.all(versions.map(load));
      if (loading !== request) return;
      tracks = ready;
      status.textContent = '';
      progress.max = tracks[0].buffer.duration;
      // A shared clock lets the listener switch mid-note without moving in time.
      const when = context.currentTime + 0.02;
      started = when - offset;
      for (const [i, {buffer, gain, level}] of tracks.entries()) {
        gain.gain.cancelScheduledValues(context.currentTime);
        gain.gain.setValueAtTime(i === active ? level : 0, context.currentTime);
        const source = context.createBufferSource();
        source.buffer = buffer;
        source.connect(gain);
        source.start(when, offset);
        sources.push(source);
      }
      sources[0].onended = () => stop();
      loading = null;
      tick();
    } catch {
      if (loading !== request) return;
      stop();
      status.textContent = 'Couldn’t play the comparison. Check your connection and allow audio, then try again.';
    }
  }

  play.addEventListener('click', () => loading || sources.length ? stop(true) : start());
  document.querySelector('[data-demo]').addEventListener('click', () => stop());
  document.addEventListener('visibilitychange', () => {
    if (document.hidden && (loading || sources.length)) stop(true);
  });
  window.addEventListener('pagehide', () => stop());
  waves.hidden = player.hidden = false;
})();
