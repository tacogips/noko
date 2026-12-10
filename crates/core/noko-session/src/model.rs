//! Session domain identifiers and persisted models.

use chrono::{DateTime, Utc};
use noko_workflow::{
    loop_evidence::RecoveryLineage,
    model::ids::{NodeId, StepId, TransitionLabel, WorkflowId},
};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use serde_json::Value;
use std::{collections::BTreeMap, fmt, str::FromStr};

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
    Skipped,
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

/// Original execution and message identities for an imported execution.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportedExecutionSource {
    pub session_id: SessionId,
    pub execution_id: ExecutionId,
    pub communication_ids: BTreeMap<CommunicationId, CommunicationId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handover_id: Option<String>,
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
/// Host-published proof that an execution passed the checked review gate publisher.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AcceptedReviewReceipt {
    pub gate_id: String,
    pub workflow_digest: String,
    pub output_digest: String,
}

impl StepExecution {
    fn set_metadata_value(&mut self, key: &str, value: Value) {
        if !self.metadata.is_object() {
            self.metadata = serde_json::json!({});
        }
        if let Some(object) = self.metadata.as_object_mut() {
            object.insert(key.to_owned(), value);
        }
    }
    /// Decode a host-published review acceptance receipt.
    pub fn accepted_review_receipt(
        &self,
    ) -> Result<Option<AcceptedReviewReceipt>, serde_json::Error> {
        self.metadata
            .get("acceptedReviewReceipt")
            .map(|value| serde_json::from_value(value.clone()))
            .transpose()
    }
    /// Store a host-published receipt alongside execution completion.
    pub fn set_accepted_review_receipt(
        &mut self,
        receipt: &AcceptedReviewReceipt,
    ) -> Result<(), serde_json::Error> {
        self.set_metadata_value("acceptedReviewReceipt", serde_json::to_value(receipt)?);
        Ok(())
    }
    /// Decode provenance strictly, distinguishing absent metadata from malformed data.
    pub fn imported_execution_source(
        &self,
    ) -> Result<Option<ImportedExecutionSource>, serde_json::Error> {
        self.metadata
            .get("importedFrom")
            .map(|value| serde_json::from_value(value.clone()))
            .transpose()
    }
    /// Read `importedFrom` metadata.
    pub fn imported_from(&self) -> Option<Value> {
        self.metadata.get("importedFrom").cloned()
    }
    /// Set `importedFrom` metadata.
    pub fn set_imported_from(&mut self, value: Value) {
        self.set_metadata_value("importedFrom", value);
    }
    /// Read `recentBackendEvents` metadata.
    pub fn recent_backend_events(&self) -> Option<Value> {
        self.metadata.get("recentBackendEvents").cloned()
    }
    /// Set `recentBackendEvents` metadata.
    pub fn set_recent_backend_events(&mut self, value: Value) {
        self.set_metadata_value("recentBackendEvents", value);
    }
    /// Read `streamedResponseText` metadata.
    pub fn streamed_response_text(&self) -> Option<String> {
        self.metadata
            .get("streamedResponseText")
            .and_then(Value::as_str)
            .map(str::to_owned)
    }
    /// Set `streamedResponseText` metadata.
    pub fn set_streamed_response_text(&mut self, value: String) {
        self.set_metadata_value("streamedResponseText", value.into());
    }
    /// Read `pendingRoutePublication` metadata.
    pub fn pending_route_publication(&self) -> Option<Value> {
        self.metadata.get("pendingRoutePublication").cloned()
    }
    /// Set `pendingRoutePublication` metadata.
    pub fn set_pending_route_publication(&mut self, value: Value) {
        self.set_metadata_value("pendingRoutePublication", value);
    }
    /// Return the publisher's selected transition label for a completed execution.
    #[must_use]
    pub fn selected_transition_label(&self) -> Option<TransitionLabel> {
        if self.status != ExecutionStatus::Completed {
            return None;
        }
        self.metadata
            .get("selectedTransitionLabel")
            .and_then(Value::as_str)
            .and_then(|label| label.parse().ok())
    }
    /// Record the trusted publication result without inventing legacy labels.
    pub fn set_selected_transition_label(&mut self, label: Option<&TransitionLabel>) {
        if let Some(label) = label {
            self.set_metadata_value("selectedTransitionLabel", label.as_str().into());
        } else if let Some(metadata) = self.metadata.as_object_mut() {
            metadata.remove("selectedTransitionLabel");
        }
    }
    /// Read `completesRootWithoutOutput` metadata.
    pub fn completes_root_without_output(&self) -> Option<bool> {
        self.metadata
            .get("completesRootWithoutOutput")
            .and_then(Value::as_bool)
    }
    /// Set `completesRootWithoutOutput` metadata.
    pub fn set_completes_root_without_output(&mut self, value: bool) {
        self.set_metadata_value("completesRootWithoutOutput", value.into());
    }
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
    /// Label of the authored transition that delivered this message.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transition_condition: Option<String>,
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
    /// Return the deterministic parent communication identifier.
    pub fn parent_communication_id(&self) -> Result<CommunicationId, crate::store::StoreError> {
        if self.0.len() != 64
            || !self
                .0
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(crate::store::StoreError::InvalidId);
        }
        CommunicationId::new(format!("nested-{}", &self.0[..32]))
            .map_err(|_| crate::store::StoreError::InvalidId)
    }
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_receipt_digest: Option<String>,
}
impl NestedInvocation {
    /// Whether execution and delivery are fenced for recovery.
    pub fn is_fenced(&self) -> bool {
        self.phase == NestedInvocationPhase::RecoveryRequired || self.recovery_reason.is_some()
    }
    /// Return the recorded reason or a deterministic legacy diagnostic.
    pub fn effective_recovery_reason(&self) -> Option<&str> {
        self.recovery_reason.as_deref().or_else(|| {
            (self.phase == NestedInvocationPhase::RecoveryRequired)
                .then_some("recovery_required: legacy fence without recorded reason")
        })
    }
}

/// Execution metadata key recording that an operator accepted the unknown effect
/// of an interrupted attempt so that its step may run again.
pub const INTERRUPTION_ACKNOWLEDGEMENT_KEY: &str = "interruptionAcknowledgement";

/// A branch step that was interrupted before its effect was settled.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InterruptedStep {
    pub session_id: SessionId,
    pub step_id: noko_workflow::model::StepId,
    pub execution_id: ExecutionId,
}
