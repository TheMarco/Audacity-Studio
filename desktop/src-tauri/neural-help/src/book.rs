use crate::{intent, rank, reference, Intent, Selection, MAX_CANDIDATES};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

/// The editor supplies this separately from the authored bundle. An unknown
/// target cannot turn into a URL, arbitrary selector, key event or command.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Host {
    pub app: String,
    pub version: String,
    pub platform: String,
    pub locale: String,
    pub targets: Vec<String>,
    pub flags: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Pack {
    schema: u32,
    app: String,
    version: String,
    platform: String,
    locale: String,
    revision: String,
    #[serde(default)]
    requirements: BTreeMap<String, Preparation>,
    topics: Vec<Topic>,
    #[serde(default)]
    references: Vec<reference::Section>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Preparation {
    target: String,
    instruction: String,
    recovery: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Topic {
    id: String,
    pub title: String,
    pub summary: String,
    pub phrases: Vec<String>,
    #[serde(default)]
    pub glossary: BTreeMap<String, String>,
    pub steps: Vec<Step>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Step {
    pub label: String,
    #[serde(default)]
    pub highlights: Vec<String>,
    instruction: String,
    detail: String,
    recovery: Option<String>,
    target: String,
    #[serde(default)]
    requires: Vec<String>,
}

impl Step {
    pub fn passage(&self) -> String {
        format!("{}. {} {}", self.label, self.instruction, self.detail)
    }
}

#[derive(Deserialize, Serialize, PartialEq, Debug, Clone, Copy)]
#[serde(rename_all = "camelCase")]
pub enum Progress {
    Reading,
    Guiding,
    Blocked,
}

/// Opaque document generations are local to the host. Never serialized as a
/// selection. Reset them on close, tab switches and replacement of a project.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Bookmark {
    app: String,
    platform: String,
    version: String,
    revision: String,
    locale: String,
    scope: String,
    topic: String,
    index: usize,
    state: Progress,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Query {
    pub scope: String,
    #[serde(default)]
    pub flags: Vec<String>,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub catalog: bool,
    /// Reading a guide link does not start navigation.
    #[serde(default)]
    pub browse: bool,
    pub bookmark: Option<Bookmark>,
    pub topic: Option<String>,
    #[serde(default)]
    pub index: usize,
}

#[derive(Serialize)]
pub struct Link<'a> {
    pub id: &'a str,
    pub title: &'a str,
}

#[derive(Serialize)]
pub struct Outline<'a> {
    pub label: &'a str,
    pub instruction: &'a str,
    pub detail: &'a str,
}

#[derive(Serialize)]
pub struct Instruction<'a> {
    // Reading the full lesson must still be possible before opening a
    // document. Only the live target below is eligible for navigation.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<Outline<'a>>,
    pub label: &'a str,
    pub instruction: &'a str,
    pub detail: &'a str,
    pub target: &'a str,
    pub ready: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recovery: Option<&'a str>,
}

/// A short answer about the live step. It has no destination of its own.
/// Reopening the guide always checks the current editor state again.
#[derive(Serialize)]
pub struct Advice<'a> {
    pub heading: &'static str,
    pub message: &'a str,
}

fn advice<'a>(
    intent: Intent,
    current: &Instruction<'a>,
    previous: &Bookmark,
    total: usize,
) -> Advice<'a> {
    let (heading, message) = if !current.ready {
        match intent {
            Intent::Trouble if current.recovery.is_some() => {
                ("Try this first", current.recovery.unwrap())
            }
            Intent::Explain => ("Before this step", current.instruction),
            _ => ("Get ready first", current.instruction),
        }
    } else {
        match intent {
            Intent::Explain => ("Why this step?", current.detail),
            Intent::Locate => ("Where to look", current.instruction),
            Intent::Trouble if previous.state == Progress::Blocked => {
                ("You’re ready for this step", current.instruction)
            }
            Intent::Trouble => ("What to check", current.recovery.unwrap_or(current.detail)),
            Intent::Next if previous.state != Progress::Guiding => {
                ("Start here", current.instruction)
            }
            Intent::Next if previous.index + 1 == total => ("That’s the last step", current.detail),
            Intent::Next => ("Next step", current.instruction),
            Intent::Back if previous.index == 0 => {
                ("You’re at the first step", current.instruction)
            }
            Intent::Back => ("Previous step", current.instruction),
            Intent::Start => ("From the beginning", current.instruction),
            Intent::Repeat => ("Try this step", current.instruction),
        }
    };
    Advice { heading, message }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer<'a> {
    pub source: Link<'a>,
    pub summary: &'a str,
    pub definition: Option<&'a str>,
    pub steps: Vec<Instruction<'a>>,
    pub bookmark: Bookmark,
    pub focus: usize,
    /// One unambiguous phrase in the question names this exact step.
    pub direct_focus: bool,
    pub follow_up: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub advice: Option<Advice<'a>>,
    pub selection: Option<Selection>,
}

#[derive(Serialize)]
pub struct ManualAnswer<'a> {
    pub source: Link<'a>,
    pub passages: &'a [String],
    pub focus: usize,
    pub bookmark: Bookmark,
    pub selection: Option<Selection>,
}

#[derive(Serialize)]
pub struct Reply<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<ManualAnswer<'a>>,
    pub answer: Option<Answer<'a>>,
    pub related: Vec<Link<'a>>,
}

pub struct Book {
    pack: Pack,
    index: rank::Index,
    references: reference::Index,
    flags: Vec<String>,
}

pub(crate) fn id(s: &str) -> bool {
    (1..=96).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

pub(crate) fn prose(s: &str) -> bool {
    !s.trim().is_empty() && !s.contains('\0') && s.len() <= 4096
}

impl Topic {
    fn link(&self) -> Link<'_> {
        Link {
            id: &self.id,
            title: &self.title,
        }
    }
}

impl Book {
    /// A bundle is pinned to the exact app release and UI surface it describes.
    pub fn load(host: &Host, data: &[u8]) -> Result<Self, String> {
        if data.len() > 4 << 20 {
            return Err("Manual too large".into());
        }
        let pack: Pack = serde_json::from_slice(data).map_err(|_| "Invalid manual format")?;
        if pack.schema != 1
            || pack.app != host.app
            || pack.version != host.version
            || pack.platform != host.platform
            || pack.locale != host.locale
            || ![
                &pack.app,
                &pack.version,
                &pack.platform,
                &pack.locale,
                &pack.revision,
            ]
            .iter()
            .all(|v| id(v))
            || pack.topics.is_empty()
            || pack.topics.len() + pack.references.len() > 2048
        {
            return Err("Manual and editor versions do not match".into());
        }
        let mut ids = HashSet::new();
        let valid_target = |target: &String| id(target) && host.targets.contains(target);
        for (key, prep) in &pack.requirements {
            if !id(key)
                || !host.flags.contains(key)
                || !valid_target(&prep.target)
                || !prose(&prep.instruction)
                || prep.recovery.as_deref().is_some_and(|s| !prose(s))
            {
                return Err(format!("Invalid prerequisite {key}"));
            }
        }
        for topic in &pack.topics {
            if !id(&topic.id)
                || topic.id.starts_with("manual.")
                || !ids.insert(&topic.id)
                || !prose(&topic.title)
                || !prose(&topic.summary)
                || topic.phrases.is_empty()
                || !topic.phrases.iter().all(|p| prose(p))
                || !topic.glossary.iter().all(|(k, v)| prose(k) && prose(v))
                || !(1..=MAX_CANDIDATES).contains(&topic.steps.len())
            {
                return Err(format!("Invalid lesson {}", topic.id));
            }
            for step in &topic.steps {
                if !valid_target(&step.target)
                    || !prose(&step.label)
                    || !step.highlights.iter().all(|s| prose(s))
                    || !prose(&step.instruction)
                    || !prose(&step.detail)
                    || step.recovery.as_deref().is_some_and(|s| !prose(s))
                    || !step
                        .requires
                        .iter()
                        .all(|key| pack.requirements.contains_key(key))
                {
                    return Err(format!("Invalid step in {} at {}", topic.id, step.target));
                }
            }
        }
        for section in &pack.references {
            if !section.valid() || !ids.insert(&section.id) {
                return Err(format!("Invalid manual section {}", section.id));
            }
        }
        let references = reference::Index::build(&pack.references);
        let index = rank::Index::build(&pack.topics);
        Ok(Self {
            index,
            references,
            pack,
            flags: host.flags.clone(),
        })
    }

    pub fn contents(&self) -> Vec<Link<'_>> {
        self.pack.topics.iter().map(Topic::link).collect()
    }

    fn instruction<'a>(&'a self, step: &'a Step, flags: &[String]) -> Instruction<'a> {
        let missing = step
            .requires
            .iter()
            .find(|flag| !flags.contains(flag))
            .map(|key| &self.pack.requirements[key]);
        if let Some(prep) = missing {
            Instruction {
                preview: Some(Outline {
                    label: &step.label,
                    instruction: &step.instruction,
                    detail: &step.detail,
                }),
                label: "Get ready",
                instruction: &prep.instruction,
                target: &prep.target,
                detail: &step.label,
                ready: false,
                recovery: prep.recovery.as_deref(),
            }
        } else {
            Instruction {
                preview: None,
                label: &step.label,
                instruction: &step.instruction,
                target: &step.target,
                detail: &step.detail,
                ready: true,
                recovery: step.recovery.as_deref(),
            }
        }
    }

    fn bookmark(&self, q: &Query, topic: &str, index: usize, state: Progress) -> Bookmark {
        Bookmark {
            app: self.pack.app.clone(),
            version: self.pack.version.clone(),
            revision: self.pack.revision.clone(),
            platform: self.pack.platform.clone(),
            locale: self.pack.locale.clone(),
            scope: q.scope.clone(),
            topic: topic.to_owned(),
            index,
            state,
        }
    }

    fn place<'q>(&self, query: &'q Query) -> Option<&'q Bookmark> {
        let place = query.bookmark.as_ref()?;
        if place.scope != query.scope
            || place.app != self.pack.app
            || place.version != self.pack.version
            || place.platform != self.pack.platform
            || place.locale != self.pack.locale
            || place.revision != self.pack.revision
        {
            return None;
        }
        Some(place)
    }

    /// Keep adjacent paragraphs in source order. A reference can be read,
    /// never used to drive controls or manufacture a walkthrough.
    fn read(
        &self,
        q: &Query,
        page: usize,
        paragraph: usize,
        typed: bool,
        other: &[reference::Match],
    ) -> Reply<'_> {
        let section = &self.pack.references[page];
        let start = paragraph
            .saturating_sub(1)
            .min(section.passages.len().saturating_sub(4));
        let passages = &section.passages[start..(start + 4).min(section.passages.len())];
        let selection = if typed && passages.len() > 1 {
            Selection::new(q.text.clone(), passages.to_vec()).ok()
        } else {
            None
        };
        let link = |n: usize| {
            let p = &self.pack.references[n];
            Link {
                id: &p.id,
                title: &p.title,
            }
        };
        Reply {
            answer: None,
            reference: Some(ManualAnswer {
                source: link(page),
                passages,
                focus: paragraph - start,
                bookmark: self.bookmark(q, &section.id, paragraph, Progress::Reading),
                selection,
            }),
            related: other.iter().map(|m| link(m.page)).collect(),
        }
    }

    fn resume_reading(&self, q: &Query) -> Option<Reply<'_>> {
        let place = self.place(q)?;
        let page = self
            .pack
            .references
            .iter()
            .position(|s| s.id == place.topic)?;
        let count = self.pack.references[page].passages.len();
        if place.state != Progress::Reading || place.index >= count {
            return None;
        }
        let index = match intent(&q.text)? {
            Intent::Back => place.index.saturating_sub(1),
            Intent::Start => 0,
            Intent::Next => (place.index + 1).min(count - 1),
            _ => place.index,
        };
        Some(self.read(q, page, index, false, &[]))
    }

    fn resume(&self, query: &Query) -> Option<(usize, usize, Intent)> {
        let place = self.place(query)?;
        let action = intent(&query.text)?;
        let i = self.pack.topics.iter().position(|t| t.id == place.topic)?;
        let steps = &self.pack.topics[i].steps;
        let current = self.instruction(steps.get(place.index)?, &query.flags);
        let index = match action {
            Intent::Back => place.index.saturating_sub(1),
            Intent::Start => 0,
            Intent::Next if place.state == Progress::Guiding && current.ready => {
                (place.index + 1).min(steps.len() - 1)
            }
            _ => place.index,
        };
        Some((i, index, action))
    }

    /// All steps stay in authored order. Focus is a reading aid and is never
    /// used to navigate. The editor asks again as its prerequisites change.
    pub fn ask(&self, q: &Query) -> Result<Reply<'_>, &'static str> {
        if !id(&q.scope) || !q.flags.iter().all(|flag| self.flags.contains(flag)) {
            return Err("Invalid editor context");
        }
        if q.browse && (q.topic.is_none() || q.index != 0) {
            return Err("Choose a lesson to read");
        }
        if q.catalog {
            if !q.text.is_empty() || q.bookmark.is_some() || q.topic.is_some() || q.index != 0 {
                return Err("Ambiguous catalog request");
            }
            return Ok(Reply {
                answer: None,
                reference: None,
                related: self.contents(),
            });
        }
        if q.topic.is_none() && (!crate::valid_question(&q.text) || q.index != 0) {
            return Err("Invalid question");
        }
        let mut related = vec![];
        let (i, index, action) = if let Some(topic) = &q.topic {
            if !q.text.is_empty() || q.bookmark.is_some() {
                return Err("Ambiguous question");
            }
            if q.browse && topic.starts_with("manual.") {
                let page = self
                    .pack
                    .references
                    .iter()
                    .position(|s| &s.id == topic)
                    .ok_or("Unknown section")?;
                return Ok(self.read(q, page, 0, false, &[]));
            }
            (
                self.pack
                    .topics
                    .iter()
                    .position(|t| &t.id == topic)
                    .ok_or("Unknown lesson")?,
                q.index,
                None,
            )
        } else if let Some((i, step, intent)) = self.resume(q) {
            (i, step, Some(intent))
        } else if let Some(reply) = self.resume_reading(q) {
            return Ok(reply);
        } else {
            let hits = self.index.find(&q.text, &self.references);
            let pages = self.references.find(&q.text);
            if let Some((best, other)) = pages.split_first() {
                if hits
                    .first()
                    .is_none_or(|&first| self.index.prefer_reference(first, &q.text, best))
                {
                    return Ok(self.read(q, best.page, best.paragraph, true, other));
                }
            }
            let Some((&first, rest)) = hits.split_first() else {
                return Ok(Reply {
                    answer: None,
                    reference: None,
                    related: self.contents(),
                });
            };
            related.extend(rest.iter().map(|&i| self.pack.topics[i].link()));
            (first, 0, None)
        };
        let topic = &self.pack.topics[i];
        let steps: Vec<_> = topic
            .steps
            .iter()
            .map(|s| self.instruction(s, &q.flags))
            .collect();
        let current = steps.get(index).ok_or("Unknown step")?;
        let follow_up = action.is_some();
        let advice = action
            .zip(q.bookmark.as_ref())
            .map(|(intent, place)| advice(intent, current, place, steps.len()));
        let reading = q.topic.is_none() && !follow_up;
        let state = if !current.ready {
            Progress::Blocked
        } else if (q.topic.is_some() && !q.browse) || follow_up {
            Progress::Guiding
        } else {
            Progress::Reading
        };
        let bookmark = self.bookmark(q, &topic.id, index, state);
        let direct = if reading {
            rank::explicit_step(&topic.steps, &q.text)
        } else {
            None
        };
        let selection = if reading && direct.is_none() && topic.steps.len() > 1 {
            Selection::new(
                q.text.clone(),
                topic.steps.iter().map(Step::passage).collect(),
            )
            .ok()
        } else {
            None
        };
        let focus = if reading {
            direct.unwrap_or_else(|| rank::focus(&topic.steps, &q.text))
        } else {
            index
        };
        let answer = Answer {
            source: topic.link(),
            summary: &topic.summary,
            definition: rank::definition(topic, &q.text),
            steps,
            bookmark,
            focus,
            direct_focus: direct.is_some(),
            follow_up,
            advice,
            selection,
        };
        Ok(Reply {
            answer: Some(answer),
            reference: None,
            related,
        })
    }
}

/// Restricted local JSON bridge for host toolkits. The host embeds its bundle
/// and target registry. Renderers only submit the third argument.
pub fn manual(host: &[u8], pack: &[u8], request: &[u8]) -> Result<String, String> {
    if host.len() > 65536 || request.len() > 16384 {
        return Err("Help request too long".into());
    }
    let query: Query = serde_json::from_slice(request).map_err(|_| "Invalid help request")?;
    let book = cached_book(host, pack)?;
    serde_json::to_string(&book.ask(&query)?).map_err(|_| "Unable to read manual".into())
}

use std::sync::{Arc, Mutex};

/// One editor embeds one immutable book. Only cache that input, never a
/// question, response, document scope, live flags or model decision.
struct CachedBook {
    registry: Vec<u8>,
    pack: Vec<u8>,
    book: Arc<Book>,
}

fn cached_book(registry: &[u8], pack: &[u8]) -> Result<Arc<Book>, String> {
    static CACHE: Mutex<Option<CachedBook>> = Mutex::new(None);
    let mut cache = CACHE.lock().unwrap_or_else(|error| error.into_inner());
    if let Some(cached) = cache.as_ref() {
        if cached.registry == registry && cached.pack == pack {
            return Ok(Arc::clone(&cached.book));
        }
    }
    let host: Host = serde_json::from_slice(registry).map_err(|_| "Invalid editor registry")?;
    let book = Arc::new(Book::load(&host, pack)?);
    *cache = Some(CachedBook {
        registry: registry.to_vec(),
        pack: pack.to_vec(),
        book: Arc::clone(&book),
    });
    Ok(book)
}
