//! The runner's enforcement entry points against the `noko-loop` composition
//! they must implement. The formal harness checks the Lean model against
//! `noko-loop`, so these close the chain from `LoopConvergence.lean` to the
//! session changes the runner makes.

use chrono::{Duration, Utc};
use noko_loop::budget::{BudgetViolationKind, enforce_before_step};
use noko_loop::convergence::{
    ConvergenceTracker, GuardRoute, advisory_guard_fails, publication_guard,
};
use noko_loop::corridor::{
    acyclic_remaining_step_bound, collect_gate_step_ids, select_gate_corridor,
    should_redirect_to_reserve, violation_corridor,
};
use noko_loop::policy::{EffectiveConvergencePolicy, effective_convergence_policy};
use noko_loop::{BlockingFinding, GateDecision, GateResult, SeverityCounts};
use noko_session::{ExecutionStatus, SessionSnapshot};
use noko_workflow::model::{
    AuthoredWorkflow, StepId, TransitionTarget, WorkflowDefinition, WorkflowGraph,
};
use noko_workflow::validate::{ValidatedStep, ValidatedWorkflow};
use proptest::prelude::*;
use serde_json::{Value, json};

use super::{
    BUDGET_KEY, DISABLE_DEFAULT_GUARD_KEY, STALL_KEY, adapt, enforce_budget, on_advisory_failure,
    on_publication, reserve_terminal_steps,
};

fn id(value: &str) -> StepId {
    StepId::new(value).unwrap()
}

/// Loop enforcement reads only the definition and steps, so no validation runs.
fn workflow(authored: Value) -> ValidatedWorkflow {
    let authored: AuthoredWorkflow = serde_json::from_value(authored).unwrap();
    let definition = WorkflowDefinition::materialize(authored).unwrap();
    let steps = definition
        .steps()
        .iter()
        .map(|step| ValidatedStep {
            step: step.clone(),
            plugin_target: None,
            agent_model: None,
        })
        .collect();
    ValidatedWorkflow {
        definition,
        steps,
        dynamic_child_step_budget: None,
    }
}

fn graph(workflow: &ValidatedWorkflow) -> WorkflowGraph {
    WorkflowGraph {
        steps: workflow
            .steps
            .iter()
            .map(|step| step.step.id.clone())
            .collect(),
        transitions: workflow.definition.transitions().to_vec(),
    }
}

fn result(decision: GateDecision, findings: Vec<BlockingFinding>) -> GateResult {
    GateResult {
        gate_id: String::new(),
        step_id: String::new(),
        step_execution_id: String::new(),
        decision,
        severity_counts: SeverityCounts::default(),
        blocking_findings: findings,
        evidence_refs: vec![],
        rerun_policy: None,
        residual_risks: vec![],
        accepted_at: None,
        diagnostics: vec![],
    }
}

fn snapshot(
    executions: Vec<(&str, &str, Value)>,
    metadata: Value,
    attempt: u64,
) -> SessionSnapshot {
    let now = Utc::now();
    let executions: Vec<Value> = executions
        .into_iter()
        .enumerate()
        .map(|(index, (step, status, output))| {
            json!({
                "executionId": format!("e{index}"), "stepId": step, "nodeId": "n", "attempt": 1,
                "status": status, "failureKind": null, "failureReason": null,
                "inputSnapshot": {}, "acceptedOutput": output, "outputDigest": null,
                "startedAt": now, "completedAt": now, "tokens": 0, "cost": 0,
                "durationMs": 0, "backend": null, "metadata": {}
            })
        })
        .collect();
    serde_json::from_value(json!({
        "sessionId": "s", "rootSessionId": "s", "parentSessionId": null,
        "workflowId": "w", "status": "running", "failureKind": null,
        "currentStepId": null, "createdAt": now, "updatedAt": now,
        "executions": executions, "messages": [], "variables": {},
        "recoveryLineage": {
            "entryMode": "rerun", "inputReusePolicy": "none", "attemptNumber": attempt
        },
        "metadata": metadata
    }))
    .unwrap()
}

fn project(
    workflow: &ValidatedWorkflow,
    snapshot: &SessionSnapshot,
    index: usize,
    intended: Option<ExecutionStatus>,
) -> Option<noko_loop::gate_visit::GateVisit> {
    adapt::visit(workflow, &snapshot.executions[index], intended)
}

/// A failed advisory gate step without a `loopGate` payload is a skipped visit
/// under the step's gate id; a failed required step is no visit at all.
#[test]
fn failed_advisory_steps_without_payload_count_as_skipped_visits() {
    let authored = |policy: &str, on_stall: &str| {
        workflow(json!({
            "id": "w",
            "loop": {"convergence": {
                "maxGateVisits": 1, "maxRepeatedFindingRounds": 9, "onStall": on_stall
            }},
            "nodes": [{"id": "n", "kind": "agent"}],
            "steps": [
                {"id": "check", "nodeId": "n", "loop": {"role": "gate", "gateId": "quality"},
                 "failurePolicy": policy, "transitions": [{"toStepId": "done"}]},
                {"id": "done", "nodeId": "n"}
            ]
        }))
    };
    for output in [Value::Null, json!({"loopGate": "not-an-object"})] {
        let history = || {
            vec![
                ("check", "failed", output.clone()),
                ("check", "failed", output.clone()),
            ]
        };
        let advisory = authored("advisory", "fail");
        let mut session = snapshot(history(), json!({}), 1);
        let visit = project(&advisory, &session, 1, None).expect("advisory visit");
        assert_eq!(
            (visit.gate_id.as_str(), visit.decision),
            ("quality", GateDecision::Skipped)
        );
        assert!(!on_advisory_failure(&advisory, &mut session, 0));
        assert!(on_advisory_failure(&advisory, &mut session, 1));
        let stall = &session.metadata[STALL_KEY][0];
        assert_eq!(stall["violationKind"], "gateVisitsExceeded");
        assert_eq!(stall["gateVisits"], 2);

        let warn = authored("advisory", "warn");
        let mut session = snapshot(history(), json!({}), 1);
        assert!(!on_advisory_failure(&warn, &mut session, 1));
        assert_eq!(session.metadata[STALL_KEY][0]["action"], "warn");

        let required = authored("fail", "fail");
        let mut session = snapshot(history(), json!({}), 1);
        assert!(project(&required, &session, 1, None).is_none());
        assert!(!on_advisory_failure(&required, &mut session, 1));
        assert!(session.metadata.get(STALL_KEY).is_none());
    }
}

/// Replay of the publishing execution, mirroring the runner's guard entry point
/// with this crate's functions only.
fn guard(
    workflow: &ValidatedWorkflow,
    snapshot: &SessionSnapshot,
    next: Option<&StepId>,
    advisory_path: bool,
) -> (GuardRoute, bool) {
    let index = snapshot.executions.len() - 1;
    let step = snapshot.executions[index].step_id.clone();
    let policy = effective_convergence_policy(
        workflow.definition.authored().loop_metadata.as_ref(),
        snapshot.metadata[DISABLE_DEFAULT_GUARD_KEY] == json!(true),
    );
    let gates = collect_gate_step_ids(&workflow.definition);
    let intended = (!advisory_path).then_some(ExecutionStatus::Completed);
    let mut violated = false;
    if let EffectiveConvergencePolicy::Declared(bounds)
    | EffectiveConvergencePolicy::Default(bounds) = &policy
        && project(workflow, snapshot, index, intended).is_some()
    {
        let mut tracker = ConvergenceTracker::default();
        for position in 0..=index {
            let intended = intended.filter(|_| position == index);
            let Some(visit) = project(workflow, snapshot, position, intended) else {
                continue;
            };
            let violation = tracker.observe(
                &visit.gate_id,
                &result(visit.decision, visit.findings),
                bounds,
            );
            violated = position == index && violation.is_some();
        }
    }
    let view = graph(workflow);
    let selected: Vec<&TransitionTarget> = view
        .transitions
        .iter()
        .filter(|transition| transition.from_step_id == step)
        .map(|transition| &transition.target)
        .filter(|target| {
            matches!(target, TransitionTarget::Local { to_step_id, .. } if Some(to_step_id) == next)
        })
        .take(1)
        .collect();
    let entry =
        violation_corridor(&view, &gates, &step, &selected).map(|corridor| corridor.entry_step_id);
    let is_gate = gates.contains(&step);
    (
        publication_guard(&policy, is_gate, violated, entry.as_ref()),
        advisory_guard_fails(&policy, is_gate, violated),
    )
}

fn loop_block() -> impl Strategy<Value = Option<Value>> {
    prop_oneof![
        4 => Just(None),
        1 => Just(Some(json!({}))),
        1 => Just(Some(json!({"convergence": {"enabled": false}}))),
        4 => (1_u64..4, 1_u64..4, any::<bool>()).prop_map(|(visits, repeated, warn)| {
            Some(json!({"convergence": {
                "maxGateVisits": visits, "maxRepeatedFindingRounds": repeated,
                "onStall": if warn { "warn" } else { "fail" }
            }}))
        }),
    ]
}

fn guard_workflow(block: Option<Value>, corridor_exists: bool) -> ValidatedWorkflow {
    let review_exit = if corridor_exists { "wrapup" } else { "review" };
    let mut authored = json!({
        "id": "w",
        "nodes": [{"id": "n", "kind": "agent"}],
        "steps": [
            {"id": "review", "nodeId": "n", "loop": {"role": "gate"},
             "transitions": [{"toStepId": "done", "label": "needs_work"},
                             {"toStepId": review_exit, "label": "accepted"}]},
            {"id": "done", "nodeId": "n", "transitions": [{"toStepId": "review"}]},
            {"id": "wrapup", "nodeId": "n"}
        ]
    });
    if let Some(block) = block {
        authored["loop"] = block;
    }
    workflow(authored)
}

/// Compare both enforcement paths for one history and return the runner's route.
fn compare_guard(
    workflow: &ValidatedWorkflow,
    history: &[(&str, &str)],
    disabled: bool,
) -> Result<GuardRoute, TestCaseError> {
    let executions = history
        .iter()
        .map(|(step, decision)| {
            let output = json!({"loopGate": {"gateId": "g", "decision": decision}});
            (*step, "completed", output)
        })
        .collect();
    let mut metadata = json!({});
    if disabled {
        metadata[DISABLE_DEFAULT_GUARD_KEY] = json!(true);
    }
    let session = snapshot(executions, metadata, 1);
    let done = id("done");
    let label = noko_workflow::model::TransitionLabel::new("needs_work").unwrap();
    let index = session.executions.len() - 1;
    let next = (session.executions[index].step_id == id("review")).then_some(&done);
    let (expected_route, _) = guard(workflow, &session, next, false);
    let actual = on_publication(
        workflow,
        &mut session.clone(),
        index,
        next,
        next.map(|_| &label),
    );
    prop_assert_eq!(&actual, &expected_route);
    let (_, expected_advisory) = guard(workflow, &session, next, true);
    let advisory = on_advisory_failure(workflow, &mut session.clone(), index);
    prop_assert_eq!(advisory, expected_advisory);
    Ok(actual)
}

/// Every guard route is reached, so the random comparison below is not vacuous.
#[test]
fn every_guard_route_matches_runner() {
    let history = [("review", "rejected"), ("review", "rejected")];
    let fail = Some(json!({"convergence": {"maxRepeatedFindingRounds": 2}}));
    let warn = Some(json!({"convergence": {"maxRepeatedFindingRounds": 2, "onStall": "warn"}}));
    let cases = [
        (None, true, false, GuardRoute::Terminal(id("wrapup"))),
        (None, false, false, GuardRoute::Abandon),
        (None, false, true, GuardRoute::Unchanged),
        (fail, true, false, GuardRoute::Fail),
        (warn, true, false, GuardRoute::Unchanged),
        (Some(json!({})), false, false, GuardRoute::Unchanged),
    ];
    for (block, corridor_exists, disabled, expected) in cases {
        let workflow = guard_workflow(block, corridor_exists);
        let route = compare_guard(&workflow, &history, disabled).unwrap();
        assert_eq!(route, expected, "{corridor_exists} {disabled}");
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(1024))]

    #[test]
    fn publication_guard_matches_runner(
        block in loop_block(),
        disabled in prop::bool::weighted(0.15),
        history in prop::collection::vec(
            (
                prop_oneof![3 => Just("review"), 1 => Just("done")],
                prop::sample::select(vec!["accepted", "rejected", "needs_work", "skipped"]),
            ),
            1..9,
        ),
        corridor_exists in any::<bool>(),
    ) {
        compare_guard(&guard_workflow(block, corridor_exists), &history, disabled)?;
    }
}
/// `(target, shape)` per edge: plain, labeled, conditional, `always` or a
/// cross-workflow dispatch.
fn random_workflow() -> impl Strategy<Value = ValidatedWorkflow> {
    let edge = (0_usize..5, prop_oneof![6 => Just(0_u8), 1 => 1_u8..5]);
    let step = (prop::collection::vec(edge, 0..3), prop::bool::weighted(0.2));
    prop::collection::vec(step, 1..6).prop_map(|steps| {
        let count = steps.len();
        let steps: Vec<Value> = steps
            .into_iter()
            .enumerate()
            .map(|(index, (edges, gate))| {
                let transitions: Vec<Value> = edges
                    .into_iter()
                    .map(|(target, shape)| {
                        let mut edge = json!({"toStepId": format!("s{}", target % count)});
                        match shape {
                            1 => edge["label"] = json!("revise"),
                            2 => edge["condition"] = json!("flag"),
                            3 => edge["label"] = json!("always"),
                            4 => edge["toWorkflowId"] = json!("other"),
                            _ => {}
                        }
                        edge
                    })
                    .collect();
                let mut step = json!({
                    "id": format!("s{index}"), "nodeId": "n", "transitions": transitions
                });
                if gate {
                    step["loop"] = json!({"role": "gate"});
                }
                step
            })
            .collect();
        workflow(json!({"id": "w", "nodes": [{"id": "n", "kind": "agent"}], "steps": steps}))
    })
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(2048))]

    #[test]
    fn terminal_reserve_matches_noko_loop(
        workflow in random_workflow(),
        origin in 0_usize..5,
        maximum in 0_u64..10,
        visited in 0_u64..10,
    ) {
        let view = graph(&workflow);
        let origin = view.steps[origin % view.steps.len()].clone();
        let gates = collect_gate_step_ids(&workflow.definition);
        let bound = acyclic_remaining_step_bound(&view, &origin).map(|n| n as u64);
        let expected = select_gate_corridor(&view, &gates, &origin, None)
            .filter(|corridor| {
                should_redirect_to_reserve(
                    maximum,
                    visited,
                    corridor.steps.len() as u64,
                    bound,
                    corridor.steps.contains(&origin),
                )
            })
            .map(|corridor| corridor.entry_step_id);
        let mut session = snapshot(vec![], json!({}), 1);
        let actual = reserve_terminal_steps(
            &workflow,
            &mut session,
            &origin,
            visited,
            maximum,
            Utc::now(),
        );
        prop_assert_eq!(actual, expected);
    }
}

proptest! {
    #[test]
    fn loop_budget_matches_runner(
        tokens in prop::option::of(1_u64..6),
        wall in prop::option::of(1_u64..6),
        attempts in prop::option::of(1_u64..4),
        warn in any::<bool>(),
        used_tokens in 0_u64..8,
        elapsed in 0_u64..8,
        attempt in 1_u64..5,
        visited in 0_u64..3,
    ) {
        let mut budget = serde_json::Map::new();
        for (name, bound) in [
            ("maxTotalTokens", tokens),
            ("maxWallClockMs", wall),
            ("maxSessionAttempts", attempts),
        ] {
            if let Some(bound) = bound {
                budget.insert(name.into(), json!(bound));
            }
        }
        budget.insert("onExceeded".into(), json!(if warn { "warn" } else { "fail" }));
        let workflow = workflow(json!({
            "id": "w", "loop": {"budget": budget},
            "nodes": [{"id": "n", "kind": "agent"}],
            "steps": [{"id": "only", "nodeId": "n"}]
        }));
        let mut session = snapshot(vec![("only", "completed", Value::Null)], json!({}), attempt);
        session.executions[0].tokens = i64::try_from(used_tokens).unwrap();
        let now = session.created_at + Duration::milliseconds(i64::try_from(elapsed).unwrap());
        let authored = workflow.definition.authored().loop_metadata.as_ref().unwrap();
        let expected = enforce_before_step(
            &authored.budget,
            (used_tokens > 0).then_some(used_tokens),
            Some(elapsed),
            attempt,
            visited,
        );
        let failed = enforce_budget(&workflow, &mut session, visited, now);
        prop_assert_eq!(failed, expected.is_some_and(|e| e.fails));
        let recorded = session.metadata.get(BUDGET_KEY).cloned();
        let expected = expected.map(|enforcement| {
            let kind = match enforcement.kind {
                BudgetViolationKind::TokensExceeded => "tokensExceeded",
                BudgetViolationKind::WallClockExceeded => "wallClockExceeded",
                BudgetViolationKind::AttemptsExceeded => "attemptsExceeded",
            };
            json!({"violationKind": kind, "action": if enforcement.fails { "fail" } else { "warn" }})
        });
        prop_assert_eq!(recorded, expected);
    }
}
