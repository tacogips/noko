//! Session domain identifiers and persisted models.

use chrono::{DateTime, Utc};
use noko_workflow::{
    loop_evidence::RecoveryLineage,
    model::ids::{NodeId, StepId, WorkflowId},
};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use serde_json::Value;
use std::{fmt, str::FromStr};

/// Error returned when constructing an invalid identifier.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("invalid {0}")]
pub struct InvalidId(pub &'static str);

macro_rules! id {
    ($name:ident, $label:literal, $valid:expr) => {
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(String);
        impl $name {
            /// Validate an identifier before use.
            pub fn new(value: impl Into<String>) -> Result<Self, InvalidId> {
                let value = value.into();
                if ($valid)(&value) {
                    Ok(Self(value))
                } else {
                    Err(InvalidId($label))
                }
            }
            /// Return the validated identifier.
            #[must_use]
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }
        impl FromStr for $name {
            type Err = InvalidId;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                Self::new(s)
            }
        }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(&self.0)
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                Self::new(String::deserialize(deserializer)?).map_err(de::Error::custom)
            }
        }
    };
}
fn valid_session(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && !value.contains("..")
        && value
            .bytes()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric())
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}
fn valid_other(value: &str) -> bool {
    !value.trim().is_empty() && !value.chars().any(char::is_control)
}
id!(SessionId, "session id", valid_session);
id!(ExecutionId, "execution id", valid_other);
id!(CommunicationId, "communication id", valid_other);
id!(BackendSessionId, "backend session id", valid_other);

/// Session lifecycle state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionStatus {
    Created,
    Running,
    Suspended,
    Completed,
    Failed,
    Cancelled,
}
impl SessionStatus {
    /// Whether the session has reached a terminal state.
    #[must_use]
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }
}
/// Step execution lifecycle state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExecutionStatus {
    Running,
    Completed,
    Failed,
    Cancelled,
}
/// Reason a session or execution failed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FailureKind {
    AdapterFailure,
    PolicyBlocked,
    NodeTimeout,
    PromptTooLarge,
    MaxStepsExceeded,
    BudgetExceeded,
    LoopNotConverging,
    Stalled,
    CrossWorkflowDispatchFailed,
    FanoutDispatchFailed,
    Cancelled,
    InvalidOutput,
    Unknown(String),
}
/// Delivery consumption state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MessageLifecycleStatus {
    Delivered,
    Consumed,
}
/// Message routing kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MessageDeliveryKind {
    Direct,
    Broadcast,
    Fanout,
    CrossWorkflow,
}

/// A single step execution and its persisted result.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepExecution {
    pub execution_id: ExecutionId,
    pub step_id: StepId,
    pub node_id: NodeId,
    pub attempt: u32,
    pub status: ExecutionStatus,
    pub failure_kind: Option<FailureKind>,
    pub failure_reason: Option<String>,
    pub input_snapshot: Value,
    pub accepted_output: Option<Value>,
    pub output_digest: Option<String>,
    pub started_at: DateTime<Utc>,
    pub completed_at: Option<DateTime<Utc>>,
    pub tokens: i64,
    pub cost: i64,
    pub duration_ms: i64,
    pub backend: Option<String>,
    pub metadata: Value,
}
/// A message delivered between workflow steps.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkflowMessage {
    pub communication_id: CommunicationId,
    pub from_step_id: StepId,
    pub to_step_id: StepId,
    pub source_step_execution_id: ExecutionId,
    pub lifecycle_status: MessageLifecycleStatus,
    pub delivery_kind: MessageDeliveryKind,
    pub payload: Value,
    pub created_order: u64,
    pub created_at: DateTime<Utc>,
}
/// Complete persisted session state.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSnapshot {
    pub session_id: SessionId,
    pub root_session_id: SessionId,
    pub parent_session_id: Option<SessionId>,
    pub workflow_id: WorkflowId,
    pub status: SessionStatus,
    pub failure_kind: Option<FailureKind>,
    pub current_step_id: Option<StepId>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    pub executions: Vec<StepExecution>,
    pub messages: Vec<WorkflowMessage>,
    pub variables: Value,
    pub recovery_lineage: Option<RecoveryLineage>,
    pub metadata: Value,
}
/// Short name for the persisted snapshot.
pub type Snapshot = SessionSnapshot;

/// Type of nested workflow dispatch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum NestedInvocationKind {
    CrossWorkflow,
    DynamicWorkflow,
    Fanout,
}
/// Journal phases in increasing precedence.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum NestedInvocationPhase {
    Prepared,
    ChildTerminal,
    Delivered,
    RecoveryRequired,
}
/// Digest identity for a nested invocation.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct InvocationKey(pub String);
impl InvocationKey {
    /// Derive a key from the length-prefixed parent, execution and branch identifiers.
    #[must_use]
    pub fn derive(parent: &SessionId, execution: &ExecutionId, branch: &str) -> Self {
        let mut context = ring::digest::Context::new(&ring::digest::SHA256);
        for part in [parent.as_str(), execution.as_str(), branch] {
            context.update(&(part.len() as u64).to_be_bytes());
            context.update(part.as_bytes());
        }
        let digest = context.finish();
        Self(
            digest
                .as_ref()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect(),
        )
    }
}
/// Immutable reservation used for idempotent dispatch.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NestedReservation {
    pub key: InvocationKey,
    pub parent_session_id: SessionId,
    pub source_step_execution_id: ExecutionId,
    pub branch_id: String,
    pub kind: NestedInvocationKind,
    pub child_session_id: SessionId,
    pub metadata: Value,
}
/// A journal entry created from a reservation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NestedInvocation {
    pub reservation: NestedReservation,
    pub phase: NestedInvocationPhase,
}
