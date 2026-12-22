'use strict';

// Original eight-bar loop. Render the three stems once, on the first user gesture.
(() => {
  const dialog = document.querySelector('.demo');
  const play = dialog.querySelector('#playback');
  const seek = dialog.querySelector('#seek');
  const stems = dialog.querySelector('#stems');
  const duration = Number(seek.max);
  const sampleRate = 24000;
  const tracks = [
    { name: 'Keys', color: '#61dfd2' },
    { name: 'Drums', color: '#78acff' },
    { name: 'Bass', color: '#ffbc69' }
  ];
  let context, origin, animation;
  let offset = 0, running = false;

  function compose() {
    const [keys, drums, bass] = tracks.map(track => {
      track.buffer = context.createBuffer(1, duration * sampleRate, sampleRate);
      return track.buffer.getChannelData(0);
    });
    const { sin, exp, PI } = Math;
    const phase = note => 2 * PI * 440 * 2 ** ((note - 69) / 12);
    // Wrap note tails into bar one so the loop boundary stays continuous.
    function note(data, start, length, sound) {
      const first = Math.round(start * sampleRate);
      const count = Math.round(length * sampleRate);
      for (let i = 0; i < count; i++) {
        const fade = Math.min(1, i / 70, (count - i) / 450);
        data[(first + i) % data.length] += sound(i / sampleRate) * fade;
      }
    }
    const chords = [[38,53,57,60,64],[34,53,57,60,62],[41,53,57,60,67],[36,52,55,59,62]];
    const melody = [72,69,65,64,67,65,69,67,72,76,77,72,71,67,64,67];
    let seed = 12345;
    function noise() {
      seed = (1664525 * seed + 1013904223) >>> 0;
      return seed / 2147483648 - 1;
    }
    function piano(start, midi, level) {
      const w = phase(midi);
      note(keys, start, 2.25, t => level * exp(-2.6*t) *
        (sin(w*t + 0.46*exp(-7*t)*sin(2*w*t)) + 0.35*sin(1.003*w*t)));
    }
    for (let bar = 0; bar < 8; bar++) {
      const at = bar * 2;
      const [root, ...chord] = chords[bar % 4];
      chord.forEach((pitch, i) => {
        piano(at + i * 0.018, pitch, 0.038);
        piano(at + 0.77 + i * 0.012, pitch, 0.023);
      });
      for (let i = 0; i < 2; i++) {
        const when = at + (i ? 1.52 : 0.25);
        piano(when, melody[bar * 2 + i], 0.052);
        piano(when + 0.375, melody[bar * 2 + i], 0.016);
      }
      for (const beat of [0,0.75,1.25,1.75]) {
        const w = phase(root + (beat === 1.75 ? 7 : 0));
        note(bass, at + beat, beat === 0 ? 0.69 : 0.24, t =>
          0.15 * exp(-3.4*t) * (sin(w*t) + 0.25*sin(2*w*t)));
      }
      for (const beat of [0,1,1.75]) {
        note(drums, at + beat, 0.32, t => 0.27 * exp(-15*t) * sin(310*t + 12*(1-exp(-58*t))));
      }
      for (const beat of [0.5,1.5]) {
        note(drums, at + beat, 0.19, t => 0.13 * exp(-24*t) * (noise() + 0.45*sin(1170*t)));
      }
      for (let i = 0; i < 8; i++) {
        let last = 0;
        note(drums, at + i/4 + (i%2)*0.012, 0.11, t => {
          const next = noise(), high = next - last;
          last = next;
          return high * (i%2 ? 0.045 : 0.018) * exp(-42*t);
        });
      }
    }
  }

  function createStrip(track) {
    const row = document.createElement('div');
    row.className = 'stem';
    row.style.setProperty('--tint', track.color);
    row.innerHTML = '<div><button aria-pressed="false">' + track.name +
      '<span>Mute</span></button><input type="range" min="0" max="100" value="80"></div>' +
      '<figure><canvas width="1100" height="160" aria-hidden="true"></canvas></figure>';
    stems.append(row);
    track.mute = row.querySelector('button');
    track.volume = row.querySelector('input');
    track.volume.setAttribute('aria-label', track.name + ' volume');
    track.mute.setAttribute('aria-label', 'Mute ' + track.name);
    track.gain = context.createGain();
    track.gain.connect(context.destination);
    track.adjust = () => {
      const muted = track.mute.getAttribute('aria-pressed') === 'true';
      track.mute.querySelector('span').textContent = muted ? 'Muted' : 'Mute';
      track.gain.gain.setTargetAtTime(muted ? 0 : track.volume.valueAsNumber / 100, context.currentTime, 0.009);
    };
    track.mute.onclick = () => {
      track.mute.setAttribute('aria-pressed', String(track.mute.getAttribute('aria-pressed') !== 'true'));
      track.adjust();
    };
    track.volume.oninput = track.adjust;
    track.adjust();
    const canvas = row.querySelector('canvas');
    const pen = canvas.getContext('2d');
    const samples = track.buffer.getChannelData(0);
    pen.fillStyle = track.color;
    for (let x = 0; x < canvas.width; x++) {
      let peak = 0;
      for (let i = Math.floor(x * samples.length / canvas.width); i < (x+1) * samples.length / canvas.width; i++) {
        peak = Math.max(peak, Math.abs(samples[i]));
      }
      const height = Math.min(78, 1 + peak * 300);
      pen.fillRect(x, 80 - height, 1, height * 2);
    }
  }

  function position() {
    return running ? Math.max(0, context.currentTime - origin) % duration : offset;
  }
  function paint() {
    const now = position();
    seek.value = now;
    const time = '0:' + String(Math.floor(now)).padStart(2,'0');
    dialog.querySelector('time').textContent = time;
    seek.setAttribute('aria-valuetext', time);
    stems.style.setProperty('--playhead', now / duration * 100 + '%');
    if (running) animation = requestAnimationFrame(paint);
  }
  function stop() {
    if (!running) return;
    offset = position();
    running = false;
    cancelAnimationFrame(animation);
    for (const track of tracks) {
      track.source.stop();
      track.source.disconnect();
    }
    play.setAttribute('aria-label', 'Play');
    play.querySelector('use').setAttribute('href', '#play');
  }
  function start() {
    const when = context.currentTime + 0.012;
    origin = when - offset;
    for (const track of tracks) {
      const source = context.createBufferSource();
      source.buffer = track.buffer;
      source.loop = true;
      source.connect(track.gain);
      source.start(when, offset);
      track.source = source;
    }
    running = true;
    play.setAttribute('aria-label', 'Pause');
    play.querySelector('use').setAttribute('href', '#pause');
    paint();
  }
  function resetMix() {
    for (const track of tracks) {
      track.mute.setAttribute('aria-pressed', 'false');
      track.volume.value = 80;
      track.adjust();
    }
  }
  dialog.querySelector('#reset-mix').onclick = resetMix;
  play.onclick = () => running ? stop() : start();
  seek.oninput = () => {
    const resume = running;
    stop();
    offset = seek.valueAsNumber % duration;
    if (resume) start();
    else paint();
  };
  dialog.addEventListener('close', () => {
    stop();
    offset = 0;
    paint();
    if (context) context.suspend();
  });
  document.querySelector('[data-demo]').onclick = async () => {
    dialog.showModal();
    try {
      if (!context) {
        context = new AudioContext();
        compose();
        tracks.forEach(createStrip);
      }
      await context.resume();
      if (dialog.open && !running) start();
    } catch {
      dialog.querySelector('.transport').hidden = true;
      stems.hidden = true;
      dialog.querySelector('[role=status]').textContent = 'Audio is unavailable. Allow sound in your browser, then reload and try again.';
    }
  };
})();
