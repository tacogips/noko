//! Cycle-free review gate result records.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Outcome of a review gate visit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GateDecision {
    Accepted,
    Rejected,
    #[serde(rename = "needs_work", alias = "needsWork")]
    NeedsWork,
    Skipped,
}

/// Finding counts by severity.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SeverityCounts {
    pub high: u64,
    pub medium: u64,
    pub low: u64,
    #[serde(default)]
    pub informational: u64,
}

/// A review finding that blocks a gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BlockingFinding {
    pub id: String,
    pub severity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u64>,
    pub message: String,
    #[serde(default)]
    pub evidence_refs: Vec<String>,
}

/// Risk retained after a review gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResidualRisk {
    pub severity: String,
    pub message: String,
    #[serde(default)]
    pub evidence_refs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default)]
    pub accepted: bool,
}

/// Parsed review decision and supporting findings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GateResult {
    #[serde(default)]
    pub gate_id: String,
    #[serde(default)]
    pub step_id: String,
    #[serde(default)]
    pub step_execution_id: String,
    pub decision: GateDecision,
    pub severity_counts: SeverityCounts,
    pub blocking_findings: Vec<BlockingFinding>,
    #[serde(default)]
    pub evidence_refs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rerun_policy: Option<String>,
    pub residual_risks: Vec<ResidualRisk>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepted_at: Option<String>,
    pub diagnostics: Vec<String>,
}

/// Entry route for recovery lineage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EntryMode {
    Run,
    Resume,
    Rerun,
    Retry,
    Replay,
}

/// Source and parent links retained across recovery attempts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RecoveryLineage {
    pub entry_mode: EntryMode,
    pub source_session_id: Option<String>,
    pub source_step_id: Option<String>,
    pub source_step_execution_id: Option<String>,
    pub parent_session_id: Option<String>,
    #[serde(default)]
    pub child_session_ids: Vec<String>,
    pub reason: Option<String>,
    pub input_reuse_policy: String,
    #[serde(default)]
    pub preserved_failure_evidence_refs: Vec<String>,
    pub root_session_id: Option<String>,
    pub attempt_number: Option<u64>,
}

/// Evidence manifest with deterministic lists and retained structured evidence.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EvidenceManifest {
    pub schema_version: u64,
    pub manifest_id: String,
    pub workflow_id: String,
    pub session_id: String,
    pub workflow_source: Value,
    pub workflow_definition_digest: Option<String>,
    pub variables_digest: Option<String>,
    pub worktree: Option<Value>,
    pub policy: Value,
    pub recovery: Option<RecoveryLineage>,
    pub convergence: Option<Value>,
    #[serde(default)]
    pub costs: Vec<Value>,
    pub cost_summary: Option<Value>,
    #[serde(default)]
    pub steps: Vec<Value>,
    #[serde(default)]
    pub gates: Vec<GateResult>,
    #[serde(default)]
    pub artifacts: Vec<Value>,
    #[serde(default)]
    pub changed_files: Vec<Value>,
    #[serde(default)]
    pub commands: Vec<Value>,
    #[serde(default)]
    pub verification: Vec<Value>,
    pub workflow_mutation: Option<Value>,
    #[serde(default)]
    pub implementation_plans: Vec<Value>,
    #[serde(default)]
    pub residual_risks: Vec<ResidualRisk>,
    pub redaction: Value,
    pub created_at: String,
    pub updated_at: String,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recovery_lineage_preserves_ancestry() {
        let value = serde_json::json!({"entryMode":"rerun", "sourceSessionId":"old", "childSessionIds":["child"], "inputReusePolicy":"reuse", "preservedFailureEvidenceRefs":["ref"]});
        let lineage: RecoveryLineage = serde_json::from_value(value).unwrap();
        assert_eq!(lineage.entry_mode, EntryMode::Rerun);
        assert_eq!(lineage.source_session_id.as_deref(), Some("old"));
        assert_eq!(lineage.child_session_ids, vec!["child"]);
    }
    #[test]
    fn needs_work_wire_value_matches_review_contract() {
        assert_eq!(
            serde_json::to_string(&GateDecision::NeedsWork).unwrap(),
            "\"needs_work\""
        );
        assert_eq!(
            serde_json::from_str::<GateDecision>("\"needsWork\"").unwrap(),
            GateDecision::NeedsWork
        );
    }
}
