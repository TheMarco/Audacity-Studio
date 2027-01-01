// Adapted from OVP Studio's search.rs (GPL-3.0-or-later).
pub fn phrase(text: &[String], pattern: &[String]) -> bool {
    !pattern.is_empty() && text.windows(pattern.len()).any(|part| part == pattern)
}

/// Correct only unambiguous one-character typos in longer terms. This leaves
/// short names such as MCC and SCC distinct.
pub fn near(a: &str, b: &str) -> bool {
    let (a, b) = if a.len() <= b.len() {
        (a.as_bytes(), b.as_bytes())
    } else {
        (b.as_bytes(), a.as_bytes())
    };
    if b.len() - a.len() > 1 || !a.is_ascii() || !b.is_ascii() {
        return false;
    }
    let i = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    if i == a.len() {
        return true;
    }
    if a.len() != b.len() {
        return a[i..] == b[i + 1..];
    }
    a[i + 1..] == b[i + 1..]
        || (i + 1 < a.len() && a[i] == b[i + 1] && a[i + 1] == b[i] && a[i + 2..] == b[i + 2..])
}

/// BM25 contribution with additional weights for authored vocabulary.
pub fn term_score(tf: f32, normalizer: f32, title: bool, alias: bool) -> f32 {
    2.2 * tf / (tf + 1.2 * normalizer)
        + if title { 1.25 } else { 0. }
        + if alias { 1.35 } else { 0. }
}

use crate::book::{Step, Topic};
use std::collections::{HashMap, HashSet};

fn tokens(text: &str) -> Vec<String> {
    text.to_lowercase()
        .replace(['’', '\''], "")
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| {
            !s.is_empty()
                && !matches!(
                    *s,
                    "how"
                        | "does"
                        | "do"
                        | "can"
                        | "could"
                        | "would"
                        | "you"
                        | "i"
                        | "am"
                        | "im"
                        | "what"
                        | "whats"
                        | "where"
                        | "is"
                        | "are"
                        | "a"
                        | "an"
                        | "the"
                        | "my"
                        | "it"
                        | "of"
                        | "on"
                        | "in"
                        | "and"
                        | "to"
                        | "for"
                        | "with"
                        | "help"
                        | "please"
                        | "me"
                        | "want"
                        | "need"
                        | "this"
                        | "that"
                        | "tell"
                        | "show"
                        | "use"
                        | "get"
                        | "make"
                        | "about"
                        | "just"
                        | "some"
                        | "something"
                        | "like"
                        | "there"
                        | "have"
                        | "change"
                        | "button"
                        | "menu"
                        | "why"
                        | "using"
                        | "try"
                        | "work"
                )
        })
        .map(str::to_owned)
        .collect()
}

struct Entry {
    title: Vec<String>,
    names: Vec<Vec<String>>,
    counts: HashMap<String, usize>,
    length: usize,
}

pub(crate) struct Index {
    entries: Vec<Entry>,
    df: HashMap<String, usize>,
    names: HashSet<String>,
    mean: f32,
}

impl Index {
    pub fn build(topics: &[Topic]) -> Self {
        let mut df = HashMap::new();
        let mut names = HashSet::new();
        let mut total = 0;
        let mut entries = vec![];
        for topic in topics {
            let title = tokens(&topic.title);
            let tags: Vec<_> = topic
                .phrases
                .iter()
                .chain(topic.glossary.keys())
                .map(|s| tokens(s))
                .filter(|t| !t.is_empty())
                .collect();
            let body = tokens(&topic.summary)
                .into_iter()
                .chain(topic.steps.iter().flat_map(|s| tokens(&s.passage())));
            let mut counts = HashMap::new();
            let mut length = 0;
            for word in body {
                *counts.entry(word).or_default() += 1;
                length += 1;
            }
            total += length;
            let labels = title.iter().chain(tags.iter().flatten());
            names.extend(labels.clone().cloned());
            for word in labels.chain(counts.keys()).collect::<HashSet<_>>() {
                *df.entry(word.clone()).or_default() += 1;
            }
            entries.push(Entry {
                title,
                names: tags,
                counts,
                length,
            });
        }
        Self {
            entries,
            names,
            df,
            mean: (total as f32 / topics.len() as f32).max(1.),
        }
    }

    /// Require evidence from the topic heading, glossary or vocabulary. A
    /// casual mention in a procedure can refine the order but never win alone.
    pub fn find(&self, text: &str) -> Vec<usize> {
        let mut query = tokens(text);
        if query.is_empty() {
            return vec![];
        }
        for word in &mut query {
            if word.len() >= 5 && !self.names.contains(word) {
                let mut close = self.names.iter().filter(|w| w.len() >= 5 && near(w, word));
                if let (Some(candidate), None) = (close.next(), close.next()) {
                    word.clone_from(candidate);
                }
            }
        }
        let mut seen = HashSet::new();
        let terms: Vec<_> = query.iter().filter(|w| seen.insert(*w)).collect();
        let mut scores = vec![];
        for (i, entry) in self.entries.iter().enumerate() {
            let mut hits = 0;
            let mut score = 0.;
            let norm = 0.35 + 0.65 * entry.length as f32 / self.mean;
            let labels = entry.names.iter().chain([&entry.title]);
            let exact = labels
                .clone()
                .any(|label| !label.is_empty() && query == *label);
            let span = labels
                .filter(|tag| phrase(&query, tag))
                .map(Vec::len)
                .max()
                .unwrap_or(0);
            for &term in &terms {
                let title = entry.title.contains(term);
                let alias = entry.names.iter().any(|tag| tag.contains(term));
                if title || alias {
                    hits += 1;
                }
                let tf = *entry.counts.get(term).unwrap_or(&0) as f32;
                if let Some(df) = self.df.get(term) {
                    let idf = ((self.entries.len() as f32 + 1.) / (*df as f32 + 0.5)).ln();
                    score += idf * term_score(tf, norm, title, alias);
                }
            }
            if hits == 0
                || (hits == 1 && span == 0 && terms.len() > 1)
                || (hits * 3 < terms.len() && span < 2)
            {
                continue;
            }
            score += 2. * span as f32 + if exact { 10. } else { 0. };
            scores.push((i, score));
        }
        scores.sort_by(|a, b| b.1.total_cmp(&a.1));
        scores.into_iter().map(|s| s.0).take(3).collect()
    }
}

pub(crate) fn focus(steps: &[Step], text: &str) -> usize {
    let query = tokens(text);
    let mut best = (0, 0);
    for (i, step) in steps.iter().enumerate() {
        let title = tokens(&step.label);
        let words = tokens(&step.passage());
        let score = query.iter().filter(|w| title.contains(w)).count() * 2
            + query.iter().filter(|w| words.contains(w)).count();
        if score > best.0 {
            best = (score, i);
        }
    }
    best.1
}

pub(crate) fn definition<'a>(topic: &'a Topic, text: &str) -> Option<&'a str> {
    let words = tokens(text);
    topic
        .glossary
        .iter()
        .filter(|(term, _)| phrase(&words, &tokens(term)))
        .max_by_key(|(term, _)| term.len())
        .map(|(_, v)| v.as_str())
}
