use super::DifferenceId;
use serde::{Deserialize, Serialize};

/// Result of comparing a case's observations.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "kebab-case", deny_unknown_fields)]
pub enum ParityVerdict {
    Pass,
    IntendedDifference {
        difference: DifferenceId,
    },
    #[serde(rename = "intended-difference-proposed")]
    ProposedDifference {
        difference: DifferenceId,
    },
    Mismatch {
        field: String,
        riela: serde_json::Value,
        noko: serde_json::Value,
    },
    Inconclusive {
        reason: String,
    },
}
