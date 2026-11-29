//! Merge findings deterministically without losing first-seen order.
use std::collections::HashMap;

/// Finding priority; unknown imported values fail closed as high.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Severity {
    Low,
    Medium,
    High,
    Critical,
}
impl Severity {
    #[must_use]
    pub fn from_external(value: &str) -> Self {
        match value.to_ascii_lowercase().as_str() {
            "low" => Self::Low,
            "medium" => Self::Medium,
            "critical" => Self::Critical,
            _ => Self::High,
        }
    }
}
/// Finding resolution state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Open,
    Resolved,
    Dismissed,
}
/// Finding identity and optional details supplied by a source.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    pub fingerprint: String,
    pub severity: Severity,
    pub status: Status,
    pub gate_id: Option<String>,
    pub source_step_execution_id: Option<String>,
    pub target_step_id: Option<String>,
    pub file_path: Option<String>,
    pub line: Option<u64>,
    pub message: Option<String>,
    pub feedback: Option<String>,
}
impl Finding {
    #[must_use]
    pub fn blocks_completion(&self) -> bool {
        self.status == Status::Open && self.severity >= Severity::High
    }
}
/// Merge duplicate fingerprints while preserving first-seen order and details.
#[must_use]
pub fn merge_findings(findings: impl IntoIterator<Item = Finding>) -> Vec<Finding> {
    let mut positions = HashMap::new();
    let mut result: Vec<Finding> = Vec::new();
    for item in findings {
        if let Some(&position) = positions.get(&item.fingerprint) {
            let current: &mut Finding = &mut result[position];
            current.severity = current.severity.max(item.severity);
            if item.status == Status::Open {
                current.status = Status::Open;
            }
            if current.gate_id.is_none() {
                current.gate_id = item.gate_id;
            }
            if current.source_step_execution_id.is_none() {
                current.source_step_execution_id = item.source_step_execution_id;
            }
            if current.target_step_id.is_none() {
                current.target_step_id = item.target_step_id;
            }
            if current.file_path.is_none() {
                current.file_path = item.file_path;
            }
            if current.line.is_none() {
                current.line = item.line;
            }
            if current.message.is_none() {
                current.message = item.message;
            }
            if current.feedback.is_none() {
                current.feedback = item.feedback;
            }
        } else {
            positions.insert(item.fingerprint.clone(), result.len());
            result.push(item);
        }
    }
    result
}
