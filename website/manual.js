'use strict';

const search = document.querySelector('#search');
const statusLine = document.querySelector('aside [role=status]');
const entries = Array.from(document.querySelectorAll('aside nav a'), link => {
  const section = document.querySelector(link.hash);
  return { link, section, text: section.innerText.toLowerCase() };
});
function updateSearch() {
  const query = search.value.trim().toLowerCase();
  let count = 0;
  for (const { link, section, text } of entries) {
    const show = text.includes(query) || section.id.includes(query);
    link.hidden = section.hidden = !show;
    if (show) count++;
  }
  statusLine.textContent = !query ? '' : count === 0 ? 'No matching chapters. Try another word.' :
    count === 1 ? '1 matching chapter' : count + ' matching chapters';
  updateChapter();
}
function updateChapter() {
  let active;
  for (const { section, link } of entries) {
    link.removeAttribute('aria-current');
    if (!section.hidden && section.getBoundingClientRect().top < window.innerHeight * 0.35) active = link;
  }
  if (active) active.setAttribute('aria-current','location');
}
search.addEventListener('input', updateSearch);
search.addEventListener('keydown', event => {
  if (event.key === 'Enter') entries.find(item => !item.link.hidden)?.link.click();
});
window.addEventListener('hashchange', () => {
  const target = document.getElementById(location.hash.slice(1));
  // A new query can arrive before the previous anchor navigation finishes.
  if (target?.hidden && document.activeElement !== search) {
    search.value = '';
    updateSearch();
    target.scrollIntoView();
  }
});
window.addEventListener('scroll', updateChapter, { passive: true });
window.addEventListener('pageshow', updateSearch);
