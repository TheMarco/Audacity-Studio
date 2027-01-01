//! Offline teaching tools shared by Neural Creative Suite editors.
//! No IPC, I/O, download, credentials, document access or command execution.
mod book;
mod follow;
mod rank;
mod reference;
mod selection;

pub use book::*;
pub use follow::{intent, Intent};
pub use rank::{near, phrase, term_score};
pub use selection::{Selection, MAX_CANDIDATES, MAX_INPUT, MAX_QUESTION, SYSTEM};

pub fn valid_question(text: &str) -> bool {
    text.len() <= MAX_QUESTION && !text.trim().is_empty() && !text.contains('\0')
}
