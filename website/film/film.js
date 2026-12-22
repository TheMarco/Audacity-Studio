'use strict';

const player = document.querySelector('video');
const chapters = document.querySelector('.chapters');
const scenes = [...chapters.querySelectorAll('button')];

function showChapter() {
  let current = scenes[0];
  for (const scene of scenes) {
    if (Number(scene.dataset.time) <= player.currentTime) current = scene;
  }
  if (current.getAttribute('aria-current') === 'true') return;
  for (const scene of scenes) {
    if (scene === current) scene.setAttribute('aria-current', 'true');
    else scene.removeAttribute('aria-current');
  }
}

for (const scene of scenes) {
  scene.addEventListener('click', () => {
    player.currentTime = Number(scene.dataset.time);
    player.play().catch(() => player.focus());
  });
}
player.addEventListener('timeupdate', showChapter);
showChapter();
chapters.hidden = false;
