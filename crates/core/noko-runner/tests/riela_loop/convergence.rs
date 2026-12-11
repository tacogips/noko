use std::time::Duration;

use noko_session::{FailureKind, SessionStatus};
use serde_json::{Value, json};

use crate::harness::{Attempt, Case, gate, gate_step, review_workflow, step, workflow};

const COMPLETED: (SessionStatus, Option<FailureKind>) = (SessionStatus::Completed, None);
const STALLED: (SessionStatus, Option<FailureKind>) =
    (SessionStatus::Failed, Some(FailureKind::LoopNotConverging));
const FIVE_REVIEWS: [&str; 5] = ["review"; 5];

fn convergence(declaration: Value) -> Value {
    json!({"convergence": declaration})
}

/// `convergenceWorkflow` from the Riela loop-policy tests.
fn single_gate(declaration: Value, required: bool) -> Value {
    workflow(
        Some(json!({
            "convergence": declaration,
            "gates": [{"id": "implementation-review", "stepId": "review",
                "required": required, "acceptWhen": {"decision": "accepted"}}]
        })),
        vec![gate_step("review", &[("review", Some("needs_work"))])],
    )
}

fn repairs_then_accept() -> Vec<Attempt> {
    let mut attempts: Vec<Attempt> = ["f1", "f2", "f3", "f4"]
        .iter()
        .map(|id| gate("needs_work", &[id]))
        .collect();
    attempts.push(gate("accepted", &["resolved"]));
    attempts
}

#[tokio::test]
async fn loop_converges_when_the_gate_accepts() {
    let outcome = Case::new(review_workflow(None), 8)
        .script(
            "review",
            vec![gate("needs_work", &["a"]), gate("accepted", &["resolved"])],
        )
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "review", "finalize", "done"]);
    assert_eq!(outcome.state(), COMPLETED);
    assert!(outcome.stalls().is_empty());
    assert!(outcome.snapshot.metadata.get("loopGuardOutcome").is_none());
}

#[tokio::test]
async fn default_repeated_findings_route_to_the_terminal_corridor() {
    let outcome = Case::new(review_workflow(None), 8)
        .script(
            "review",
            vec![gate("needs_work", &["same"]), gate("needs_work", &["same"])],
        )
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "review", "finalize", "done"]);
    assert_eq!(outcome.state(), COMPLETED);
    let guard = &outcome.snapshot.executions[3]
        .accepted_output
        .as_ref()
        .unwrap()["loopGuardOutcome"];
    assert_eq!(guard["decision"], "accept-with-residual-risks");
    assert_eq!(guard["policySource"], "default");
    assert_eq!(guard["gateId"], "implementation-review");
    assert_eq!(guard["violationKind"], "repeatedFindingsStall");
    assert_eq!(guard["gateVisits"], 2);
    assert_eq!(guard["repeatedRounds"], 2);
    assert_eq!(guard["findingFingerprints"].as_array().unwrap().len(), 1);
    assert_eq!(outcome.stalls()[0]["action"], "accept-with-residual-risks");
    let [event] = &outcome.events()[..] else {
        panic!("expected one run event: {:?}", outcome.events())
    };
    let execution = &outcome.snapshot.executions[1];
    assert_eq!(
        *event,
        json!({
            "type": "loop_stall", "workflowId": "fixture", "sessionId": "fixture-loop",
            "status": "running", "currentStepId": "finalize", "stepId": "review",
            "nodeId": "review-node", "executionId": execution.execution_id.to_string(),
            "loopStallGateId": "implementation-review",
            "loopStallViolationKind": "repeatedFindingsStall",
            "loopStallAction": "accept-with-residual-risks",
            "loopStallGateVisits": 2, "loopStallRepeatedRounds": 2,
            "loopStallFingerprints": outcome.stalls()[0]["findingFingerprints"],
            "loopStallPolicySource": "default", "nodeExecutions": 2
        })
    );
}

#[tokio::test]
async fn default_visit_cap_trips_on_the_fifth_blocking_visit() {
    let outcome = Case::new(review_workflow(None), 10)
        .script(
            "review",
            ["f1", "f2", "f3", "f4", "f5"]
                .iter()
                .map(|id| gate("needs_work", &[id]))
                .collect(),
        )
        .run()
        .await;
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(outcome.steps()[..5], FIVE_REVIEWS);
    assert_eq!(outcome.steps()[5..], ["finalize", "done"]);
    let [stall] = &outcome.stalls()[..] else {
        panic!("expected one stall")
    };
    assert_eq!(stall["violationKind"], "gateVisitsExceeded");
    assert_eq!(stall["gateVisits"], 5);
    assert_eq!(stall["repeatedRounds"], 1);
}

#[tokio::test]
async fn declared_visit_cap_allows_acceptance_after_four_repairs() {
    let declared = convergence(json!({"maxGateVisits": 4, "onStall": "fail"}));
    let outcome = Case::new(review_workflow(Some(declared)), 12)
        .script("review", repairs_then_accept())
        .run()
        .await;
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(outcome.steps()[..5], FIVE_REVIEWS);
    assert_eq!(outcome.steps()[5..], ["finalize", "done"]);
    assert!(outcome.stalls().is_empty());
}

#[tokio::test]
async fn default_visit_cap_allows_the_accepted_branch_after_four_repairs() {
    let branches = workflow(
        None,
        vec![
            gate_step(
                "review",
                &[
                    ("review", Some("needs_work")),
                    ("accepted-output", Some("!needs_work && !needs_replan")),
                    ("rejected-output", Some("needs_replan")),
                ],
            ),
            step("accepted-output", &[]),
            step("rejected-output", &[]),
        ],
    );
    let outcome = Case::new(branches, 10)
        .script("review", repairs_then_accept())
        .run()
        .await;
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(outcome.steps()[..5], FIVE_REVIEWS);
    assert_eq!(outcome.steps()[5..], ["accepted-output"]);
    assert!(outcome.snapshot.metadata.get("loopGuardOutcome").is_none());
}

#[tokio::test]
async fn opt_out_declaration_and_disabled_override_the_default_guard() {
    let script = || {
        vec![
            gate("needs_work", &["same"]),
            gate("needs_work", &["same"]),
            gate("accepted", &["resolved"]),
        ]
    };
    let expected = ["review", "review", "review", "finalize", "done"];
    let mut opted_out = Case::new(review_workflow(None), 8).script("review", script());
    opted_out.metadata = json!({"_nokoDisableDefaultLoopGuard": true});
    let declared = convergence(json!({"maxRepeatedFindingRounds": 3}));
    let disabled = convergence(json!({"enabled": false}));
    for case in [
        opted_out,
        Case::new(review_workflow(Some(declared)), 8).script("review", script()),
        Case::new(review_workflow(Some(disabled)), 8).script("review", script()),
        Case::new(review_workflow(Some(json!({}))), 8).script("review", script()),
    ] {
        let outcome = case.run().await;
        assert_eq!(outcome.steps(), expected);
        assert_eq!(outcome.state(), COMPLETED);
        assert!(outcome.stalls().is_empty());
    }
}

#[tokio::test]
async fn default_violation_without_a_corridor_fails_without_a_new_route() {
    let looping = workflow(
        None,
        vec![gate_step("review", &[("review", Some("needs_work"))])],
    );
    let outcome = Case::new(looping, 4)
        .script(
            "review",
            vec![gate("needs_work", &["same"]), gate("needs_work", &["same"])],
        )
        .run()
        .await;
    assert_eq!(outcome.state(), STALLED);
    assert_eq!(outcome.steps(), ["review", "review"]);
    assert_eq!(
        outcome.stalls()[0]["violationKind"],
        "repeatedFindingsStall"
    );
    // `testDefaultViolationWithoutTerminalCorridorFailsWithoutStaleRoute`:
    // only the first visit delivered, and the violating one selects no route.
    let executions = &outcome.snapshot.executions;
    let [message] = &outcome.snapshot.messages[..] else {
        panic!("expected one message: {:?}", outcome.snapshot.messages)
    };
    assert_eq!(message.source_step_execution_id, executions[0].execution_id);
    assert_eq!(outcome.snapshot.current_step_id, None);
    assert!(executions[0].selected_transition_label().is_some());
    assert!(executions[1].selected_transition_label().is_none());
}

#[tokio::test]
async fn terminal_reserve_redirects_before_a_non_terminal_dispatch() {
    let revision = workflow(
        None,
        vec![
            step("revise", &[("revise", None), ("finalize", None)]),
            step("finalize", &[("done", None)]),
            step("done", &[]),
        ],
    );
    let outcome = Case::new(revision, 3).run().await;
    assert_eq!(outcome.steps(), ["finalize", "done"]);
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(
        outcome.snapshot.metadata["loopGuardOutcome"]["trigger"],
        "terminal-step-reserve"
    );
    assert_eq!(
        outcome.inputs[0].1[0]["loopGuardOutcome"]["trigger"],
        "terminal-step-reserve"
    );
}

#[tokio::test]
async fn declared_visit_cap_fails_on_the_visit_that_exceeds_it() {
    let declared = single_gate(json!({"maxGateVisits": 2}), false);
    let outcome = Case::new(declared, 8)
        .script(
            "review",
            ["a", "b", "c", "d"]
                .iter()
                .map(|id| gate("needs_work", &[id]))
                .collect(),
        )
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "review", "review"]);
    assert_eq!(outcome.state(), STALLED);
    assert_eq!(outcome.stalls()[0]["violationKind"], "gateVisitsExceeded");
    assert_eq!(outcome.stalls()[0]["policySource"], "declared");
}

#[tokio::test]
async fn declared_repeated_findings_fail_and_warn_continues() {
    let same = || gate("needs_work", &["same"]);
    let failing = Case::new(
        single_gate(json!({"maxRepeatedFindingRounds": 2}), false),
        4,
    )
    .script("review", vec![same(), same()])
    .run()
    .await;
    assert_eq!(failing.steps(), ["review", "review"]);
    assert_eq!(failing.state(), STALLED);

    let warning = json!({"maxRepeatedFindingRounds": 2, "onStall": "warn"});
    let warned = Case::new(single_gate(warning, false), 5)
        .script(
            "review",
            vec![same(), same(), same(), gate("accepted", &["resolved"])],
        )
        .run()
        .await;
    assert_eq!(warned.state(), COMPLETED);
    assert_eq!(warned.steps().len(), 4);
    assert_eq!(warned.stalls().len(), 1);
    assert_eq!(warned.stalls()[0]["action"], "warn");
    assert_eq!(warned.events().len(), 1);
    assert_eq!(warned.events()[0]["loopStallAction"], "warn");
    assert_eq!(warned.events()[0]["loopStallPolicySource"], "declared");
    assert_eq!(warned.events()[0]["currentStepId"], "review");
    assert_eq!(failing.events()[0]["loopStallAction"], "fail");
}

#[tokio::test]
async fn changed_findings_do_not_stall() {
    let finding = |message: &str, decision: &str| {
        Attempt::Output(
            json!({"when": {"always": true}, "payload": {"decision": decision,
            "loopGate": {"decision": decision, "blockingFindings": [
                {"severity": "high", "filePath": "src/a.rs", "message": message}]}}}),
        )
    };
    let outcome = Case::new(
        single_gate(json!({"maxRepeatedFindingRounds": 2}), false),
        4,
    )
    .script(
        "review",
        vec![
            finding("first finding", "needs_work"),
            finding("changed finding", "needs_work"),
            finding("resolved", "accepted"),
        ],
    )
    .run()
    .await;
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(outcome.steps(), ["review", "review", "review"]);
}

#[tokio::test]
async fn required_gate_policy_stops_the_loop() {
    // The model accepts, but the required gate's acceptance policy rejects.
    let gated = workflow(
        Some(json!({
            "convergence": {"maxRepeatedFindingRounds": 2},
            "gates": [{"id": "implementation-review", "stepId": "review",
                "required": true, "acceptWhen": {"maxHighFindings": 0}}]
        })),
        vec![gate_step("review", &[("review", None)])],
    );
    let over_limit = || {
        Attempt::Output(json!({"loopGate": {"decision": "accepted",
            "severityCounts": {"high": 1}, "blockingFindings": []}}))
    };
    let outcome = Case::new(gated, 6)
        .script("review", vec![over_limit(), over_limit(), over_limit()])
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "review"]);
    assert_eq!(outcome.state(), STALLED);

    // A required decision that is not met drives the fingerprint.
    let empty = || gate("needs_work", &[]);
    let required = Case::new(single_gate(json!({"maxRepeatedFindingRounds": 2}), true), 4)
        .script("review", vec![empty(), empty()])
        .run()
        .await;
    assert_eq!(required.state(), STALLED);
    let fingerprints = required.stalls()[0]["findingFingerprints"].to_string();
    assert!(
        fingerprints.contains("expected decision accepted but got needs_work"),
        "{fingerprints}"
    );
}

#[tokio::test]
async fn step_budget_is_the_iteration_limit_for_a_loop_workflow() {
    // `loop` without convergence enforces nothing, so only the step budget stops it.
    let looping = workflow(
        Some(json!({})),
        vec![gate_step("review", &[("review", None)])],
    );
    let outcome = Case::new(looping, 3).run().await;
    assert_eq!(outcome.steps(), ["review", "review", "review"]);
    assert_eq!(
        outcome.state(),
        (SessionStatus::Failed, Some(FailureKind::MaxStepsExceeded))
    );
}

#[tokio::test]
async fn gate_routing_flags_follow_the_review_payload() {
    let routed = workflow(
        Some(
            json!({"gates": [{"id": "implementation-review", "stepId": "review",
            "required": true}]}),
        ),
        vec![
            gate_step(
                "review",
                &[("rework", Some("needs_work")), ("done", Some("accepted"))],
            ),
            step("rework", &[]),
            step("done", &[]),
        ],
    );
    let outcome = Case::new(routed, 5)
        .script(
            "review",
            vec![Attempt::Output(json!({"when": {"always": true},
                "payload": {"decision": "needs_work", "goalAchieved": false}}))],
        )
        .run()
        .await;
    assert_eq!(outcome.steps(), ["review", "rework"]);
    assert_eq!(outcome.state(), COMPLETED);
    assert_eq!(
        outcome.snapshot.executions[0].metadata["routingDiagnostics"],
        json!([
            "loop completion-review routing reconciled from always=true to needs_replan=false,needs_work=true"
        ])
    );
    assert!(
        outcome.snapshot.executions[1]
            .metadata
            .get("routingDiagnostics")
            .is_none()
    );
}

#[tokio::test]
async fn wall_clock_budget_fails_or_warns_at_the_step_boundary() {
    for (action, expected_state, expected_steps) in [
        (
            "fail",
            (SessionStatus::Failed, Some(FailureKind::BudgetExceeded)),
            1,
        ),
        ("warn", COMPLETED, 2),
    ] {
        let budgeted = workflow(
            Some(json!({"budget": {"maxWallClockMs": 1000, "onExceeded": action}})),
            vec![step("first", &[("second", None)]), step("second", &[])],
        );
        let mut case = Case::new(budgeted, 4);
        case.elapsed_per_step = Duration::from_secs(2);
        let outcome = case.run().await;
        assert_eq!(outcome.state(), expected_state, "{action}");
        assert_eq!(outcome.steps().len(), expected_steps, "{action}");
        assert_eq!(
            outcome.snapshot.metadata["loopBudget"]["violationKind"],
            "wallClockExceeded"
        );
        let [event] = &outcome.events()[..] else {
            panic!("expected one run event: {:?}", outcome.events())
        };
        assert_eq!(event["type"], "budget_exceeded");
        assert_eq!(event["loopBudgetAction"], action);
        assert_eq!(event["loopBudgetElapsedMs"], 2000);
        assert_eq!(event["loopBudgetMaxWallClockMs"], 1000);
        assert_eq!(
            event["loopBudgetDiagnostic"],
            "loop budget exceeded: session wall-clock 2000ms; maximum is 1000ms"
        );
        assert_eq!(event["currentStepId"], "second");
    }
}

#[tokio::test]
async fn reported_finding_fingerprints_are_capped_at_eight() {
    let ids: Vec<String> = (0..10).map(|index| format!("f{index}")).collect();
    let ids: Vec<&str> = ids.iter().map(String::as_str).collect();
    let outcome = Case::new(review_workflow(None), 8)
        .script(
            "review",
            vec![gate("needs_work", &ids), gate("needs_work", &ids)],
        )
        .run()
        .await;
    assert_eq!(
        outcome.stalls()[0]["findingFingerprints"]
            .as_array()
            .unwrap()
            .len(),
        8
    );
    assert_eq!(
        outcome.snapshot.metadata["loopGuardOutcome"]["findingFingerprints"]
            .as_array()
            .unwrap()
            .len(),
        8
    );
}
