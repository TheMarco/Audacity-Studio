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

/// These common editor words are also one edit apart. Rewriting “voice”
/// to “noise” or “black” to “blank” reverses the meaning of a question.
pub(crate) fn correctable(word: &str) -> bool {
    word.len() >= 5
        && !matches!(
            word,
            "black" | "blank" | "white" | "right" | "light" | "noise" | "voice"
        )
}

/// BM25 contribution with additional weights for authored vocabulary.
pub fn term_score(tf: f32, normalizer: f32, title: bool, alias: bool) -> f32 {
    2.2 * tf / (tf + 1.2 * normalizer)
        + if title { 1.25 } else { 0. }
        + if alias { 1.35 } else { 0. }
}

use crate::book::{Step, Topic};
use std::collections::{HashMap, HashSet};

// Normalize only the forms we can safely collapse in an editor. Generic stemming
// can turn "recording" (a file) into "record" (a microphone), or "layers" into
// a verb. Keep directions, negatives and timing words such as "without".
fn root(word: &str) -> &str {
    match word {
        "colour" | "colors" | "colours" => "color",
        "pictures" => "picture",
        "images" => "image",
        "photos" => "photo",
        "files" => "file",
        "projects" => "project",
        "edges" => "edge",
        "corners" => "corner",
        "shapes" => "shape",
        "circles" => "circle",
        "objects" => "object",
        "points" => "point",
        "lines" => "line",
        "curves" => "curve",
        "fills" => "fill",
        "vectors" => "vector",
        "nodes" => "node",
        "guides" => "guide",
        "snapping" => "snap",
        "rounded" | "rounding" => "round",
        "stems" => "stem",
        "panels" => "panel",
        "arrows" => "arrow",
        "buses" => "bus",
        "layers" => "layer",
        "patterns" => "pattern",
        "stars" => "star",
        "modes" => "mode",
        "normalise" | "normalising" | "normalizing" | "normalization" => "normalize",
        "automate" | "automating" => "automation",
        "adjusting" | "adjusted" => "adjust",
        "crossfades" | "crossfading" => "crossfade",
        "gradients" => "gradient",
        "bézier" | "beziers" | "béziers" => "bezier",
        "handles" => "handle",
        "anchors" => "anchor",
        "paths" => "path",
        "stops" => "stop",
        "fades" | "fading" | "faded" => "fade",
        "rotating" | "rotated" | "rotates" => "rotate",
        "masks" => "mask",
        "brushes" => "brush",
        "filters" => "filter",
        "effects" => "effect",
        "fonts" => "font",
        "swatches" => "swatch",
        "artboards" => "artboard",
        "tracks" => "track",
        "clips" => "clip",
        "recordings" => "recording",
        "sentences" => "sentence",
        "words" => "word",
        "voices" => "voice",
        "looks" | "looking" => "look",
        "plays" | "playing" | "played" => "play",
        "zoomed" | "zooming" => "zoom",
        "editing" | "edited" => "edit",
        "imported" | "importing" => "import",
        "exported" | "exporting" => "export",
        "keeps" | "keeping" | "kept" => "keep",
        "accidentally" => "accident",
        "saving" | "saved" => "save",
        "vectorise" | "vectorizing" => "vectorize",
        "jpg" => "jpeg",
        "grey" => "gray",
        "cannot" => "cant",
        _ => word,
    }
}

pub(crate) fn tokens(text: &str) -> Vec<String> {
    // “From scratch” is an idiom. “A scratch on a photo” is a defect.
    text.to_lowercase()
        .replace("from scratch", "fromscratch")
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
                        | "button"
                        | "menu"
                        | "why"
                        | "using"
                        | "try"
                        | "should"
                        | "did"
                        | "ive"
                        | "we"
                        | "us"
                        | "our"
                        | "its"
                        | "thats"
                        | "they"
                        | "them"
                        | "these"
                        | "those"
                        | "which"
                        | "really"
                        | "thing"
                        | "things"
                        | "way"
                        | "bit"
                        | "little"
                        | "from"
                        | "work"
                )
        })
        .map(|s| root(s).to_owned())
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

    /// Prefer the guided version of a task. A named manual topic wins when
    /// it covers specific vocabulary missing from the walkthrough, such as
    /// “stems” in “split stems” or “mesh” in “mesh gradient”.
    pub fn prefer_reference(
        &self,
        index: usize,
        text: &str,
        best: &crate::reference::Match,
    ) -> bool {
        let entry = &self.entries[index];
        let query = tokens(text);
        let mut labels = entry.names.iter().chain([&entry.title]);
        let normalized = crate::reference::words(text);
        if labels.clone().any(|label| {
            *label == query
                || (query.len() == 1 && *label == best.distinctive)
                || (!normalized.is_empty()
                    && label
                        .iter()
                        .filter(|w| crate::reference::include(w))
                        .eq(normalized.iter()))
        }) {
            return false;
        }
        let extra = best
            .distinctive
            .iter()
            .any(|term| !labels.clone().any(|label| label.contains(term)));
        let all_named = query
            .iter()
            .collect::<HashSet<_>>()
            .into_iter()
            .filter(|term| labels.clone().any(|name| name.contains(term)))
            .count();
        let full_phrase = labels.any(|label| label.len() > 1 && phrase(&query, label));
        best.exact
            || (extra
                && (best.named > all_named
                    || !full_phrase && all_named < 2 && best.named >= all_named))
    }

    /// Require evidence from the topic heading, glossary or vocabulary. A
    /// casual mention in a procedure can refine the order but never win alone.
    pub fn find(&self, text: &str, manual: &crate::reference::Index) -> Vec<usize> {
        let mut query = tokens(text);
        if query.is_empty() {
            return vec![];
        }
        for word in &mut query {
            // An ordinary word that already occurs in the manual is stronger
            // evidence than edit distance. In particular "black" isn't "blank".
            if correctable(word) && !self.df.contains_key(word) && !manual.knows(word) {
                let mut close = self.names.iter().filter(|w| w.len() >= 5 && near(w, word));
                if let (Some(candidate), None) = (close.next(), close.next()) {
                    word.clone_from(candidate);
                }
            }
        }
        // The person opening a file may be the recipient. “Make a PDF
        // my printer can open” and “open the PDF my printer sent” point
        // in opposite directions. Keep the order before removing filler.
        let words = text.to_lowercase().replace(['’', '\''], "");
        let words: Vec<_> = words
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| !s.is_empty())
            .collect();
        let opening = words
            .iter()
            .rposition(|w| matches!(*w, "open" | "load" | "import"));
        let output = words.iter().rposition(|w| {
            matches!(
                *w,
                "send" | "share" | "save" | "export" | "convert" | "render"
            )
        });
        let recipient = opening.is_some_and(|i| {
            let before = &words[..i];
            let third_person = matches!(
                before,
                [
                    ..,
                    "recipient"
                        | "printer"
                        | "friend"
                        | "client"
                        | "others"
                        | "they"
                        | "someone"
                        | "anyone"
                        | "else",
                    "can" | "cant" | "cannot" | "could" | "to"
                ]
            );
            third_person
                || (!matches!(before.last(), Some(&"i" | &"we"))
                    && before.iter().any(|w| {
                        matches!(
                            *w,
                            "make"
                                | "create"
                                | "send"
                                | "share"
                                | "save"
                                | "export"
                                | "render"
                                | "convert"
                        )
                    }))
        });
        let wants_input = opening > output && !recipient;
        // "Save an edited PDF" describes an output. "Edit a PDF" alone
        // describes input. Conversion can mean either, so leave it to ranking.
        let wants_output =
            recipient || (opening.is_none() && output.is_some_and(|i| words[i] != "convert"));
        let mut seen = HashSet::new();
        let terms: Vec<_> = query.iter().filter(|w| seen.insert(*w)).collect();
        let unknown = terms.iter().filter(|w| !self.df.contains_key(**w)).count();
        let mut scores = vec![];
        for (i, entry) in self.entries.iter().enumerate() {
            if (wants_input && entry.title.iter().any(|w| w == "export"))
                || (wants_output && entry.title.iter().any(|w| w == "import" || w == "open"))
            {
                continue;
            }
            let mut hits = 0;
            let mut score = 0.;
            let norm = 0.35 + 0.65 * entry.length as f32 / self.mean;
            let labels = entry.names.iter().chain([&entry.title]);
            let exact = labels
                .clone()
                .any(|label| !label.is_empty() && query == *label);
            // Keep “turn down one word” useful when someone inserts
            // “loud” before “word”. A contiguous phrase still wins a tie.
            let concept = labels
                .clone()
                .filter(|tag| tag.len() >= 2 && tag.iter().all(|w| seen.contains(w)))
                .map(|tag| tag.iter().collect::<HashSet<_>>().len())
                .max()
                .unwrap_or(0);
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
            // A lone command such as "export" does not establish that we
            // know how to export several unknown things. And two generic
            // matches on opposite sides of an unknown object (e.g. "remove
            // vocals from a photo") are not evidence for a crop.
            if (hits == 1 && unknown >= 2)
                || (span == 0 && hits == 2 && unknown > 0 && concept < 2)
                || hits == 0
                || (hits == 1 && span == 0 && terms.len() > 1)
                || (hits * 3 < terms.len() && span < 2)
            {
                continue;
            }
            score += 1.4 * concept.saturating_sub(1) as f32
                + 2. * span as f32
                + if exact { 10. } else { 0. };
            scores.push((i, score));
        }
        scores.sort_by(|a, b| b.1.total_cmp(&a.1));
        scores.into_iter().map(|s| s.0).take(3).collect()
    }
}

// The book can name exact controls and symptoms. Only an unambiguous
// phrase wins. Ties go through ordinary ranking and optional local AI.
// These hints never enter the model prompt or set the navigation index.
pub(crate) fn explicit_step(steps: &[Step], text: &str) -> Option<usize> {
    let query = tokens(text);
    let mut size = 0;
    let mut winner = None;
    for (index, step) in steps.iter().enumerate() {
        let longest = step
            .highlights
            .iter()
            .map(|s| tokens(s))
            .filter(|key| phrase(&query, key))
            .map(|key| key.len())
            .max()
            .unwrap_or(0);
        if longest > size {
            size = longest;
            winner = Some(index);
        } else if longest == size {
            winner = None;
        }
    }
    winner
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
