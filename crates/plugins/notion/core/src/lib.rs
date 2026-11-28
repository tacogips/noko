#![forbid(unsafe_code)]

pub mod catalog;
pub mod transfer;
pub mod transport;

use noko_httpx::Outcome;

pub const NOTION_VERSION: &str = "2026-03-11";
pub const BASE_URL: &str = "https://api.notion.com/v1/";
pub const MAX_JSON_BODY: usize = 500_000;
pub const MAX_TRANSFER_BYTES: usize = 20 * 1024 * 1024;
pub const MAX_INPUT_BYTES: usize = 32 * 1024 * 1024;
pub const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotionRole {
    Reader,
    Writer,
}

impl NotionRole {
    #[must_use]
    pub const fn allows_mutation(self) -> bool {
        matches!(self, Self::Writer)
    }
}

/// Rejects separators and ASCII control scalars independently of adjacent Unicode.
#[must_use]
pub fn safe_filename(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 200
        && value
            .chars()
            .all(|c| c != '/' && c != '\\' && c != '"' && !c.is_ascii_control())
}

/// Parses a bounded integer retry delay in seconds.
#[must_use]
pub fn retry_after_seconds(value: &str) -> Option<u32> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    value
        .parse::<u32>()
        .ok()
        .filter(|seconds| *seconds <= 86_400)
}

/// Append one canonical mutation diagnostic suffix, replacing an existing suffix.
#[must_use]
pub fn format_diagnostics(
    message: &str,
    outcome: Option<Outcome>,
    retry_after: Option<u32>,
) -> String {
    let base = if message.ends_with(']') {
        message
            .find(" [notionDiagnostics ")
            .map_or(message, |index| &message[..index])
    } else {
        message
    };
    let mut fields = Vec::new();
    if let Some(outcome) = outcome {
        fields.push(format!(
            "mutationOutcome={}",
            match outcome {
                Outcome::NotDispatched => "notDispatched",
                Outcome::Rejected => "rejected",
                Outcome::Unknown => "unknown",
            }
        ));
    }
    if let Some(seconds) = retry_after.filter(|seconds| *seconds <= 86_400) {
        fields.push(format!("retryAfterSeconds={seconds}"));
    }
    if fields.is_empty() {
        base.to_owned()
    } else {
        format!("{base} [notionDiagnostics {}]", fields.join(" "))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NotionFailure {
    pub outcome: Outcome,
    pub retryable: bool,
}

/// Retries only qualifying responses that positively establish rejection.
#[must_use]
pub fn classify_notion_failure(
    outcome: Option<Outcome>,
    status: Option<u16>,
    code: Option<&str>,
) -> NotionFailure {
    let outcome = outcome.unwrap_or(Outcome::Unknown);
    let retryable = outcome == Outcome::Rejected
        && (matches!(status, Some(429 | 409))
            || matches!(code, Some("rate_limited" | "conflict_error")));
    NotionFailure { outcome, retryable }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filename_rejects_forbidden_scalars_even_with_combining_marks() {
        for name in ["", "a/\u{0301}b", "a\\b", "\0", "x\u{7f}"] {
            assert!(!safe_filename(name), "{name:?}");
        }
        assert!(safe_filename("café.png"));
        assert!(!safe_filename("bad\"name"));
        assert!(!safe_filename(&"a".repeat(201)));
    }

    #[test]
    fn mutation_retry_requires_proven_qualifying_rejection() {
        for outcome in [None, Some(Outcome::NotDispatched), Some(Outcome::Unknown)] {
            assert!(!classify_notion_failure(outcome, Some(429), None).retryable);
        }
        assert!(classify_notion_failure(Some(Outcome::Rejected), Some(429), None).retryable);
        assert!(
            classify_notion_failure(Some(Outcome::Rejected), None, Some("conflict_error"))
                .retryable
        );
        assert!(!classify_notion_failure(Some(Outcome::Rejected), Some(500), None).retryable);
    }

    #[test]
    fn nested_diagnostics_have_one_suffix() {
        let first = format_diagnostics("rate limited", Some(Outcome::Rejected), Some(30));
        let second = format_diagnostics(&first, Some(Outcome::Rejected), Some(30));
        assert_eq!(first, second);
        assert_eq!(second.matches("[notionDiagnostics").count(), 1);
        assert_eq!(format_diagnostics("failure", None, Some(86_401)), "failure");
    }

    #[test]
    fn retry_delay_is_bounded() {
        assert_eq!(retry_after_seconds("86400"), Some(86_400));
        for value in ["86401", "-1", " 1", "", "999999999999999999999"] {
            assert_eq!(retry_after_seconds(value), None);
        }
    }
}
