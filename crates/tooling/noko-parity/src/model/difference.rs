use super::{CaseId, DifferenceId};
use serde::{Deserialize, Serialize};

/// Reason a difference is accepted or deferred.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DifferenceClass {
    D25Superseded,
    D25CleanBreak,
    D15RustNative,
    D21Remediation,
    Impl11Deferred,
    PlatformDenial,
    UpstreamAbsent,
    Phase8Skipped,
}

/// Current expected Noko behavior for a difference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExpectedNoko {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_class: Option<String>,
    pub error_class: String,
    pub stdout_contract: String,
}

/// An explicitly documented difference between the products.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Difference {
    pub id: DifferenceId,
    pub case_ids: Vec<CaseId>,
    pub class: DifferenceClass,
    pub decision_ref: String,
    pub origin: String,
    pub reason: String,
    /// Expected reference outcome, when a difference deliberately requires one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_reference: Option<ExpectedReference>,
    pub expected_noko: ExpectedNoko,
    pub test: CaseId,
    pub closes_by: Option<String>,
}

/// Exceptional reference outcome accepted for a recorded difference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ExpectedReference {
    Timeout,
}
