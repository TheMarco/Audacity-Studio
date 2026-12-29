'use strict';

const toggle = document.querySelector('.toggle');
const menu = document.querySelector('#navigation');
const content = document.querySelectorAll('main, footer');
function setMenu(open) {
  document.body.classList.toggle('menu-open', open);
  toggle.setAttribute('aria-expanded', String(open));
  toggle.setAttribute('aria-label', open ? 'Close menu' : 'Open menu');
  for (const section of content) section.inert = open;
  if (open) menu.querySelector('a').focus();
}
toggle.addEventListener('click', () => setMenu(!document.body.classList.contains('menu-open')));
document.querySelector('.site-nav').addEventListener('click', event => {
  if (event.target.closest('a')) setMenu(false);
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && document.body.classList.contains('menu-open')) {
    setMenu(false);
    toggle.focus();
  }
});
matchMedia('(max-width:760px)').addEventListener('change', () => setMenu(false));

for (const gallery of document.querySelectorAll('[data-gallery]')) {
  const screen = gallery.querySelector('.screen');
  const image = screen.querySelector('img');
  const options = gallery.querySelectorAll('[data-image]');
  for (const button of options) {
    button.addEventListener('click', () => {
      const item = button.dataset;
      for (const choice of options) choice.setAttribute('aria-pressed', String(choice === button));
      image.src = 'assets/screens/' + item.image + '.webp';
      image.alt = item.alt;
      screen.setAttribute('aria-label', 'Enlarge ' + button.innerText + ' screenshot');
      gallery.querySelector('h3').textContent = item.title;
      gallery.querySelector('.caption p').textContent = item.copy;
      if (item.guide) {
        const guide = gallery.querySelector('[data-chapter]');
        guide.href = item.guide;
        guide.firstChild.textContent = 'Open the ' + item.edition + ' guide ';
        gallery.querySelector('[data-editor]').textContent = item.edition;
      }
    });
  }
}

// Keep the descriptions and guide links readable without JavaScript.
const tour = document.querySelector('.audio-tour');
if (tour) {
  const topics = tour.querySelector('.choices');
  const panels = tour.querySelectorAll('[data-topic]');
  const platforms = tour.querySelectorAll('[data-platform]');
  const preview = tour.querySelector('.audio-preview');
  const image = preview.querySelector('img');
  let active = panels[0];
  let platform = platforms[0];

  function showTool() {
    const edition = platform.dataset.platform;
    for (const choice of platforms) choice.setAttribute('aria-pressed', String(choice === platform));
    panels.forEach((panel, index) => {
      const current = panel === active;
      topics.children[index].setAttribute('aria-pressed', String(current));
      panel.setAttribute('aria-hidden', String(!current));
    });
    const guide = active.querySelector('a');
    guide.search = '?platform=' + edition;
    image.src = 'assets/screens/audio-' + edition + '-' + active.dataset[edition] + '.webp';
    preview.href = image.src;
    image.alt = platform.textContent + ' · ' + active.dataset.alt;
    preview.setAttribute('aria-label', 'Enlarge ' + active.querySelector('h3').textContent + ' on ' + platform.textContent);
  }

  for (const panel of panels) {
    const choice = document.createElement('button');
    choice.type = 'button';
    choice.textContent = panel.dataset.topic;
    choice.addEventListener('click', () => {
      active = panel;
      showTool();
    });
    topics.append(choice);
  }
  for (const choice of platforms) {
    choice.addEventListener('click', () => {
      platform = choice;
      showTool();
    });
  }
  showTool();
  topics.hidden = false;
  tour.querySelector('.audio-platform').hidden = false;
}

for (const dialog of document.querySelectorAll('dialog')) {
  dialog.querySelector('.dismiss').addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', event => {
    if (event.target !== dialog) return;
    const rect = dialog.getBoundingClientRect();
    if (event.clientX < rect.left || event.clientX > rect.right ||
        event.clientY < rect.top || event.clientY > rect.bottom) dialog.close();
  });
}

const viewer = document.querySelector('.viewer');
const full = viewer.querySelector('.full-image');
for (const trigger of document.querySelectorAll('[data-full]')) {
  trigger.addEventListener('click', event => {
    if (trigger.href && (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || !viewer.showModal)) return;
    event.preventDefault();
    const img = trigger.querySelector('img');
    full.firstElementChild.src = img.src;
    full.firstElementChild.alt = img.alt;
    full.classList.remove('expanded');
    full.setAttribute('aria-label', 'Zoom in');
    viewer.showModal();
  });
}
full.addEventListener('click', event => {
  const rect = full.getBoundingClientRect();
  const x = event.detail ? (event.clientX - rect.left) / rect.width : 0.5;
  const y = event.detail ? (event.clientY - rect.top) / rect.height : 0.5;
  const expanded = full.classList.toggle('expanded');
  full.setAttribute('aria-label', expanded ? 'Zoom out' : 'Zoom in');
  viewer.scrollLeft = x * full.offsetWidth - viewer.clientWidth / 2;
  viewer.scrollTop = y * full.offsetHeight - viewer.clientHeight / 2;
});
