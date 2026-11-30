//! File baseline comparison before any definition mutation.
use serde::{Deserialize, Serialize};

pub const AUTO_SYNC_ACTOR: &str = "service-auto-sync";

/// A document source is present, invalid, or unavailable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceProblem {
    Invalid,
    Unavailable,
}

/// The relationship between the source, saved head and last imported version.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Drift {
    InSync,
    AutoSync,
    Drift,
    SourceInvalid,
    SourceUnavailable,
}

/// Compare the exact canonical digests and whether the saved head is untouched.
pub fn classify_drift(
    source: Result<&str, SourceProblem>,
    current_digest: &str,
    baseline_digest: Option<&str>,
    untouched: bool,
) -> Drift {
    match source {
        Err(SourceProblem::Invalid) => Drift::SourceInvalid,
        Err(SourceProblem::Unavailable) => Drift::SourceUnavailable,
        Ok(file) if file == current_digest || baseline_digest == Some(file) => Drift::InSync,
        Ok(_) if untouched => Drift::AutoSync,
        Ok(_) => Drift::Drift,
    }
}
