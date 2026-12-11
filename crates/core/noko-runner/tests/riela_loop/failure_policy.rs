use noko_runner::runner::execution::SequentialRunError;
use noko_session::{ExecutionStatus, FailureKind, SessionStatus};
use serde_json::{Value, json};

use crate::harness::{Attempt, Case, gate, gate_step, step, workflow};

fn with_policy(mut step: Value, policy: &str) -> Value {
    step["failurePolicy"] = json!(policy);
    step
}

fn two_steps(policy: Option<&str>, label: Option<&str>) -> Value {
    let first = step("advisory", &[("done", label)]);
    let first = match policy {
        Some(policy) => with_policy(first, policy),
        None => first,
    };
    workflow(None, vec![first, step("done", &[])])
}

#[tokio::test]
async fn advisory_failure_continues_with_an_empty_payload() {
    for kind in [
        FailureKind::AdapterFailure,
        FailureKind::NodeTimeout,
        FailureKind::PolicyBlocked,
    ] {
        let outcome = Case::new(two_steps(Some("advisory"), None), 4)
            .script("advisory", vec![Attempt::Fail(kind.clone())])
            .run()
            .await;
        assert!(outcome.result.is_ok(), "{kind:?}");
        assert_eq!(outcome.steps(), ["advisory", "done"], "{kind:?}");
        assert_eq!(
            outcome.statuses(),
            [ExecutionStatus::Failed, ExecutionStatus::Completed]
        );
        assert_eq!(outcome.snapshot.executions[0].failure_kind, Some(kind));
        assert_eq!(outcome.state(), (SessionStatus::Completed, None));
        assert_eq!(outcome.inputs[1].1, [json!({})]);
    }
}

#[tokio::test]
async fn default_and_explicit_fail_stop_the_session() {
    for policy in [None, Some("fail")] {
        let outcome = Case::new(two_steps(policy, None), 4)
            .script("advisory", vec![Attempt::Fail(FailureKind::AdapterFailure)])
            .run()
            .await;
        assert!(matches!(outcome.result, Err(SequentialRunError::Step(_))));
        assert_eq!(outcome.steps(), ["advisory"], "{policy:?}");
        assert_eq!(
            outcome.state(),
            (SessionStatus::Failed, Some(FailureKind::AdapterFailure))
        );
    }
}

#[tokio::test]
async fn cancellation_and_rejected_output_are_never_advisory() {
    for kind in [FailureKind::Cancelled, FailureKind::InvalidOutput] {
        let outcome = Case::new(two_steps(Some("advisory"), None), 4)
            .script("advisory", vec![Attempt::Fail(kind.clone())])
            .run()
            .await;
        assert!(outcome.result.is_err(), "{kind:?}");
        assert_eq!(outcome.steps(), ["advisory"], "{kind:?}");
        assert_eq!(outcome.state(), (SessionStatus::Failed, Some(kind)));
    }
}

#[tokio::test]
async fn advisory_failure_does_not_follow_a_labeled_route() {
    let outcome = Case::new(two_steps(Some("advisory"), Some("ready")), 4)
        .script("advisory", vec![Attempt::Fail(FailureKind::AdapterFailure)])
        .run()
        .await;
    assert_eq!(outcome.steps(), ["advisory"]);
    assert_eq!(
        outcome.state(),
        (SessionStatus::Failed, Some(FailureKind::AdapterFailure))
    );
    assert!(outcome.snapshot.messages.is_empty());
}

#[tokio::test]
async fn an_advisory_gate_failure_is_a_skipped_visit_that_resets_findings() {
    let skipping = workflow(
        Some(json!({"convergence": {"maxRepeatedFindingRounds": 2}})),
        vec![
            gate_step("review-a", &[("optional", None)]),
            with_policy(gate_step("optional", &[("review-b", None)]), "advisory"),
            gate_step("review-b", &[("done", None)]),
            step("done", &[]),
        ],
    );
    let outcome = Case::new(skipping, 5)
        .script("review-a", vec![gate("needs_work", &["same"])])
        .script("optional", vec![Attempt::Fail(FailureKind::AdapterFailure)])
        .script("review-b", vec![gate("needs_work", &["same"])])
        .run()
        .await;
    assert_eq!(outcome.state(), (SessionStatus::Completed, None));
    assert_eq!(
        outcome.statuses(),
        [
            ExecutionStatus::Completed,
            ExecutionStatus::Failed,
            ExecutionStatus::Completed,
            ExecutionStatus::Completed,
        ]
    );
    assert!(outcome.stalls().is_empty());
}

#[tokio::test]
async fn advisory_gate_failures_count_toward_the_declared_visit_cap() {
    let capped = workflow(
        Some(json!({"convergence": {"maxGateVisits": 1}})),
        vec![with_policy(
            gate_step("review", &[("review", None)]),
            "advisory",
        )],
    );
    let outcome = Case::new(capped, 6)
        .script(
            "review",
            vec![
                Attempt::Fail(FailureKind::AdapterFailure),
                Attempt::Fail(FailureKind::AdapterFailure),
            ],
        )
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "review"]);
    assert_eq!(
        outcome.state(),
        (SessionStatus::Failed, Some(FailureKind::LoopNotConverging))
    );
    assert_eq!(outcome.stalls()[0]["violationKind"], "gateVisitsExceeded");
}
