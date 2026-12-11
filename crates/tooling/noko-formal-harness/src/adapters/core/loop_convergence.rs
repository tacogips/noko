use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_loop::{
    AcceptWhen, BlockingFinding, Budget, Convergence, Gate, GateDecision, GateResult,
    SeverityCounts, ViolationAction,
    budget::{BudgetViolationKind, enforce_before_step},
    convergence::{
        ConvergenceTracker, ConvergenceViolationKind, GateState, GuardRoute, advisory_guard_fails,
        publication_guard, reconcile_review_routing,
    },
    corridor::{
        select_gate_corridor, should_redirect_to_reserve, terminal_reserve, violation_corridor,
    },
    gate_visit::{GateExecution, GateVisit, normalize_gate_visit, project_gate_visit},
    policy::EffectiveConvergencePolicy,
};
use noko_workflow::model::{StepId, Transition, TransitionTarget, WorkflowGraph, WorkflowId};
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;
const MODULE: &str = "Core.LoopConvergence";
macro_rules! entry {
    ($name:literal,$kind:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! direct {
    ($name:literal,$call:expr) => {
        entry!($name, AdapterKind::Direct { call: $call })
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!(
        "recordGateVisit",
        AdapterKind::Relational {
            call: visit,
            relation: visit_relation,
            why: "Rust keeps rejected fingerprints as a set; Lean keeps the supplied list."
        }
    ),
    direct!("visitDecision", visit_decision),
    direct!("normalizeDecision", normalize),
    direct!("publicationGuard", guard),
    direct!("advisoryGuardFails", advisory),
    direct!("reconcileRouting", route),
    direct!("selectCorridor", corridor),
    direct!("violationCorridor", stall_corridor),
    direct!("shouldRedirectToReserve", redirect),
    direct!("terminalReserve", reserve),
    direct!("enforceBudget", budget),
    entry!(
        "sameSet",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "recordGateVisit"
        })
    ),
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn num(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn n(v: &Value, k: &str) -> Result<u64, AdapterError> {
    num(field(v, k)?)
}
fn optional(v: &Value) -> Result<Option<u64>, AdapterError> {
    if v.is_null() {
        Ok(None)
    } else {
        num(v).map(Some)
    }
}
fn b(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn text<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    field(v, k)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn kind(v: &Value) -> Result<&str, AdapterError> {
    text(v, "kind")
}
fn variant(name: &str) -> Value {
    json!({"kind": name, "fields": {}})
}
fn strings(v: &Value) -> Result<Vec<String>, AdapterError> {
    serde_json::from_value(v.clone()).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn step(value: &str) -> Result<StepId, AdapterError> {
    StepId::new(value).map_err(|_| AdapterError::Domain("step id".into()))
}
fn step_ids(v: &Value) -> Result<Vec<StepId>, AdapterError> {
    strings(v)?.iter().map(|s| step(s)).collect()
}
fn gate_decision(v: &Value) -> Result<GateDecision, AdapterError> {
    match kind(v)? {
        "accepted" => Ok(GateDecision::Accepted),
        "rejected" => Ok(GateDecision::Rejected),
        "needsWork" => Ok(GateDecision::NeedsWork),
        "skipped" => Ok(GateDecision::Skipped),
        _ => Err(AdapterError::Decode("decision".into())),
    }
}
fn encode_decision(decision: GateDecision) -> Value {
    variant(match decision {
        GateDecision::Accepted => "accepted",
        GateDecision::Rejected => "rejected",
        GateDecision::NeedsWork => "needsWork",
        GateDecision::Skipped => "skipped",
    })
}
fn violated(v: &Value) -> Result<bool, AdapterError> {
    Ok(kind(field(v, "violation")?)? != "none")
}
fn reserve(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(terminal_reserve(n(v, "corridorLen")?).to_string()))
}
fn redirect(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(should_redirect_to_reserve(
        n(v, "maximum")?,
        n(v, "visited")?,
        n(v, "corridorLen")?,
        optional(field(v, "acyclicBound")?)?,
        b(v, "currentInCorridor")?,
    )))
}
fn route(v: &Value) -> Result<Value, AdapterError> {
    let mut payload = Map::new();
    match kind(field(v, "decision")?)? {
        "needsWork" => payload.insert("decision".into(), json!("needs_work")),
        "needsReplan" => payload.insert("decision".into(), json!("needs_replan")),
        "accepted" => payload.insert("decision".into(), json!("accepted")),
        _ => None,
    };
    if b(v, "goalPresent")? {
        // A present, non-boolean goal is modeled as an absent value.
        let goal = field(v, "goal")?;
        let goal = if goal.is_null() {
            json!("unknown")
        } else {
            goal.clone()
        };
        payload.insert("goalAchieved".into(), goal);
    }
    let flags = field(v, "flags")?;
    let mut when = Map::new();
    for (model, rust) in [
        ("always", "always"),
        ("needsWork", "needs_work"),
        ("needsReplan", "needs_replan"),
    ] {
        let value = field(flags, model)?;
        if !value.is_null() {
            when.insert(rust.into(), value.clone());
        }
    }
    if !reconcile_review_routing(&mut when, &Value::Object(payload)) {
        return Ok(Value::Null);
    }
    if when.len() != 2 {
        return Err(AdapterError::Rust("replacement shape".into()));
    }
    Ok(json!({"needsReplan": when.get("needs_replan"), "needsWork": when.get("needs_work")}))
}
fn visit_decision(v: &Value) -> Result<Value, AdapterError> {
    let output = if b(v, "hasPayload")? {
        Some(json!({"loopGate": {"decision": field(v, "text")?}}))
    } else {
        None
    };
    let visit = project_gate_visit(
        GateExecution {
            accepted_output: output.as_ref(),
            step_id: "step",
            step_gate_id: None,
            is_gate_step: b(v, "isGateStep")?,
            skipped: b(v, "skippedStatus")?,
            advisory_failed: b(v, "advisoryFailed")?,
        },
        &[],
    );
    Ok(visit.map_or(Value::Null, |visit| encode_decision(visit.decision)))
}
fn normalize(v: &Value) -> Result<Value, AdapterError> {
    let required = field(v, "required")?;
    let mut gates = Vec::new();
    if !required.is_null() {
        let expected = field(required, "expected")?;
        gates.push(Gate {
            id: "g".into(),
            step_id: "step".into(),
            required: true,
            accept_when: AcceptWhen {
                decision: if expected.is_null() {
                    None
                } else {
                    Some(gate_decision(expected)?)
                },
                max_high_findings: optional(field(required, "maxHigh")?)?,
                max_medium_findings: optional(field(required, "maxMedium")?)?,
            },
        });
    }
    let visit = normalize_gate_visit(
        GateVisit {
            gate_id: "g".into(),
            decision: gate_decision(field(v, "decision")?)?,
            findings: vec![],
        },
        n(v, "high")?,
        n(v, "medium")?,
        &gates,
    );
    let suffixes: Vec<&str> = visit
        .findings
        .iter()
        .map(|finding| finding.id.trim_start_matches("gate-policy-g-"))
        .collect();
    Ok(json!([encode_decision(visit.decision), suffixes]))
}
fn policy(v: &Value) -> Result<EffectiveConvergencePolicy, AdapterError> {
    let value = field(v, "policy")?;
    let convergence = |on_stall| -> Result<Convergence, AdapterError> {
        let fields = field(value, "fields")?;
        Ok(Convergence {
            enabled: Some(true),
            max_gate_visits: n(fields, "maxVisits")?,
            max_repeated_finding_rounds: n(fields, "maxRepeated")?,
            on_stall,
        })
    };
    let on_stall = if b(v, "onStallFail")? {
        ViolationAction::Fail
    } else {
        ViolationAction::Warn
    };
    Ok(match kind(value)? {
        "declared" => EffectiveConvergencePolicy::Declared(convergence(on_stall)?),
        "defaultPolicy" => EffectiveConvergencePolicy::Default(convergence(on_stall)?),
        "authoredInactive" => EffectiveConvergencePolicy::AuthoredInactive,
        "disabled" => EffectiveConvergencePolicy::Disabled,
        _ => return Err(AdapterError::Decode("policy".into())),
    })
}
fn guard(v: &Value) -> Result<Value, AdapterError> {
    let corridor = step_ids(field(v, "corridor")?)?;
    let route = publication_guard(
        &policy(v)?,
        b(v, "isGateStep")?,
        violated(v)?,
        corridor.first(),
    );
    Ok(match route {
        GuardRoute::Unchanged => variant("unchanged"),
        GuardRoute::Terminal(entry) => json!({"kind": "terminal", "fields": {"entry": entry}}),
        GuardRoute::Fail => variant("fail"),
        GuardRoute::Abandon => variant("abandon"),
    })
}
fn advisory(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(advisory_guard_fails(
        &policy(v)?,
        b(v, "isGateStep")?,
        violated(v)?
    )))
}
fn transition(v: &Value) -> Result<Transition, AdapterError> {
    let unconditional = b(v, "unconditional")?;
    let condition = (!unconditional).then(|| "flag".to_owned());
    let target = field(v, "target")?;
    let target = match target.as_str() {
        Some(to) => TransitionTarget::Local {
            to_step_id: step(to)?,
            condition,
            label: None,
        },
        None => TransitionTarget::CrossWorkflow {
            workflow_id: WorkflowId::new("other")
                .map_err(|_| AdapterError::Domain("workflow id".into()))?,
            entry_step_id: None,
            resume_step_id: None,
            condition,
            label: None,
        },
    };
    Ok(Transition {
        from_step_id: step(text(v, "source")?)?,
        target,
    })
}
fn transitions(v: &Value) -> Result<Vec<Transition>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("edges".into()))?
        .iter()
        .map(transition)
        .collect()
}
struct CorridorInput {
    graph: WorkflowGraph,
    gates: BTreeSet<StepId>,
    origin: StepId,
    selected: Option<Vec<Transition>>,
}
fn corridor_input(v: &Value) -> Result<CorridorInput, AdapterError> {
    let selected = field(v, "selected")?;
    Ok(CorridorInput {
        graph: WorkflowGraph {
            steps: step_ids(field(v, "steps")?)?,
            transitions: transitions(field(v, "edges")?)?,
        },
        gates: step_ids(field(v, "gates")?)?.into_iter().collect(),
        origin: step(text(v, "origin")?)?,
        selected: if selected.is_null() {
            None
        } else {
            Some(transitions(selected)?)
        },
    })
}
fn corridor(v: &Value) -> Result<Value, AdapterError> {
    let input = corridor_input(v)?;
    let selected: Option<Vec<&TransitionTarget>> = input
        .selected
        .as_ref()
        .map(|edges| edges.iter().map(|edge| &edge.target).collect());
    let corridor = select_gate_corridor(
        &input.graph,
        &input.gates,
        &input.origin,
        selected.as_deref(),
    );
    Ok(json!(corridor.map(|corridor| corridor.steps)))
}
fn stall_corridor(v: &Value) -> Result<Value, AdapterError> {
    let input = corridor_input(v)?;
    let selected: Vec<&TransitionTarget> = input
        .selected
        .iter()
        .flatten()
        .map(|edge| &edge.target)
        .collect();
    let corridor = violation_corridor(&input.graph, &input.gates, &input.origin, &selected);
    Ok(json!(corridor.map(|corridor| corridor.steps)))
}
fn budget(v: &Value) -> Result<Value, AdapterError> {
    let config = field(v, "cfg")?;
    let usage = field(v, "usage")?;
    let budget = Budget {
        max_total_tokens: optional(field(config, "maxTotalTokens")?)?,
        max_wall_clock_ms: optional(field(config, "maxWallClockMs")?)?,
        max_session_attempts: optional(field(config, "maxSessionAttempts")?)?,
        on_exceeded: if b(v, "onExceededFail")? {
            ViolationAction::Fail
        } else {
            ViolationAction::Warn
        },
    };
    let enforcement = enforce_before_step(
        &budget,
        optional(field(usage, "totalTokens")?)?,
        optional(field(usage, "wallClockMs")?)?,
        n(usage, "attemptNumber")?,
        n(v, "visited")?,
    );
    let violation = match enforcement.map(|e| e.kind) {
        None => "none",
        Some(BudgetViolationKind::TokensExceeded) => "tokensExceeded",
        Some(BudgetViolationKind::WallClockExceeded) => "wallClockExceeded",
        Some(BudgetViolationKind::AttemptsExceeded) => "attemptsExceeded",
    };
    Ok(json!({"violation": violation, "fails": enforcement.is_some_and(|e| e.fails)}))
}
fn visit(v: &Value) -> Result<Value, AdapterError> {
    let st = field(v, "st")?;
    let previous = field(st, "lastRejectedFingerprints")?;
    let previous = if previous.is_null() {
        None
    } else {
        Some(strings(previous)?)
    };
    let mut tracker = ConvergenceTracker::default();
    tracker.gates.insert(
        "gate".into(),
        GateState {
            total_visits: n(st, "visits")?,
            blocking_visit_count: n(st, "blockingVisitCount")?,
            repeated_rounds: n(st, "repeatedRounds")?,
            last_rejected_fingerprints: previous
                .map(|p| p.into_iter().map(|x| format!("id:formal:{x}")).collect()),
            triggered: b(st, "stalled")?,
        },
    );
    let result = GateResult {
        gate_id: "gate".into(),
        step_id: String::new(),
        step_execution_id: String::new(),
        decision: gate_decision(field(v, "decision")?)?,
        severity_counts: SeverityCounts::default(),
        blocking_findings: strings(field(v, "fingerprints")?)?
            .iter()
            .map(|f| BlockingFinding {
                id: format!("formal:{f}"),
                ..Default::default()
            })
            .collect(),
        evidence_refs: vec![],
        rerun_policy: None,
        residual_risks: vec![],
        accepted_at: None,
        diagnostics: vec![],
    };
    let policy = Convergence {
        max_gate_visits: n(v, "maxVisits")?,
        max_repeated_finding_rounds: n(v, "maxRepeated")?,
        ..Default::default()
    };
    let violation = tracker.observe("gate", &result, &policy);
    let state = tracker
        .gates
        .get("gate")
        .ok_or_else(|| AdapterError::Rust("missing gate".into()))?;
    let state = json!({
        "visits": state.total_visits.to_string(),
        "blockingVisitCount": state.blocking_visit_count.to_string(),
        "repeatedRounds": state.repeated_rounds.to_string(),
        "lastRejectedFingerprints": state.last_rejected_fingerprints.as_ref().map(|s| s
            .iter()
            .map(|x| x.strip_prefix("id:formal:").unwrap_or(x).to_owned())
            .collect::<Vec<_>>()),
        "stalled": state.triggered,
    });
    let violation = match violation.map(|x| x.kind) {
        None => "none",
        Some(ConvergenceViolationKind::GateVisitsExceeded) => "gateVisitsExceeded",
        Some(ConvergenceViolationKind::RepeatedFindingsStall) => "repeatedFindingsStall",
    };
    Ok(json!([state, variant(violation)]))
}
/// Equal except that fingerprint lists compare as sets.
fn visit_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    let canonical = |value: &Value| {
        let mut value = value.clone();
        if let Some(list) = value
            .pointer_mut("/0/lastRejectedFingerprints")
            .and_then(Value::as_array_mut)
        {
            list.sort_by_key(Value::to_string);
            list.dedup();
        }
        value
    };
    canonical(actual) == canonical(expected)
}
