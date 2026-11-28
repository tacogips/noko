//! Shared review finding record.

use serde::{Deserialize, Serialize};

/// A finding emitted by a review gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewFinding {
    #[serde(default)]
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issue_reference: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workflow_mode: Option<String>,
    #[serde(default)]
    pub source_review_step_id: String,
    #[serde(default)]
    pub source_step_execution_id: String,
    #[serde(default)]
    pub source_execution_attempt: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_step_id: Option<String>,
    #[serde(default)]
    pub severity: String,
    #[serde(default)]
    pub file_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u64>,
    #[serde(default)]
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggestion: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub feedback: Option<String>,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub originating_session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
}
