//! Documentation catalog and command checks.
mod bijection;
mod extract;
pub use bijection::doc_bijection;
pub use extract::{DocCommand, extract_commands};
use std::path::PathBuf;

/// A documentation problem, with an actionable source location.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PxDocsError {
    pub file: PathBuf,
    pub line: usize,
    pub message: String,
}

/// Returns one-based lines containing a prohibited whole word.
pub fn leak_scan(text: &str) -> Vec<usize> {
    text.lines()
        .enumerate()
        .filter_map(|(index, line)| {
            line.split(|c: char| !c.is_alphanumeric() && c != '_')
                .any(|word| {
                    ["gateway", "kaiba", "monja"]
                        .iter()
                        .any(|term| word.eq_ignore_ascii_case(term))
                })
                .then_some(index + 1)
        })
        .collect()
}
