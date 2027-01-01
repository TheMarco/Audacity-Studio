//! Read-only answers from the editor's own published manual. References have
//! no live targets. Ranking can select text, never synthesize a UI command.
use crate::{rank, MAX_CANDIDATES};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Section {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub keywords: Vec<String>,
    pub passages: Vec<String>,
}

impl Section {
    pub fn valid(&self) -> bool {
        self.id.starts_with("manual.")
            && crate::book::id(&self.id)
            && crate::book::prose(&self.title)
            && self.keywords.iter().all(|p| crate::book::prose(p))
            && (1..=MAX_CANDIDATES).contains(&self.passages.len())
            && self.passages.iter().all(|p| crate::book::prose(p))
    }
}

struct Page {
    heading: Vec<String>,
    labels: Vec<Vec<String>>,
    paragraphs: Vec<Vec<String>>,
    terms: HashSet<String>,
}

pub(crate) struct Index {
    pages: Vec<Page>,
    frequency: HashMap<String, usize>,
}

pub(crate) struct Match {
    pub page: usize,
    pub paragraph: usize,
    pub score: f32,
    pub named: usize,
    pub distinctive: Vec<String>,
    pub exact: bool,
}

pub(crate) fn include(w: &str) -> bool {
    !matches!(
        w,
        "between"
            | "find"
            | "learn"
            | "know"
            | "doing"
            | "trying"
            | "tried"
            | "let"
            | "somewhere"
            | "possible"
            | "able"
            | "any"
            | "into"
            | "your"
            | "give"
            | "tutorial"
            | "step"
            | "steps"
            | "neuralvektor"
            | "neuralchroma"
            | "audacity"
            | "studio"
            | "mac"
            | "macos"
            | "windows"
            | "linux"
            | "thanks"
            | "wanting"
            | "example"
            | "explain"
            | "add"
    )
}

pub(crate) fn words(s: &str) -> Vec<String> {
    rank::tokens(s).into_iter().filter(|w| include(w)).collect()
}

// A common noun or verb alone is weak evidence. A named tool or a phrase
// within a single passage is much stronger than scattered words on a page.
fn general(w: &str) -> bool {
    matches!(
        w,
        "change"
            | "create"
            | "new"
            | "file"
            | "project"
            | "picture"
            | "image"
            | "photo"
            | "audio"
            | "sound"
            | "video"
            | "draw"
            | "edit"
            | "select"
            | "apply"
            | "open"
            | "save"
            | "export"
            | "import"
            | "tool"
            | "mode"
            | "window"
            | "panel"
            | "layer"
            | "track"
            | "clip"
            | "shape"
            | "object"
            | "color"
            | "remove"
            | "put"
            | "turn"
            | "page"
            | "move"
            | "set"
            | "play"
            | "record"
            | "right"
            | "left"
            | "off"
            | "up"
            | "all"
            | "out"
            | "down"
            | "see"
            | "more"
            | "only"
            | "one"
            | "click"
            | "text"
            | "other"
            | "editors"
            | "at"
            | "by"
            | "not"
            | "isnt"
    )
}

impl Index {
    pub fn build(sections: &[Section]) -> Self {
        let mut frequency = HashMap::new();
        let pages = sections
            .iter()
            .map(|s| {
                let heading = words(&s.title);
                let labels: Vec<_> = s
                    .keywords
                    .iter()
                    .map(|k| words(k))
                    .filter(|t| !t.is_empty())
                    .collect();
                let paragraphs: Vec<_> = s.passages.iter().map(|p| words(p)).collect();
                let terms = heading
                    .iter()
                    .chain(labels.iter().flatten())
                    .chain(paragraphs.iter().flatten())
                    .cloned()
                    .collect::<HashSet<_>>();
                for term in &terms {
                    *frequency.entry(term.clone()).or_default() += 1;
                }
                Page {
                    heading,
                    labels,
                    paragraphs,
                    terms,
                }
            })
            .collect();
        Self { pages, frequency }
    }

    pub fn knows(&self, word: &str) -> bool {
        self.frequency.contains_key(word)
    }

    pub fn find(&self, text: &str) -> Vec<Match> {
        if self.pages.is_empty() {
            return Vec::new();
        }
        let mut query = words(text);
        let mut seen = HashSet::new();
        query.retain(|t| seen.insert(t.clone()));
        if query.is_empty() || query.len() > 40 {
            return Vec::new();
        }
        for token in &mut query {
            if rank::correctable(token) && !self.frequency.contains_key(token) && !general(token) {
                let mut nearby = self
                    .frequency
                    .keys()
                    .filter(|term| term.len() >= 5 && !general(term) && rank::near(token, term));
                if let (Some(one), None) = (nearby.next(), nearby.next()) {
                    token.clone_from(one)
                }
            }
        }
        let mut results = Vec::new();
        for (page, entry) in self.pages.iter().enumerate() {
            let exact = entry
                .labels
                .iter()
                .chain([&entry.heading])
                .any(|label| *label == query);
            let matched = query.iter().filter(|w| entry.terms.contains(*w)).count();
            if matched == 0 || (!exact && matched * 2 < query.len()) {
                continue;
            }
            let phrase = entry
                .labels
                .iter()
                .chain([&entry.heading])
                .any(|label| label.len() > 1 && rank::phrase(&query, label));
            let mut best = None;
            for (paragraph, body) in entry.paragraphs.iter().enumerate() {
                let mut score = 0.;
                let mut named = 0;
                let mut local = 0;
                let mut specific = false;
                let mut names = Vec::new();
                let mut unique = false;
                for term in &query {
                    let Some(&freq) = self.frequency.get(term) else {
                        continue;
                    };
                    let title = entry.heading.contains(term);
                    let alias = entry.labels.iter().any(|k| k.contains(term));
                    let tf = body.iter().filter(|w| *w == term).count();
                    if tf == 0 && !title && !alias {
                        continue;
                    }
                    named += usize::from(title || alias);
                    local += usize::from(tf > 0);
                    let distinctive = !general(term) && (term.len() > 2 || title || alias);
                    specific |= distinctive;
                    if distinctive && (title || alias) {
                        names.push(term.clone());
                    }
                    unique |=
                        distinctive && (title || alias || freq * 4 <= self.pages.len().max(4));
                    let idf = ((self.pages.len() as f32 + 1.) / (freq as f32 + 0.5)).ln();
                    let norm = 0.5 + 0.5 * body.len() as f32 / 36.;
                    let weight = if distinctive { 1.0 } else { 0.35 };
                    score +=
                        weight * (0.45 + idf) * rank::term_score(tf as f32, norm, title, alias);
                }
                let consecutive = query.len() >= 2 && rank::phrase(body, &query);
                let weak = !specific
                    || (local < 2 && named < 2 && !unique)
                    || (named == 0 && local * 3 < query.len() * 2)
                    || (matched == 1
                        && query.len() > 1
                        && !query.iter().all(|w| general(w) || entry.terms.contains(w)));
                if weak && !exact && !phrase && !consecutive {
                    continue;
                }
                score += if exact {
                    12.
                } else if phrase {
                    5.
                } else {
                    0.
                };
                score += if consecutive { 5. } else { 0. };
                score += local as f32 * 1.8 + names.len() as f32 * 3.0;
                if best.as_ref().is_none_or(|prev: &Match| score > prev.score) {
                    best = Some(Match {
                        page,
                        paragraph,
                        score,
                        named,
                        distinctive: names,
                        exact,
                    });
                }
            }
            if let Some(hit) = best {
                results.push(hit)
            }
        }
        results.sort_by(|a, b| b.score.total_cmp(&a.score));
        results.truncate(3);
        results
    }
}
