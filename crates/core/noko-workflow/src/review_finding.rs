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

/// A finding captured from a host-accepted review execution, in source order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplayFinding {
    pub id: String,
    pub issue_reference: Option<String>,
    pub workflow_mode: Option<String>,
    pub source_review_step_id: String,
    pub source_step_execution_id: String,
    pub source_execution_attempt: u32,
    pub target_step_id: Option<String>,
    pub file_path: Option<String>,
    pub line: Option<i64>,
    pub severity: String,
    pub message: String,
    pub feedback: Option<String>,
    pub status: String,
    pub originating_session_id: String,
    pub created_at: String,
}

/// Host-owned provenance of an accepted review execution.
pub struct FindingSource<'a> {
    pub session_id: &'a str,
    pub step_id: &'a str,
    pub execution_id: &'a str,
    pub attempt: u32,
    pub accepted_at: &'a str,
    pub payload: &'a serde_json::Value,
}

fn first_string(pairs: &[(&serde_json::Value, &str)]) -> Option<String> {
    pairs.iter().find_map(|(value, key)| {
        value
            .get(*key)?
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned)
    })
}

/// Extract findings from accepted output; caller must verify execution and gate provenance.
#[must_use]
pub fn extract_findings(source: &FindingSource<'_>) -> Vec<ReplayFinding> {
    let Some(values) = source
        .payload
        .get("findings")
        .and_then(serde_json::Value::as_array)
    else {
        return Vec::new();
    };
    values
        .iter()
        .enumerate()
        .filter_map(|(index, value)| {
            let severity = match value
                .get("severity")?
                .as_str()?
                .trim()
                .to_ascii_lowercase()
                .as_str()
            {
                "high" | "blocker" | "critical" => "high",
                "mid" | "medium" | "major" => "mid",
                "low" | "minor" => "low",
                _ => return None,
            };
            let message = first_string(&[
                (value, "message"),
                (value, "requiredChange"),
                (value, "feedback"),
                (value, "evidence"),
                (value, "userImpact"),
            ])?;
            let line = value.get("line").and_then(|v| {
                v.as_i64().or_else(|| {
                    v.as_f64()
                        .filter(|n| {
                            n.fract() == 0.0 && *n >= i64::MIN as f64 && *n < -(i64::MIN as f64)
                        })
                        .map(|n| n as i64)
                })
            });
            Some(ReplayFinding {
                id: format!(
                    "{}-{}-attempt-{}-finding-{}",
                    source.session_id,
                    source.step_id,
                    source.attempt,
                    index + 1
                ),
                issue_reference: first_string(&[
                    (value, "issueReference"),
                    (source.payload, "issueReference"),
                    (source.payload, "issue"),
                ]),
                workflow_mode: first_string(&[
                    (value, "workflowMode"),
                    (source.payload, "workflowMode"),
                    (source.payload, "mode"),
                ]),
                source_review_step_id: source.step_id.to_owned(),
                source_step_execution_id: source.execution_id.to_owned(),
                source_execution_attempt: source.attempt,
                target_step_id: first_string(&[
                    (value, "targetStepId"),
                    (value, "targetStep"),
                    (value, "stepId"),
                ]),
                file_path: first_string(&[(value, "filePath"), (value, "file"), (value, "path")]),
                line,
                severity: severity.to_owned(),
                message,
                feedback: first_string(&[
                    (value, "feedback"),
                    (value, "requiredChange"),
                    (value, "userImpact"),
                ]),
                status: "open".into(),
                originating_session_id: source.session_id.to_owned(),
                created_at: source.accepted_at.to_owned(),
            })
        })
        .collect()
}

/// Return the exact upstream replay variables, preserving the source finding order.
#[must_use]
pub fn replay_variables(
    findings: &[ReplayFinding],
    target_step_id: &str,
) -> serde_json::Map<String, serde_json::Value> {
    use serde_json::{Value, json};
    let selected: Vec<_> = findings
        .iter()
        .filter(|f| {
            f.status == "open"
                && matches!(f.severity.as_str(), "high" | "mid")
                && f.target_step_id
                    .as_deref()
                    .is_none_or(|target| target == target_step_id)
        })
        .collect();
    let mut result = serde_json::Map::new();
    if selected.is_empty() {
        return result;
    }
    let mut items = Vec::new();
    let mut lines = Vec::new();
    for f in selected {
        let mut item = serde_json::Map::new();
        for (key, value) in [
            ("id", &f.id),
            ("severity", &f.severity),
            ("sourceReviewStepId", &f.source_review_step_id),
            ("sourceStepExecutionId", &f.source_step_execution_id),
            ("message", &f.message),
        ] {
            item.insert(key.into(), json!(value));
        }
        for (key, value) in [
            ("issueReference", &f.issue_reference),
            ("workflowMode", &f.workflow_mode),
            ("targetStepId", &f.target_step_id),
            ("filePath", &f.file_path),
            ("feedback", &f.feedback),
        ] {
            if let Some(value) = value {
                item.insert(key.into(), json!(value));
            }
        }
        if let Some(line) = f.line {
            item.insert("line".into(), json!(line as f64));
        }
        let location = [f.file_path.clone(), f.line.map(|line| line.to_string())]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>()
            .join(":");
        let mut text = format!("- [{}]", f.severity);
        if !location.is_empty() {
            text.push(' ');
            text.push_str(&location);
        }
        text.push(' ');
        text.push_str(&f.message);
        if let Some(feedback) = &f.feedback {
            text.push_str(" Feedback: ");
            text.push_str(feedback);
        }
        items.push(Value::Object(item));
        lines.push(text);
    }
    result.insert("priorReviewFindings".into(), Value::Array(items));
    result.insert("priorReviewFeedback".into(), json!(lines.join("\n")));
    result
}
