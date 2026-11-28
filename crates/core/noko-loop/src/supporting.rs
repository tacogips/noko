//! Supporting deterministic loop projections.
use crate::{EvidenceManifest, EvidenceRequirement, GateDecision, GateResult, Notifications};
use noko_session::model::{SessionSnapshot, SessionStatus};
use serde_json::{Value, json};
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CostAccumulator {
    pub tokens: i64,
    pub cost: i64,
}
impl CostAccumulator {
    pub fn add(&mut self, tokens: i64, cost: i64) {
        self.tokens = self.tokens.saturating_add(tokens);
        self.cost = self.cost.saturating_add(cost);
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct JsonChange {
    pub path: String,
    pub before: Option<Value>,
    pub after: Option<Value>,
}
#[must_use]
pub fn structural_diff(before: &Value, after: &Value) -> Vec<JsonChange> {
    fn walk(
        path: &str,
        before: Option<&Value>,
        after: Option<&Value>,
        changes: &mut Vec<JsonChange>,
    ) {
        if before == after {
            return;
        }
        if let (Some(Value::Object(a)), Some(Value::Object(b))) = (before, after) {
            let keys: std::collections::BTreeSet<_> = a.keys().chain(b.keys()).collect();
            for key in keys {
                let escaped = key.replace('~', "~0").replace('/', "~1");
                walk(
                    &format!("{path}/{escaped}"),
                    a.get(key),
                    b.get(key),
                    changes,
                );
            }
        } else if let (Some(Value::Array(a)), Some(Value::Array(b))) = (before, after) {
            for i in 0..a.len().max(b.len()) {
                walk(&format!("{path}/{i}"), a.get(i), b.get(i), changes);
            }
        } else {
            changes.push(JsonChange {
                path: path.into(),
                before: before.cloned(),
                after: after.cloned(),
            });
        }
    }
    let mut changes = vec![];
    walk("", Some(before), Some(after), &mut changes);
    changes
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegressionVerdict {
    Improved,
    Unchanged,
    Regressed,
}
#[must_use]
pub fn regression_verdict(before: &GateResult, after: &GateResult) -> RegressionVerdict {
    fn score(g: &GateResult) -> (u8, u64, u64, u64) {
        (
            match g.decision {
                GateDecision::Accepted => 0,
                GateDecision::Skipped => 1,
                GateDecision::NeedsWork => 2,
                GateDecision::Rejected => 3,
            },
            g.severity_counts.high,
            g.severity_counts.medium,
            g.severity_counts.low,
        )
    }
    match score(after).cmp(&score(before)) {
        std::cmp::Ordering::Less => RegressionVerdict::Improved,
        std::cmp::Ordering::Equal => RegressionVerdict::Unchanged,
        std::cmp::Ordering::Greater => RegressionVerdict::Regressed,
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoopOutcome {
    pub status: String,
    pub message: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Notification {
    pub enabled: bool,
    pub status: String,
    pub message: String,
}
#[must_use]
pub fn build_notification(outcome: &LoopOutcome, config: &Notifications) -> Notification {
    Notification {
        enabled: config.enabled,
        status: outcome.status.clone(),
        message: outcome.message.clone(),
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionOverview {
    pub session_id: String,
    pub status: SessionStatus,
    pub executions: usize,
    pub tokens: i64,
    pub cost: i64,
}
#[must_use]
pub fn session_overview(snapshot: &SessionSnapshot) -> SessionOverview {
    let mut total = CostAccumulator::default();
    for execution in &snapshot.executions {
        total.add(execution.tokens, execution.cost);
    }
    SessionOverview {
        session_id: snapshot.session_id.to_string(),
        status: snapshot.status,
        executions: snapshot.executions.len(),
        tokens: total.tokens,
        cost: total.cost,
    }
}
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WorkflowStats {
    pub sessions: usize,
    pub completed: usize,
    pub failed: usize,
    pub executions: usize,
    pub tokens: i64,
    pub cost: i64,
}
#[must_use]
pub fn workflow_stats(snapshots: &[SessionSnapshot]) -> WorkflowStats {
    let mut result = WorkflowStats::default();
    for snapshot in snapshots {
        let overview = session_overview(snapshot);
        result.sessions += 1;
        result.completed += usize::from(snapshot.status == SessionStatus::Completed);
        result.failed += usize::from(snapshot.status == SessionStatus::Failed);
        result.executions += overview.executions;
        result.tokens = result.tokens.saturating_add(overview.tokens);
        result.cost = result.cost.saturating_add(overview.cost);
    }
    result
}
#[must_use]
pub fn project_evidence(
    snapshot: &SessionSnapshot,
    requirements: &[EvidenceRequirement],
) -> EvidenceManifest {
    let mut steps: Vec<Value> = snapshot
        .executions
        .iter()
        .map(|e| json!({"stepId": e.step_id, "executionId": e.execution_id, "status": e.status}))
        .collect();
    steps.sort_by_key(Value::to_string);
    let mut verification: Vec<Value> = requirements
        .iter()
        .map(|r| json!({"name": r.name, "required": r.required}))
        .collect();
    verification.sort_by_key(Value::to_string);
    EvidenceManifest {
        schema_version: 1,
        manifest_id: snapshot.session_id.to_string(),
        workflow_id: snapshot.workflow_id.to_string(),
        session_id: snapshot.session_id.to_string(),
        workflow_source: Value::Null,
        workflow_definition_digest: None,
        variables_digest: None,
        worktree: None,
        policy: Value::Null,
        recovery: snapshot.recovery_lineage.clone(),
        convergence: None,
        costs: vec![],
        cost_summary: None,
        steps,
        gates: vec![],
        artifacts: vec![],
        changed_files: vec![],
        commands: vec![],
        verification,
        workflow_mutation: None,
        implementation_plans: vec![],
        residual_risks: vec![],
        redaction: Value::Null,
        created_at: snapshot.created_at.to_rfc3339(),
        updated_at: snapshot.updated_at.to_rfc3339(),
    }
}
