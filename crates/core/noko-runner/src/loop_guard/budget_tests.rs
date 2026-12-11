//! Token and session-attempt bounds on a prepared snapshot. The run test with a
//! usage-reporting backend is `tests/riela_loop/budget.rs`.

use chrono::Utc;
use noko_session::{FailureKind, SessionSnapshot, SessionStatus};
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{
        DefaultValidator, NodePayloads, PluginCatalog, ValidatedWorkflow, ValidationContext,
    },
};
use serde_json::{Value, json};

use super::{BUDGET_KEY, enforce_budget};

fn budgeted(budget: Value) -> ValidatedWorkflow {
    let authored = json!({
        "id": "fixture",
        "loop": {"budget": budget},
        "nodes": [{"id": "node", "kind": "agent"}],
        "steps": [{"id": "only", "nodeId": "node"}],
    });
    let source =
        noko_workflow::validate::validate_authored_bytes(&serde_json::to_vec(&authored).unwrap())
            .unwrap();
    let catalog = PluginCatalog::default();
    DefaultValidator
        .validate_with_payloads(
            WorkflowDefinition::materialize(source).unwrap(),
            &NodePayloads::new(),
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap()
}

fn snapshot(tokens: u64, attempt: u64) -> SessionSnapshot {
    let now = Utc::now();
    serde_json::from_value(json!({
        "sessionId": "fixture", "rootSessionId": "fixture", "parentSessionId": null,
        "workflowId": "fixture", "status": "running", "failureKind": null,
        "currentStepId": "only", "createdAt": now, "updatedAt": now,
        "executions": [{
            "executionId": "first", "stepId": "only", "nodeId": "node", "attempt": 1,
            "status": "completed", "failureKind": null, "failureReason": null,
            "inputSnapshot": {}, "acceptedOutput": null, "outputDigest": null,
            "startedAt": now, "completedAt": now, "tokens": tokens, "cost": 0,
            "durationMs": 0, "backend": null, "metadata": {}
        }],
        "messages": [], "variables": {},
        "recoveryLineage": {
            "entryMode": "rerun", "inputReusePolicy": "none", "attemptNumber": attempt
        },
        "metadata": {}
    }))
    .unwrap()
}

fn assert_exceeded(budget: Value, tokens: u64, attempt: u64, visited: u64, kind: &str) {
    let mut session = snapshot(tokens, attempt);
    assert!(enforce_budget(
        &budgeted(budget),
        &mut session,
        visited,
        Utc::now()
    ));
    assert_eq!(session.status, SessionStatus::Failed);
    assert_eq!(session.failure_kind, Some(FailureKind::BudgetExceeded));
    assert_eq!(session.metadata[BUDGET_KEY]["violationKind"], kind);
}

#[test]
fn total_token_bound_applies_after_a_step_has_run() {
    let budget = json!({"maxTotalTokens": 10});
    assert_exceeded(budget.clone(), 11, 1, 1, "tokensExceeded");
    let mut entry = snapshot(11, 1);
    assert!(!enforce_budget(
        &budgeted(budget),
        &mut entry,
        0,
        Utc::now()
    ));
}

#[test]
fn session_attempt_bound_fails_at_entry_even_when_warn_is_declared() {
    let budget = json!({"maxSessionAttempts": 2, "onExceeded": "warn"});
    assert_exceeded(budget.clone(), 0, 3, 0, "attemptsExceeded");
    let mut within = snapshot(0, 2);
    assert!(!enforce_budget(
        &budgeted(budget),
        &mut within,
        0,
        Utc::now()
    ));
}
