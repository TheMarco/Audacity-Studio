'use strict';

const search = document.querySelector('#search');
const statusLine = document.querySelector('aside [role=status]');
const chooser = document.querySelector('.platform-choice');
const buttons = Array.from(chooser.querySelectorAll('[data-show]'));
const entries = Array.from(document.querySelectorAll('aside nav a'), link => ({
  link, section: document.querySelector(link.hash)
}));
const target = () => document.getElementById(location.hash.slice(1));
const targetEdition = el => el?.closest('[data-edition]')?.dataset.edition ||
  el?.closest('[data-exclusive]')?.dataset.exclusive;
let edition;

const readingLine = () => Math.max(110, window.innerHeight * 0.35);
const readingPosition = () => entries.findLast(({section}) =>
  !section.hidden && section.getBoundingClientRect().top <= readingLine());

function updateChapter() {
  const active = readingPosition();
  for (const entry of entries) {
    if (entry === active) entry.link.setAttribute('aria-current', 'location');
    else entry.link.removeAttribute('aria-current');
  }
}

function updateSearch() {
  const query = search.value.trim().toLowerCase();
  let count = 0;
  for (const { link, section, text, available } of entries) {
    const show = available && (text.includes(query) || section.id.includes(query));
    link.hidden = section.hidden = !show;
    if (show) count++;
  }
  statusLine.textContent = !query ? '' : count === 0 ? 'No matching chapters. Try another word or editor.' :
    count === 1 ? '1 matching chapter' : count + ' matching chapters';
  updateChapter();
}

function selectEdition(next) {
  edition = next;
  for (const button of buttons) button.setAttribute('aria-pressed', button.dataset.show === edition);
  for (const entry of entries) {
    const { section } = entry;
    for (const part of section.querySelectorAll('[data-edition]')) {
      part.hidden = edition !== 'both' && part.dataset.edition !== edition;
    }
    const exclusive = section.dataset.exclusive;
    entry.available = !exclusive || edition === 'both' || exclusive === edition;
    // Search the visible instructions even when an earlier query hid the chapter.
    entry.text = [...section.children].filter(el => !el.hidden).map(el => el.textContent)
      .concat(section.dataset.keywords || '').join(' ').toLowerCase().replace(/\s+/g, ' ');
  }
  updateSearch();
}

function navigate() {
  const el = target();
  const url = new URL(location.href);
  const requested = url.searchParams.get('platform');
  const choice = buttons.some(button => button.dataset.show === requested) ? requested : 'both';
  const specific = targetEdition(el);
  // Old bookmarks such as #agent-hub and #desktop must still land on their heading.
  selectEdition(specific && choice !== 'both' ? specific : choice);
  if (choice !== edition) {
    url.searchParams.set('platform', edition);
    history.replaceState(null, '', url);
  }
  if (el?.closest('section[hidden]')) {
    search.value = '';
    updateSearch();
  }
  if (el && el !== search) el.scrollIntoView({behavior:'instant'});
  updateChapter();
}

for (const button of buttons) {
  button.addEventListener('click', () => {
    const next = button.dataset.show;
    if (next === edition) return;
    // Read the current section before reflow. Scroll events can lag behind a direct link.
    const anchor = target();
    // Focusing a sticky button can shift the heading below the viewport center
    // by the space reserved for the platform chooser on small screens.
    const anchorTop = anchor?.getBoundingClientRect().top;
    const nearAnchor = anchorTop >= -60 && anchorTop <= window.innerHeight * 0.55 + chooser.offsetHeight;
    const linked = nearAnchor && !anchor.closest('[hidden]') && anchor.closest('section');
    const current = linked || readingPosition()?.section;
    const topic = linked ? anchor : Array.from(current?.querySelectorAll('h3[id],h4[id]') || [])
      .findLast(el => !el.closest('[hidden]') && el.getBoundingClientRect().top <= readingLine());
    const url = new URL(location.href);
    url.searchParams.set('platform', next);
    selectEdition(next);
    // Keep the reader on the same topic, including the two installation chapters.
    let chapter = topic || current;
    if (topic?.closest('[hidden]') && topic.dataset.counterpart) {
      chapter = document.getElementById(topic.dataset.counterpart);
    } else if (current?.dataset.exclusive && current.hidden) {
      chapter = document.getElementById(next === 'desktop' ? 'desktop' : 'install');
    }
    const follow = chapter && !chapter.closest('[hidden]');
    url.hash = follow ? chapter.id : '';
    history.replaceState(null, '', url);
    if (follow) chapter.scrollIntoView({behavior:'instant'});
    updateChapter();
  });
}
search.addEventListener('input', updateSearch);
search.addEventListener('keydown', event => {
  if (event.key === 'Enter') entries.find(item => !item.link.hidden)?.link.click();
});
chooser.hidden = false;
navigate();
window.addEventListener('hashchange', navigate);
window.addEventListener('resize', updateChapter);
window.addEventListener('scroll', updateChapter, { passive: true });
window.addEventListener('pageshow', updateSearch);
