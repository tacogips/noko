use super::PxDocsError;
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

/// A command and its source location. The first argv entry is the binary.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocCommand {
    pub file: PathBuf,
    pub line: usize,
    pub argv: Vec<String>,
}

/// Extracts commands and reports unsupported shell syntax at its source location.
pub fn extract_commands(
    markdown: &str,
    file: &Path,
    binaries: &BTreeSet<String>,
) -> (Vec<DocCommand>, Vec<PxDocsError>) {
    let mut fence: Option<(&str, usize, bool)> = None;
    let mut commands = Vec::new();
    let mut errors = Vec::new();
    for (index, line) in markdown.lines().enumerate() {
        let trimmed = line.trim();
        if let Some((marker, length, shell)) = fence {
            let count = trimmed
                .chars()
                .take_while(|c| marker.starts_with(*c))
                .count();
            if count >= length && trimmed[count..].trim().is_empty() {
                fence = None;
                continue;
            }
            if !shell {
                continue;
            }
        } else {
            let marker = if trimmed.starts_with("```") {
                "`"
            } else if trimmed.starts_with("~~~") {
                "~"
            } else {
                continue;
            };
            let count = trimmed
                .chars()
                .take_while(|c| marker.starts_with(*c))
                .count();
            let info = trimmed[count..].trim();
            fence = Some((marker, count, matches!(info, "sh" | "bash")));
            continue;
        }
        if !binaries.contains(&first_word(trimmed)) {
            continue;
        }
        match split_words(trimmed) {
            Ok(argv) => commands.push(DocCommand {
                file: file.to_path_buf(),
                line: index + 1,
                argv,
            }),
            Err(message) => errors.push(PxDocsError {
                file: file.to_path_buf(),
                line: index + 1,
                message: message.into(),
            }),
        }
    }
    (commands, errors)
}

// Identify the executable independently of the rest of the line, so a shell
// operator directly adjacent to it cannot hide an invalid command.
fn first_word(line: &str) -> String {
    let mut word = String::new();
    let mut chars = line.chars();
    let mut quote = None;
    while let Some(c) = chars.next() {
        match (quote, c) {
            (None, '\'' | '"') => quote = Some(c),
            (Some(q), c) if c == q => quote = None,
            (None | Some('"'), '\\') => match chars.next() {
                Some(next) => {
                    if quote == Some('"') && !matches!(next, '$' | '`' | '"' | '\\' | '\n') {
                        word.push('\\');
                    }
                    word.push(next);
                }
                None => break,
            },
            (None, '|' | '<' | '>' | ';' | '&') => break,
            (None, c) if c.is_whitespace() => break,
            (_, c) => word.push(c),
        }
    }
    word
}

fn split_words(line: &str) -> Result<Vec<String>, &'static str> {
    let mut words = Vec::new();
    let mut word = String::new();
    let mut chars = line.chars();
    let mut quote = None;
    let mut active = false;
    while let Some(c) = chars.next() {
        match (quote, c) {
            (None, '\'' | '"') => {
                quote = Some(c);
                active = true;
            }
            (Some(q), c) if c == q => quote = None,
            (None | Some('"'), '\\') => {
                let next = chars.next().ok_or("trailing escape")?;
                if quote == Some('"') && !matches!(next, '$' | '`' | '"' | '\\' | '\n') {
                    word.push('\\');
                }
                word.push(next);
                active = true;
            }
            (None, '|' | '<' | '>' | ';' | '&') => return Err("unsupported shell operator"),
            (None, c) if c.is_whitespace() => {
                if active {
                    words.push(std::mem::take(&mut word));
                    active = false;
                }
            }
            (_, c) => {
                word.push(c);
                active = true;
            }
        }
    }
    if quote.is_some() {
        return Err("unterminated quote");
    }
    if active {
        words.push(word);
    }
    Ok(words)
}
