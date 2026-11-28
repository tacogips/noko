//! Routine domain records and completion tracking.
use crate::{OverlapSettings, RoutineError};
use noko_clock::InstantUtc;
use serde::{Deserialize, Serialize};

/// Lifecycle status of a routine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RoutineStatus {
    Active,
    Disabled,
    Completed,
}

/// A routine and its execution metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoutineRecord {
    pub id: String,
    pub name: String,
    pub task: String,
    pub schedule: String,
    pub workflow: String,
    pub bot_id: Option<String>,
    pub remote: Option<String>,
    pub completion_criteria: Option<String>,
    pub timezone: Option<String>,
    pub deactivate_workflow_on_completion: bool,
    pub overlap: Option<OverlapSettings>,
    pub instruction: Option<String>,
    pub status: RoutineStatus,
    pub last_run_at: Option<InstantUtc>,
    pub run_count: u64,
    pub created_at: InstantUtc,
    pub updated_at: InstantUtc,
}

/// Optional routine listing constraints.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RoutineFilter {
    pub status: Option<RoutineStatus>,
    pub limit: Option<u32>,
}

impl RoutineFilter {
    /// Validate the optional listing limit.
    pub fn validate(&self) -> Result<(), RoutineError> {
        if let Some(limit) = self.limit
            && !(1..=1000).contains(&limit)
        {
            return Err(RoutineError::InvalidLimit(limit));
        }
        Ok(())
    }
}

/// Record completion without moving the latest completion timestamp backwards.
pub fn record_run_completion(record: &mut RoutineRecord, at: InstantUtc) {
    record.last_run_at = Some(record.last_run_at.map_or(at, |old| old.max(at)));
    record.run_count = record.run_count.saturating_add(1);
}
