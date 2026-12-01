//! Durable local fanout journal contract shared by planner and claimed stores.
use crate::{ExecutionId, NestedReservation};
use noko_workflow::model::StepId;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A single ordered, immutable local branch and its concrete reservation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalFanoutBranch {
    pub index: usize,
    pub item: Value,
    pub reservation: NestedReservation,
}

/// Complete pinned plan for one running parent execution.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalFanoutWave {
    pub execution: ExecutionId,
    pub group: String,
    pub join: StepId,
    /// Authored local branch entry, pinned before admission.
    pub entry: StepId,
    /// Exact accepted input from which this wave was selected.
    pub input: Value,
    pub context: Option<Value>,
    pub branches: Vec<LocalFanoutBranch>,
}

/// Immutable terminal result recorded before a branch can be joined.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LocalFanoutReceipt {
    pub status: LocalFanoutStatus,
    pub output: Option<Value>,
}

/// Terminal result kinds supported by local fanout.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LocalFanoutStatus {
    Completed,
    Failed,
}
