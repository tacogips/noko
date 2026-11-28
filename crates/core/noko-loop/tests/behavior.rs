use noko_loop::budget::{
    BudgetState, BudgetViolation, BudgetViolationKind, Usage, evaluate_budget,
};
use noko_loop::convergence::{ConvergenceTracker, ConvergenceViolationKind};
use noko_loop::corridor::{
    collect_gate_step_ids, select_terminal_corridor, select_terminal_corridor_excluding_gates,
    terminal_reserve,
};
use noko_loop::gate::{StepOutcome, parse_gate};
use noko_loop::policy::contains_nested_process;
use noko_loop::supporting::{CostAccumulator, structural_diff};
use noko_loop::{AcceptWhen, Budget, Convergence, Gate, Metadata, StepMetadata, StepRole};
use noko_workflow::model::{StepId, Transition, TransitionTarget, WorkflowGraph};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
fn id(s: &str) -> StepId {
    StepId::new(s).unwrap()
}
fn gate(decision: &str) -> noko_loop::GateResult {
    parse_gate(
        &json!({"decision":decision}),
        StepOutcome::Completed,
        &AcceptWhen::default(),
    )
}
fn edge(a: &str, b: &str) -> Transition {
    Transition {
        from_step_id: id(a),
        target: TransitionTarget::Local {
            to_step_id: id(b),
            condition: None,
            label: None,
        },
    }
}
#[test]
fn convergence_matches_formal_traces() {
    let policy = Convergence {
        max_gate_visits: 2,
        max_repeated_finding_rounds: 5,
        ..Default::default()
    };
    for skip in [true, false] {
        let mut t = ConvergenceTracker::default();
        if skip {
            assert!(t.observe("g", &gate("skipped"), &policy).is_none());
            assert_eq!(t.gates["g"].blocking_visit_count, 0);
        }
        assert!(t.observe("g", &gate("rejected"), &policy).is_none());
        let violation = t.observe("g", &gate("needs_work"), &policy).unwrap();
        assert_eq!(violation.kind, ConvergenceViolationKind::GateVisitsExceeded);
        assert!(t.observe("g", &gate("needs_work"), &policy).is_none());
    }
    let mut t = ConvergenceTracker::default();
    let p = Convergence {
        max_repeated_finding_rounds: 2,
        ..policy
    };
    assert!(t.observe("g", &gate("rejected"), &p).is_none());
    assert_eq!(
        t.observe("g", &gate("rejected"), &p).unwrap().kind,
        ConvergenceViolationKind::GateVisitsExceeded
    );
}
#[test]
fn corridor_excludes_authored_and_typed_gates() {
    let graph = WorkflowGraph {
        steps: vec![id("start"), id("review"), id("finish")],
        transitions: vec![edge("start", "review"), edge("review", "finish")],
    };
    let meta = Metadata {
        gates: vec![Gate {
            id: "g".into(),
            step_id: "review".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    assert!(select_terminal_corridor(&graph, &id("start"), None).is_some());
    let selected = vec![graph.transitions[0].target.clone()];
    for sel in [None, Some(selected.as_slice())] {
        assert!(
            select_terminal_corridor_excluding_gates(
                &graph,
                &id("start"),
                sel,
                &collect_gate_step_ids(Some(&meta), None)
            )
            .is_none()
        );
    }
    let roles = BTreeMap::from([(
        id("review"),
        StepMetadata {
            role: Some(StepRole::ReviewGate),
            ..Default::default()
        },
    )]);
    assert!(
        select_terminal_corridor_excluding_gates(
            &graph,
            &id("start"),
            None,
            &collect_gate_step_ids(None, Some(&roles))
        )
        .is_none()
    );
    let corridor =
        select_terminal_corridor_excluding_gates(&graph, &id("start"), None, &BTreeSet::new())
            .unwrap();
    assert_eq!(terminal_reserve(corridor.steps.len()), 3);
}
#[test]
fn policy_budget_and_supporting_edges() {
    for s in ["noko", "echo;NOKO --help", "(noko)", "a|noko&b"] {
        assert!(contains_nested_process(s, "noko"));
    }
    for s in ["my_noko_tool", "xNOKOy"] {
        assert!(!contains_nested_process(s, "noko"));
    }
    assert!(contains_nested_process("echo foo.bar", "foo.bar"));
    assert!(!contains_nested_process("echo fooXbar", "foo.bar"));
    let budget = Budget {
        max_total_tokens: Some(2),
        ..Default::default()
    };
    let mut state = BudgetState::default();
    assert!(
        evaluate_budget(
            &budget,
            &Usage {
                total_tokens: Some(2),
                ..Default::default()
            },
            &mut state
        )
        .is_none()
    );
    assert_eq!(
        evaluate_budget(
            &budget,
            &Usage {
                total_tokens: Some(3),
                ..Default::default()
            },
            &mut state
        ),
        Some(BudgetViolation {
            kind: BudgetViolationKind::TokensExceeded,
            action: noko_loop::ViolationAction::Fail
        })
    );
    assert!(
        evaluate_budget(
            &budget,
            &Usage {
                total_tokens: Some(4),
                ..Default::default()
            },
            &mut state
        )
        .is_none()
    );
    let mut cost = CostAccumulator {
        tokens: i64::MAX,
        cost: i64::MIN,
    };
    cost.add(1, -1);
    assert_eq!((cost.tokens, cost.cost), (i64::MAX, i64::MIN));
    assert_eq!(
        structural_diff(&json!({"a":{"b":1}}), &json!({"a":{"b":2}}))[0].path,
        "/a/b"
    );
}

#[test]
fn gate_and_fingerprint_contract() {
    use noko_loop::gate::{fingerprint, fingerprint_blocking};
    let policy = AcceptWhen {
        decision: Some(noko_loop::GateDecision::Accepted),
        max_high_findings: Some(0),
        max_medium_findings: Some(0),
    };
    let parsed = parse_gate(
        &json!({"decision":"rejected", "severityCounts":{"high":1,"medium":1,"low":0}, "residualRisks":[{"severity":"low","message":"risk"}]}),
        StepOutcome::Completed,
        &policy,
    );
    assert_eq!(parsed.blocking_findings.len(), 3);
    assert_eq!(parsed.residual_risks.len(), 1);
    let fingerprints: BTreeSet<_> = parsed
        .blocking_findings
        .iter()
        .map(fingerprint_blocking)
        .collect();
    assert_eq!(fingerprints.len(), 3);
    let original = noko_loop::ReviewFinding {
        message: "hello   world".into(),
        ..Default::default()
    };
    let blocking = noko_loop::BlockingFinding {
        message: "hello world".into(),
        ..Default::default()
    };
    assert_eq!(fingerprint(&original), fingerprint_blocking(&blocking));
    assert_eq!(gate("unknown").decision, noko_loop::GateDecision::NeedsWork);
    assert_eq!(
        parse_gate(&json!({}), StepOutcome::AdvisoryFailed, &policy).decision,
        noko_loop::GateDecision::Skipped
    );
}
#[test]
fn routing_and_condition_contract() {
    use noko_loop::convergence::{RoutingFlags, reconcile_review_routing};
    let flags = RoutingFlags {
        always: true,
        needs_work: true,
        ..Default::default()
    };
    assert!(!reconcile_review_routing(&json!({}), &flags).flags.always);
    let corrected = reconcile_review_routing(&json!({"decision":"needs_work"}), &flags);
    assert!(!corrected.flags.always);
    assert_eq!(corrected.diagnostics.len(), 1);
    let mut graph = WorkflowGraph {
        steps: vec![id("start"), id("finish")],
        transitions: vec![edge("start", "finish")],
    };
    if let TransitionTarget::Local { condition, .. } = &mut graph.transitions[0].target {
        *condition = Some("x".into());
    }
    assert!(select_terminal_corridor(&graph, &id("start"), None).is_none());
}
#[test]
fn policy_roots_are_component_wise() {
    use noko_loop::policy::{PolicyViolation, PreflightRequest, evaluate_preflight};
    let mut policy = noko_loop::Policies::default();
    policy.mutation.allowed_write_roots.push("/repo".into());
    let request = PreflightRequest {
        write_roots: vec![
            "/repo/ok".into(),
            "/repo-evil".into(),
            "/repo/../other".into(),
        ],
        ..Default::default()
    };
    let violations = evaluate_preflight(&policy, &request);
    assert_eq!(violations.len(), 2);
    assert!(
        violations
            .iter()
            .all(|v| matches!(v, PolicyViolation::WriteRoot(_)))
    );
}

#[test]
fn definition_gate_aware_routing_and_reserve() {
    use noko_loop::corridor::evaluate_terminal_corridor_reserve;
    use noko_workflow::model::{AuthoredWorkflow, WorkflowDefinition};
    fn definition(middle: &str, is_gate: bool) -> WorkflowDefinition {
        let mut authored = json!({"id":"demo", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"start","nodeId":"n","transitions":[{"toStepId":middle}]},{"id":middle,"nodeId":"n","transitions":[{"toStepId":"finish"}]},{"id":"finish","nodeId":"n"}]});
        if is_gate {
            authored["loop"] = json!({"gates":[{"id":"gate","stepId":middle}]});
        }
        WorkflowDefinition::materialize(
            serde_json::from_value::<AuthoredWorkflow>(authored).unwrap(),
        )
        .unwrap()
    }
    let gated = definition("review", true);
    let selected = vec![gated.transitions()[0].target.clone()];
    for selection in [None, Some(selected.as_slice())] {
        let result = evaluate_terminal_corridor_reserve(&gated, &id("start"), selection, None, 1);
        assert_eq!(result.route, "loop_stall");
        assert_eq!(result.reserve, None);
        assert!(!result.redirect);
    }
    let normal = definition("wrapup", false);
    let result = evaluate_terminal_corridor_reserve(&normal, &id("start"), None, None, 1);
    assert_eq!(result.route, "loop_guard_terminal");
    assert_eq!(result.reserve, Some(3));
    assert!(result.redirect);
    let roles = BTreeMap::from([(
        id("wrapup"),
        StepMetadata {
            role: Some(StepRole::ReviewGate),
            ..Default::default()
        },
    )]);
    assert_eq!(
        evaluate_terminal_corridor_reserve(&normal, &id("start"), None, Some(&roles), 1).route,
        "loop_stall"
    );
}
#[test]
fn convergence_reset_and_skips_preserve_state() {
    let policy = Convergence {
        max_gate_visits: 10,
        max_repeated_finding_rounds: 9,
        ..Default::default()
    };
    let mut tracker = ConvergenceTracker::default();
    tracker.observe("g", &gate("rejected"), &policy);
    tracker.observe("g", &gate("skipped"), &policy);
    assert_eq!(tracker.gates["g"].blocking_visit_count, 1);
    assert_eq!(tracker.gates["g"].repeated_rounds, 1);
    tracker.observe("g", &gate("rejected"), &policy);
    assert_eq!(tracker.gates["g"].repeated_rounds, 2);
    tracker.observe("g", &gate("accepted"), &policy);
    assert_eq!(tracker.gates["g"].blocking_visit_count, 2);
    assert_eq!(tracker.gates["g"].repeated_rounds, 0);
    assert!(tracker.gates["g"].last_rejected_fingerprints.is_none());
}

#[test]
fn corridor_bound_and_dispatch_guards() {
    use noko_loop::corridor::{acyclic_remaining_step_bound, has_reachable_dispatch_boundary};
    use noko_workflow::model::WorkflowId;
    let mut graph = WorkflowGraph {
        steps: vec![id("start"), id("middle"), id("finish")],
        transitions: vec![edge("start", "middle"), edge("middle", "finish")],
    };
    assert_eq!(acyclic_remaining_step_bound(&graph, &id("start")), Some(3));
    let override_edge = vec![TransitionTarget::Local {
        to_step_id: id("finish"),
        condition: None,
        label: None,
    }];
    assert_eq!(
        select_terminal_corridor(&graph, &id("start"), Some(&override_edge))
            .unwrap()
            .entry_step_id,
        id("finish")
    );
    graph.transitions.push(edge("finish", "start"));
    assert_eq!(acyclic_remaining_step_bound(&graph, &id("start")), None);
    assert!(select_terminal_corridor(&graph, &id("start"), None).is_none());
    graph.transitions.pop();
    graph.transitions.push(Transition {
        from_step_id: id("middle"),
        target: TransitionTarget::CrossWorkflow {
            workflow_id: WorkflowId::new("other").unwrap(),
            entry_step_id: None,
            resume_step_id: None,
            condition: None,
            label: None,
        },
    });
    assert!(has_reachable_dispatch_boundary(&graph, &id("start"), None));
    assert!(select_terminal_corridor(&graph, &id("start"), None).is_none());
    assert!(!has_reachable_dispatch_boundary(
        &graph,
        &id("start"),
        Some(&override_edge)
    ));
    for len in 0..=5 {
        assert_eq!(terminal_reserve(len), 3.max(len));
    }
}
#[test]
fn fingerprints_sets_are_order_independent_and_capped() {
    use noko_loop::BlockingFinding;
    let p = Convergence {
        max_gate_visits: 10,
        max_repeated_finding_rounds: 2,
        ..Default::default()
    };
    let mut a = gate("rejected");
    a.blocking_findings = (0..12)
        .map(|i| BlockingFinding {
            id: format!("{i:02}"),
            ..Default::default()
        })
        .collect();
    let mut b = a.clone();
    b.blocking_findings.reverse();
    let mut tracker = ConvergenceTracker::default();
    assert!(tracker.observe("a", &a, &p).is_none());
    let violation = tracker.observe("a", &b, &p).unwrap();
    assert_eq!(
        violation.kind,
        ConvergenceViolationKind::RepeatedFindingsStall
    );
    assert_eq!(violation.fingerprints.len(), 8);
    assert!(violation.fingerprints.windows(2).all(|w| w[0] < w[1]));
    assert!(tracker.observe("b", &a, &p).is_none());
}
#[test]
fn convergence_policy_variants_and_budget_thresholds() {
    use noko_loop::policy::{
        EffectiveConvergencePolicy, PolicyContext, effective_convergence_policy,
    };
    let mut m = Metadata::default();
    assert!(matches!(
        effective_convergence_policy(
            &m,
            &PolicyContext {
                has_review_gate: false
            }
        ),
        EffectiveConvergencePolicy::Inactive
    ));
    assert!(matches!(
        effective_convergence_policy(
            &m,
            &PolicyContext {
                has_review_gate: true
            }
        ),
        EffectiveConvergencePolicy::Default(_)
    ));
    m.convergence.enabled = Some(false);
    assert!(matches!(
        effective_convergence_policy(
            &m,
            &PolicyContext {
                has_review_gate: true
            }
        ),
        EffectiveConvergencePolicy::Disabled
    ));
    m.convergence.enabled = Some(true);
    assert!(matches!(
        effective_convergence_policy(
            &m,
            &PolicyContext {
                has_review_gate: true
            }
        ),
        EffectiveConvergencePolicy::Authored(_)
    ));
    let b = Budget {
        max_wall_clock_ms: Some(5),
        max_session_attempts: Some(2),
        on_exceeded: noko_loop::ViolationAction::Warn,
        ..Default::default()
    };
    let mut state = BudgetState::default();
    assert!(
        evaluate_budget(
            &b,
            &Usage {
                wall_clock_ms: None,
                attempt_number: 2,
                ..Default::default()
            },
            &mut state
        )
        .is_none()
    );
    assert!(
        evaluate_budget(
            &b,
            &Usage {
                wall_clock_ms: Some(5),
                attempt_number: 2,
                ..Default::default()
            },
            &mut state
        )
        .is_none()
    );
    assert_eq!(
        evaluate_budget(
            &b,
            &Usage {
                wall_clock_ms: Some(6),
                attempt_number: 2,
                ..Default::default()
            },
            &mut state
        ),
        Some(BudgetViolation {
            kind: BudgetViolationKind::WallClockExceeded,
            action: noko_loop::ViolationAction::Warn
        })
    );
}

#[test]
fn policy_findings_block_accepted_and_flags_are_not_bypassed() {
    use noko_loop::budget::BudgetPhase;
    use noko_loop::convergence::{RoutingFlags, reconcile_review_routing};
    let policy = AcceptWhen {
        max_high_findings: Some(0),
        ..Default::default()
    };
    let result = parse_gate(
        &json!({"decision":"accepted","severityCounts":{"high":1,"medium":0,"low":0}}),
        StepOutcome::Completed,
        &policy,
    );
    assert_eq!(result.decision, noko_loop::GateDecision::NeedsWork);
    let flags = RoutingFlags {
        always: true,
        needs_work: true,
        ..Default::default()
    };
    let reconciled = reconcile_review_routing(&json!({"goalAchieved":true}), &flags);
    assert!(reconciled.flags.needs_work);
    assert!(!reconciled.flags.always);
    assert!(!reconciled.flags.accepted);
    let budget = Budget {
        max_session_attempts: Some(1),
        max_total_tokens: Some(1),
        ..Default::default()
    };
    let mut state = BudgetState::default();
    let entry = Usage {
        phase: BudgetPhase::Entry,
        attempt_number: 1,
        total_tokens: Some(9),
        ..Default::default()
    };
    assert!(evaluate_budget(&budget, &entry, &mut state).is_none());
    let entry_exceeded = Usage {
        attempt_number: 2,
        ..entry
    };
    assert_eq!(
        evaluate_budget(&budget, &entry_exceeded, &mut state),
        Some(BudgetViolation {
            kind: BudgetViolationKind::AttemptsExceeded,
            action: noko_loop::ViolationAction::Fail
        })
    );
}

#[test]
fn supporting_projection_and_verdicts() {
    use noko_loop::supporting::{
        LoopOutcome, RegressionVerdict, build_notification, project_evidence, regression_verdict,
        session_overview, workflow_stats,
    };
    use noko_loop::{EvidenceRequirement, Notifications};
    use noko_session::model::SessionSnapshot;
    let snapshot: SessionSnapshot = serde_json::from_value(json!({
        "sessionId":"s", "rootSessionId":"s", "parentSessionId":null, "workflowId":"w", "status":"completed", "failureKind":null, "currentStepId":null,
        "createdAt":"2026-01-01T00:00:00Z", "updatedAt":"2026-01-01T00:00:00Z", "executions":[], "messages":[], "variables":{},
        "recoveryLineage":{"entryMode":"retry","sourceSessionId":"old","childSessionIds":[],"inputReusePolicy":"reuse","preservedFailureEvidenceRefs":[]}, "metadata":{}
    })).unwrap();
    let a = EvidenceRequirement {
        name: "z".into(),
        required: true,
    };
    let b = EvidenceRequirement {
        name: "a".into(),
        required: false,
    };
    let manifest = project_evidence(&snapshot, &[a.clone(), b.clone()]);
    assert_eq!(manifest, project_evidence(&snapshot, &[b, a]));
    assert_eq!(
        manifest
            .recovery
            .as_ref()
            .unwrap()
            .source_session_id
            .as_deref(),
        Some("old")
    );
    let overview = session_overview(&snapshot);
    assert_eq!(overview.session_id, "s");
    assert_eq!(overview.executions, 0);
    let stats = workflow_stats(&[snapshot.clone(), snapshot]);
    assert_eq!((stats.sessions, stats.completed, stats.failed), (2, 2, 0));
    let rejected = gate("rejected");
    let accepted = gate("accepted");
    assert_eq!(
        regression_verdict(&rejected, &accepted),
        RegressionVerdict::Improved
    );
    assert_eq!(
        regression_verdict(&accepted, &accepted),
        RegressionVerdict::Unchanged
    );
    assert_eq!(
        regression_verdict(&accepted, &rejected),
        RegressionVerdict::Regressed
    );
    let notification = build_notification(
        &LoopOutcome {
            status: "done".into(),
            message: "complete".into(),
        },
        &Notifications { enabled: true },
    );
    assert!(notification.enabled);
    assert_eq!(notification.message, "complete");
}

#[test]
fn branching_common_chain_and_ambiguity() {
    let graph = WorkflowGraph {
        steps: vec![
            id("start"),
            id("left"),
            id("right"),
            id("join"),
            id("finish"),
        ],
        transitions: vec![
            edge("start", "left"),
            edge("start", "right"),
            edge("left", "join"),
            edge("right", "join"),
            edge("join", "finish"),
        ],
    };
    let corridor = select_terminal_corridor(&graph, &id("start"), None).unwrap();
    assert_eq!(corridor.entry_step_id, id("join"));
    assert_eq!(corridor.steps, vec![id("join"), id("finish")]);
    let ambiguous = WorkflowGraph {
        steps: vec![id("start"), id("a"), id("b")],
        transitions: vec![edge("start", "a"), edge("start", "b")],
    };
    assert!(select_terminal_corridor(&ambiguous, &id("start"), None).is_none());
}
#[test]
fn label_and_fingerprint_change_and_literal_token() {
    use noko_workflow::model::TransitionLabel;
    let mut graph = WorkflowGraph {
        steps: vec![id("start"), id("finish")],
        transitions: vec![edge("start", "finish")],
    };
    if let TransitionTarget::Local { label, .. } = &mut graph.transitions[0].target {
        *label = Some(TransitionLabel::new("conditional").unwrap());
    }
    assert!(select_terminal_corridor(&graph, &id("start"), None).is_none());
    let mut tracker = ConvergenceTracker::default();
    let policy = Convergence {
        max_gate_visits: 9,
        max_repeated_finding_rounds: 9,
        ..Default::default()
    };
    let mut first = gate("rejected");
    first.blocking_findings.push(noko_loop::BlockingFinding {
        id: "a".into(),
        ..Default::default()
    });
    let mut second = first.clone();
    second.blocking_findings[0].id = "b".into();
    tracker.observe("g", &first, &policy);
    tracker.observe("g", &first, &policy);
    assert_eq!(tracker.gates["g"].repeated_rounds, 2);
    tracker.observe("g", &second, &policy);
    assert_eq!(tracker.gates["g"].repeated_rounds, 1);
    assert!(contains_nested_process("a+b --help", "a+b"));
    assert!(!contains_nested_process("ab --help", "a+b"));
}

#[test]
fn policy_checks_preflight_and_step() {
    use noko_loop::policy::{PolicyViolation, PreflightRequest, evaluate_preflight, evaluate_step};
    let mut policy = noko_loop::Policies::default();
    policy.process.allowed_backends = vec!["allowed".into()];
    policy.network.allowed = false;
    policy.redaction.required = true;
    let denied = PreflightRequest {
        backend: Some("denied".into()),
        network: true,
        redacted: false,
        command: Some("echo;NOKO --help".into()),
        process_name: Some("noko".into()),
        ..Default::default()
    };
    let expected = vec![
        PolicyViolation::Backend("denied".into()),
        PolicyViolation::Network,
        PolicyViolation::Redaction,
        PolicyViolation::NestedProcess,
    ];
    assert_eq!(evaluate_preflight(&policy, &denied), expected);
    assert_eq!(evaluate_step(&policy, &denied), expected);
    let allowed = PreflightRequest {
        backend: Some("allowed".into()),
        network: true,
        redacted: true,
        command: Some("noko".into()),
        process_name: Some("noko".into()),
        ..Default::default()
    };
    policy.network.allowed = true;
    policy.process.allow_nested = true;
    assert!(evaluate_preflight(&policy, &allowed).is_empty());
    assert!(evaluate_step(&policy, &allowed).is_empty());
}
#[test]
fn needs_replan_corrects_conflicts_and_consistent_flags_stay_unchanged() {
    use noko_loop::convergence::{RoutingFlags, reconcile_review_routing};
    let conflict = RoutingFlags {
        always: true,
        needs_work: false,
        needs_replan: false,
        accepted: true,
    };
    let corrected = reconcile_review_routing(&json!({"decision":"needs_replan"}), &conflict);
    let expected = RoutingFlags {
        always: false,
        needs_work: false,
        needs_replan: true,
        accepted: false,
    };
    assert_eq!(corrected.flags, expected);
    assert_eq!(
        corrected.diagnostics,
        vec![
            "corrected needs_replan routing flag",
            "corrected accepted routing flag",
            "corrected always routing flag"
        ]
    );
    let unchanged = reconcile_review_routing(&json!({"decision":"needs_replan"}), &expected);
    assert_eq!(unchanged.flags, expected);
    assert!(unchanged.diagnostics.is_empty());
}
