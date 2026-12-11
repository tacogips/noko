use super::CaseId;
use serde::{Deserialize, Serialize};

/// Observations collected for one executed step.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StepEvidence {
    /// Name of an outstanding background handle collected during cleanup.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub background_handle: Option<String>,
    pub exit: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_class: Option<String>,
    pub stdout: String,
    pub stderr: String,
    pub events: Vec<serde_json::Value>,
    pub api_responses: Vec<serde_json::Value>,
    pub fs_snapshot: serde_json::Value,
    pub mock_trace: Vec<serde_json::Value>,
    #[serde(default)]
    pub mock_trace_delta: Vec<serde_json::Value>,
    pub exec_log: Vec<serde_json::Value>,
    pub egress_log: Vec<serde_json::Value>,
    #[serde(default, alias = "egress_log_delta")]
    pub egress_delta: Vec<serde_json::Value>,
}

/// Captured observations and executable provenance for a case.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CaseEvidence {
    pub case_id: CaseId,
    pub product: String,
    pub binary_sha256: String,
    pub steps: Vec<StepEvidence>,
}
