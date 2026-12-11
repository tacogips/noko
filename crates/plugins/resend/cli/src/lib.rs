#![forbid(unsafe_code)]

mod runner;
#[doc(hidden)]
pub use runner::run_on;
pub use runner::{Operation, Output, run, run_with_body};

/// A registered command's multi-word CLI name and help text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Command {
    pub name: &'static str,
    pub summary: &'static str,
    pub usage: &'static str,
}

/// Find the command consuming the longest prefix of the given positional words.
#[must_use]
pub fn match_command<'a>(
    commands: &'a [Command],
    words: &[String],
) -> Option<(&'a Command, usize)> {
    commands
        .iter()
        .filter_map(|command| {
            let parts: Vec<_> = command.name.split_whitespace().collect();
            (parts.len() <= words.len() && parts.iter().zip(words).all(|(a, b)| *a == b))
                .then_some((command, parts.len()))
        })
        .max_by_key(|(_, count)| *count)
}

/// Return at most eight command names sharing the supplied first word.
#[must_use]
pub fn suggestions<'a>(commands: &'a [Command], word: &str) -> Vec<&'a str> {
    commands
        .iter()
        .filter(|command| command.name.starts_with(word))
        .take(8)
        .map(|command| command.name)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn longest_prefix_wins() {
        let commands = [
            Command {
                name: "emails get",
                summary: "",
                usage: "",
            },
            Command {
                name: "emails attachments get",
                summary: "",
                usage: "",
            },
        ];
        let words = [
            "emails".into(),
            "attachments".into(),
            "get".into(),
            "extra".into(),
        ];
        assert_eq!(
            match_command(&commands, &words).map(|(c, n)| (c.name, n)),
            Some(("emails attachments get", 3))
        );
    }
}
