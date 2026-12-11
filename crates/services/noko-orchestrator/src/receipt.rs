//! Typed completion receipts contain no untrusted prose.
use crate::ids::{DroneId, OutputRefId};
use noko_tasks::TopicId;
use serde::{Deserialize, Serialize};

/// Terminal outcome of an attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DroneTerminalStatus {
    Completed,
    FailedStalled,
    FailedError,
    Cancelled,
}
/// Bounded summary of an attempt, without free text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DroneCompletionReceipt {
    #[serde(rename = "d", alias = "drone_id")]
    pub drone_id: DroneId,
    #[serde(rename = "t", alias = "topic")]
    pub topic: TopicId,
    #[serde(rename = "s", alias = "status")]
    pub status: DroneTerminalStatus,
    #[serde(rename = "x", alias = "exit_code")]
    pub exit_code: Option<i32>,
    #[serde(rename = "n", alias = "steps_completed")]
    pub steps_completed: u32,
    #[serde(rename = "a", alias = "artifact_count")]
    pub artifact_count: u32,
    #[serde(rename = "o", alias = "output_ref")]
    pub output_ref: OutputRefId,
}

/// Failure to serialize a receipt within its metadata budget.
#[derive(Debug, thiserror::Error)]
pub enum ReceiptError {
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("receipt exceeds 256 bytes")]
    TooLarge,
}

impl DroneCompletionReceipt {
    /// Serialize a receipt, enforcing the 256-byte metadata limit.
    pub fn to_bounded_json(&self) -> Result<String, ReceiptError> {
        let json = serde_json::to_string(self)?;
        if json.len() > 256 {
            return Err(ReceiptError::TooLarge);
        }
        Ok(json)
    }
}
