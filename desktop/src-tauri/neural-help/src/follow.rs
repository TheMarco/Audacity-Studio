// Adapted from OVP Studio's follow_up.rs (GPL-3.0-or-later).
#[derive(PartialEq, Debug)]
pub enum Intent {
    Explain,
    Locate,
    Trouble,
    Repeat,
    Next,
    Back,
    Start,
}

// Deliberately match the whole utterance. “Where is it?” can use our
// bookmark. “Where is the Export button?” needs its own answer, as does
// “Undo the last step”. Never guess an action from the word “next” alone.
pub fn intent(text: &str) -> Option<Intent> {
    let normalized = text
        .to_lowercase()
        .replace(['\'', '’'], "")
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let mut words = normalized.as_str();
    for prefix in [
        "ok ",
        "okay ",
        "and ",
        "so ",
        "please ",
        "can you ",
        "could you ",
        "please ",
    ] {
        words = words.strip_prefix(prefix).unwrap_or(words);
    }
    words = words.strip_suffix(" please").unwrap_or(words);
    // “Then what?” is a complete question. “What?” on its own is ambiguous.
    if words != "then what" {
        words = words.strip_prefix("then ").unwrap_or(words);
    }
    Some(match words {
        "why"
        | "why this"
        | "why this step"
        | "why do this"
        | "why do i do this"
        | "why am i doing this"
        | "why do i need to do this"
        | "why does this matter"
        | "what does this mean"
        | "what does it mean"
        | "what does that mean"
        | "whats that mean"
        | "whats this mean"
        | "what does this button do"
        | "what is that"
        | "whats that"
        | "what is this"
        | "whats this"
        | "what does it do"
        | "what does this do"
        | "what does that do"
        | "what should i see"
        | "what should i look for"
        | "what am i looking for"
        | "what do you mean"
        | "explain"
        | "explain it"
        | "explain this"
        | "explain that"
        | "explain this step"
        | "explain more"
        | "tell me more"
        | "more detail"
        | "more details"
        | "explain it like im five"
        | "explain like im 5"
        | "in simpler words"
        | "in plain english"
        | "i dont understand"
        | "i dont get it"
        | "im confused"
        | "how do i know if it worked" => Intent::Explain,
        "where"
        | "where is it"
        | "wheres it"
        | "where is that"
        | "wheres that"
        | "where is this"
        | "where is that button"
        | "where is the button"
        | "wheres that button"
        | "what does it look like"
        | "point it out"
        | "show me that button"
        | "where do i find it"
        | "where do i find that"
        | "where do i click"
        | "what do i click"
        | "what should i click"
        | "which button"
        | "where exactly"
        | "show me where"
        | "where do i look"
        | "i cant see it"
        | "i cant find it"
        | "i cant find that"
        | "i dont see that"
        | "i dont see it"
        | "its not there"
        | "its missing"
        | "im lost" => Intent::Locate,
        "its greyed out"
        | "its grayed out"
        | "its disabled"
        | "im stuck"
        | "the button is greyed out"
        | "the button is grayed out"
        | "i cant click it"
        | "it wont let me"
        | "it doesnt work"
        | "that doesnt work"
        | "it still doesnt work"
        | "it didnt do anything"
        | "i tried that"
        | "that didnt help"
        | "that didnt work for me"
        | "nothing changed"
        | "still stuck"
        | "why didnt that work"
        | "it looks the same"
        | "help im stuck"
        | "it didnt work"
        | "that didnt work"
        | "nothing happened" => Intent::Trouble,
        "try again" | "show it again" | "show me" | "show me again" | "repeat" | "repeat that"
        | "repeat this step" | "say that again" | "one step at a time" | "step by step"
        | "walk me through it" | "how do i do that" | "how do i do this" | "resume"
        | "resume guide" | "resume the guide" | "where was i" | "what step am i on" => {
            Intent::Repeat
        }
        "next"
        | "next step"
        | "what next"
        | "whats next"
        | "what is next"
        | "whats the next step"
        | "what is the next step"
        | "what comes next"
        | "what now"
        | "now what"
        | "then what"
        | "what then"
        | "what do i do now"
        | "what do i do next"
        | "what should i do now"
        | "what should i do next"
        | "what do i click next"
        | "im ready"
        | "done whats next"
        | "i did that"
        | "i did it"
        | "i clicked it"
        | "i did that now what"
        | "i did that whats next"
        | "continue"
        | "go on" => Intent::Next,
        "back"
        | "go back"
        | "previous"
        | "previous step"
        | "go back a step"
        | "go back one step"
        | "what was the last step" => Intent::Back,
        "start over"
        | "start again"
        | "first step"
        | "restart guide"
        | "restart the guide"
        | "from the beginning"
        | "show me from the start" => Intent::Start,
        _ => return None,
    })
}
