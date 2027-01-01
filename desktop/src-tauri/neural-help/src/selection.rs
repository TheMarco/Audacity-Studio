use serde::{Deserialize, Serialize};

pub const MAX_QUESTION: usize = 2048;
pub const MAX_CANDIDATES: usize = 23;
pub const MAX_INPUT: usize = 32768;
pub const SYSTEM: &str =
    "Answer the multiple-choice question using just the letter of the best answer.";

/// The entire wire contract for selection. Neither editor state nor instructions
/// for the helper can be supplied here. The server validates again on decode.
#[derive(Serialize, Deserialize)]
#[serde(try_from = "Input")]
pub struct Selection {
    question: String,
    candidates: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    question: String,
    candidates: Vec<String>,
}

impl TryFrom<Input> for Selection {
    type Error = &'static str;
    fn try_from(input: Input) -> Result<Self, Self::Error> {
        Self::new(input.question, input.candidates)
    }
}

impl Selection {
    pub fn new(question: String, candidates: Vec<String>) -> Result<Self, &'static str> {
        if !crate::valid_question(&question)
            || !(1..=MAX_CANDIDATES).contains(&candidates.len())
            || candidates
                .iter()
                .any(|s| s.len() > MAX_INPUT || s.trim().is_empty() || s.contains('\0'))
        {
            return Err("Invalid question or passages");
        }
        let selection = Self {
            question,
            candidates,
        };
        if !selection.fits(0) {
            return Err("Passages too long");
        }
        Ok(selection)
    }

    /// Only the broker knows the actual installation path. Include it and
    /// both NUL delimiters in the helper's input limit before accepting work.
    pub fn fits(&self, path_bytes: usize) -> bool {
        path_bytes <= MAX_INPUT && path_bytes + 2 + SYSTEM.len() + self.prompt().len() <= MAX_INPUT
    }

    pub fn count(&self) -> usize {
        self.candidates.len()
    }

    pub fn prompt(&self) -> String {
        let mut prompt = format!(
            "Which of these excerpts from the manual would best help answer this question: {}\n\n",
            self.question
        );
        for (n, text) in self.candidates.iter().enumerate() {
            prompt.push(char::from(b'A' + n as u8));
            prompt.push_str(". ");
            prompt.push_str(text);
            prompt.push('\n');
        }
        prompt.push_str("\nAnswer:");
        prompt
    }

    pub fn choice(&self, n: usize) -> Option<usize> {
        (n < self.count()).then_some(n)
    }

    pub fn decode(&self, output: &str) -> Option<usize> {
        match output.as_bytes() {
            [letter @ b'A'..=b'W'] => self.choice(usize::from(*letter - b'A')),
            _ => None,
        }
    }
}
