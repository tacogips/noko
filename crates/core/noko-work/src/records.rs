//! Work decisions and their typed handover linkage.
use crate::ids::{AttemptId, DecisionId, EvidenceId, HandoverId, TaskId};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Source of a decision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DecisionProducer {
    System,
    DeterministicDirector,
    AgentDirector,
    Human,
}

/// Reason for waiting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum WaitReason {
    Human,
    Other { reason: String },
}

/// Placement selected for a handover successor.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum TakeoverPlacement {
    Local,
    Worker { host_id: String },
}

/// A decision's operation and its associated data.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DecisionKind {
    Start,
    Resume,
    Rerun {
        from_step_id: Option<String>,
    },
    Recover {
        from_gate_id: Option<String>,
    },
    Replan {
        instruction: String,
    },
    Wait {
        wait: WaitReason,
    },
    ProposeWorkflowChange {
        proposal: Value,
    },
    Accept,
    Reject {
        reason: String,
    },
    Cancel,
    Stop {
        violation: String,
    },
    Handover {
        handover_reason: String,
    },
    Answer {
        handover_id: HandoverId,
        question_id: String,
        answer: Value,
    },
    Takeover {
        handover_id: HandoverId,
        placement: TakeoverPlacement,
    },
}

/// An immutable decision on a task.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Decision {
    pub id: DecisionId,
    pub task_id: TaskId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attempt_id: Option<AttemptId>,
    pub producer: DecisionProducer,
    pub kind: DecisionKind,
    pub reason: String,
    pub caused_by: Vec<EvidenceId>,
    pub created_at: DateTime<Utc>,
}
impl Decision {
    /// Compare a replay's semantic content while ignoring creation time.
    #[must_use]
    pub fn equal_ignoring_created_at(&self, other: &Self) -> bool {
        self.id == other.id
            && self.task_id == other.task_id
            && self.attempt_id == other.attempt_id
            && self.producer == other.producer
            && self.kind == other.kind
            && self.reason == other.reason
            && self.caused_by == other.caused_by
    }
}
