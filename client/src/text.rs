//! Wording shared by the commands.

use std::io;

/// An error's message without the ` (os error N)` Rust appends to a system
/// error.
pub fn os(e: &io::Error) -> String {
    let s = e.to_string();
    match s.rfind(" (os error ") {
        Some(at) if s.ends_with(')') => s[..at].to_string(),
        _ => s,
    }
}

/// A command stopped at a prompt with Ctrl-C.
pub const CANCELLED: &str = "Cancelled.";

/// `a`, `a or b`, or `a, b or c`.
pub fn or_list(words: &[String]) -> String {
    match words {
        [first @ .., last] if !first.is_empty() => format!("{} or {last}", first.join(", ")),
        _ => words.concat(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_system_error_loses_its_number() {
        let e = io::Error::from_raw_os_error(2);
        assert!(e.to_string().ends_with("(os error 2)"));
        assert_eq!(os(&e), e.to_string().replace(" (os error 2)", ""));
        assert!(!os(&e).contains("os error"));
    }

    #[test]
    fn another_error_is_unchanged() {
        assert_eq!(os(&io::Error::other("broken")), "broken");
    }
}
