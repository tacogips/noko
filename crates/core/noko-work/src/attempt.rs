//! Attempt lifecycle records.
use crate::{
    enums::{AttemptState, LaunchPhase},
    ids::{AttemptId, HandoverId, TaskId},
    workspace::IsolationRef,
};
use chrono::{DateTime, Utc};
use noko_session::model::{FailureKind, SessionStatus};
use noko_workflow::loop_evidence::{GateResult, RecoveryLineage};
use serde::{Deserialize, Serialize};

/// How a workflow session was entered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum AttemptEntry {
    Start,
    Resume,
    RerunFromStep {
        step_id: Option<String>,
    },
    RecoverFromGate {
        gate_id: String,
    },
    Director,
    Takeover {
        from_attempt_id: AttemptId,
        handover_id: HandoverId,
    },
}

/// Persisted launch fence with caller-supplied timestamps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AttemptLaunchMetadata {
    pub phase: LaunchPhase,
    pub token_digest: String,
    pub reserved_at: DateTime<Utc>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub authorized_at: Option<DateTime<Utc>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node_started_at: Option<DateTime<Utc>>,
    pub updated_at: DateTime<Utc>,
}

/// Link to the handover that produced this attempt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TakeoverLineage {
    pub from_attempt_id: AttemptId,
    pub handover_id: HandoverId,
    pub hops: u64,
}

/// Per-step resource usage used for admission accounting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CostEvidence {
    pub step_execution_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backend: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    pub diagnostics: Vec<String>,
}

/// Canonical session outcome and projected evidence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AttemptOutcome {
    pub session_status: SessionStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_kind: Option<FailureKind>,
    pub gate_results: Vec<GateResult>,
    pub costs: Vec<CostEvidence>,
}

/// One workflow session performed for a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Attempt {
    pub id: AttemptId,
    pub task_id: TaskId,
    pub generation: u64,
    pub session_id: String,
    pub entry: AttemptEntry,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lineage: Option<RecoveryLineage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub isolation: Option<IsolationRef>,
    pub state: AttemptState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<AttemptOutcome>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub launch: Option<AttemptLaunchMetadata>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub judged_attempt_id: Option<AttemptId>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub takeover_lineage: Option<TakeoverLineage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub superseded_by_fence: Option<u64>,
}
