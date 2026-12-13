//! Terminal decisions based on the work ledger and authoritative session records.

use std::collections::{BTreeMap, BTreeSet};

use noko_session::model::{
    ExecutionStatus, FailureKind, SessionId, SessionSnapshot, SessionStatus,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{Tx, session};
use noko_workflow::loop_evidence::{GateDecision, GateResult, SeverityCounts};
use serde::Deserialize;
use serde_json::{Value, json};

use super::{TransitionError, transition::backend};
use crate::{
    attempt::Attempt,
    decide::{
        completion::{
            CompletionLedger, Finding, FindingSeverity, FindingStatus, GateAcceptance,
            VerificationOutcome,
        },
        guard::{GuardPolicy, GuardSnapshot, GuardViolation, evaluate_guards},
    },
    records::{Decision, DecisionKind},
    task::Task,
};

#[derive(Default)]
pub(super) struct Recorded {
    pub(super) ledger: CompletionLedger,
    pub(super) gates: Vec<GateResult>,
    gate_history_valid: bool,
}

pub(super) fn recorded(
    tx: &Tx<'_>,
    task: &Task,
    attempt: &Attempt,
) -> Result<Recorded, TransitionError> {
    let conn = tx.connection();
    let mut evidence = conn
        .prepare(
            "SELECT payload_json FROM work_evidence WHERE task_id=?1 AND session_id=?2
         AND json_extract(payload_json,'$.kind') IN ('gate','verification') ORDER BY rowid",
        )
        .map_err(backend)?;
    let rows = evidence
        .query_map(params![task.id.as_str(), attempt.session_id], |row| {
            row.get::<_, String>(0)
        })
        .map_err(backend)?;
    let mut data = Recorded {
        gate_history_valid: true,
        ..Recorded::default()
    };
    let mut acceptance = BTreeMap::new();
    for row in rows {
        let envelope: Value = serde_json::from_str(&row.map_err(backend)?).map_err(backend)?;
        let payload = envelope.get("payload").or_else(|| {
            envelope
                .get("payloadRef")
                .filter(|reference| reference["kind"] == "inline")
                .and_then(|reference| reference.get("inline"))
        });
        match envelope["kind"].as_str() {
            Some("verification") => {
                if let Some(name) = payload.and_then(|value| value["id"].as_str()) {
                    data.ledger.verification.push(VerificationOutcome {
                        name: name.to_owned(),
                        passed: payload.is_some_and(|value| value["outcome"] == "passed"),
                    });
                }
            }
            Some("gate") => {
                let gate = payload.and_then(decode_gate).filter(|(result, _)| {
                    task.completion
                        .gates
                        .iter()
                        .all(|gate| gate.id != result.gate_id || gate.step_id == result.step_id)
                });
                if let Some((result, judgment)) = gate {
                    acceptance.insert(
                        (result.gate_id.clone(), result.step_id.clone()),
                        GateJudgment {
                            execution_id: result.step_execution_id.clone(),
                            met: judgment,
                        },
                    );
                    data.gates.push(result);
                } else {
                    data.gate_history_valid = false;
                }
            }
            _ => {}
        }
    }
    let mut findings = conn
        .prepare("SELECT id,payload_json FROM work_findings WHERE task_id=?1")
        .map_err(backend)?;
    let rows = findings
        .query_map(params![task.id.as_str()], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(backend)?;
    for row in rows {
        let (id, payload) = row.map_err(backend)?;
        let value: Value = serde_json::from_str(&payload).map_err(backend)?;
        let severity = match value["severity"]
            .as_str()
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            "low" | "informational" => FindingSeverity::Low,
            "medium" => FindingSeverity::Medium,
            "critical" => FindingSeverity::Critical,
            _ => FindingSeverity::High,
        };
        let status = match value["status"]
            .as_str()
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            "resolved" => FindingStatus::Resolved,
            "dismissed" => FindingStatus::Dismissed,
            _ => FindingStatus::Open,
        };
        data.ledger.findings.push(Finding {
            fingerprint: value["fingerprint"].as_str().unwrap_or(&id).to_owned(),
            severity,
            status,
            gate_id: value["gateId"].as_str().unwrap_or_default().to_owned(),
        });
    }
    if !data.gate_history_valid {
        // A corrupt or unsupported latest gate row cannot uncover an older pass.
        data.gates.clear();
    } else if !task.completion.acceptance.is_empty() {
        let session = SessionId::new(attempt.session_id.clone())
            .ok()
            .and_then(|id| session::load(tx, &id).ok());
        data.ledger.acceptance = acceptance_for(task, &acceptance, session.as_ref());
    }
    Ok(data)
}

struct GateJudgment {
    execution_id: String,
    met: Option<bool>,
}

type GateJudgments = BTreeMap<(String, String), GateJudgment>;

fn acceptance_for(
    task: &Task,
    judgments: &GateJudgments,
    session: Option<&SessionSnapshot>,
) -> Option<GateAcceptance> {
    let session = session?;
    let mut required = task
        .completion
        .gates
        .iter()
        .filter(|gate| gate.required)
        .peekable();
    required.peek()?;
    let mut met = true;
    for gate in required {
        let latest = session.executions.iter().rev().find(|execution| {
            execution.step_id.as_str() == gate.step_id
                && execution.status == ExecutionStatus::Completed
                && execution.accepted_output.is_some()
        })?;
        let judgment = judgments.get(&(gate.id.clone(), gate.step_id.clone()))?;
        if latest.execution_id.as_str() != judgment.execution_id {
            return None;
        }
        let accepted = latest.accepted_output.as_ref()?;
        let verdict = accepted
            .get("payload")
            .unwrap_or(accepted)
            .pointer("/loopGate/acceptance/met")
            .and_then(Value::as_bool)?;
        met &= verdict && judgment.met.unwrap_or(true);
    }
    Some(GateAcceptance { met })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompactGate {
    gate_id: String,
    step_id: String,
    step_execution_id: String,
    decision: GateDecision,
    blocking_finding_count: u64,
}

const BLOCKING_IDENTITIES_UNAVAILABLE: &str = "blocking finding identities unavailable";

fn decode_gate(value: &Value) -> Option<(GateResult, Option<bool>)> {
    let gate = if value.get("blockingFindings").is_some() || value.get("severityCounts").is_some() {
        let gate = GateResult::deserialize(value).ok()?;
        if value
            .get("blockingFindingCount")
            .is_some_and(|count| count.as_u64() != u64::try_from(gate.blocking_findings.len()).ok())
        {
            return None;
        }
        gate
    } else {
        let compact = CompactGate::deserialize(value).ok()?;
        let incomplete = compact.blocking_finding_count != 0;
        if incomplete
            && !matches!(
                compact.decision,
                GateDecision::Rejected | GateDecision::NeedsWork
            )
        {
            return None;
        }
        GateResult {
            gate_id: compact.gate_id,
            step_id: compact.step_id,
            step_execution_id: compact.step_execution_id,
            decision: compact.decision,
            severity_counts: SeverityCounts::default(),
            blocking_findings: vec![],
            evidence_refs: vec![],
            rerun_policy: None,
            residual_risks: vec![],
            accepted_at: None,
            diagnostics: if incomplete {
                vec![BLOCKING_IDENTITIES_UNAVAILABLE.into()]
            } else {
                vec![]
            },
        }
    };
    if gate.gate_id.is_empty() || gate.step_id.is_empty() || gate.step_execution_id.is_empty() {
        return None;
    }
    let met = match value.get("acceptance") {
        Some(acceptance) => Some(acceptance.get("met")?.as_bool()?),
        None => None,
    };
    Some((gate, met))
}

#[derive(Default)]
pub(super) struct Guards {
    pub(super) missing: BTreeSet<&'static str>,
    pub(super) violations: Vec<GuardViolation>,
    pub(super) attempts_exhausted: bool,
}

impl Guards {
    pub(super) fn is_clear(&self) -> bool {
        self.missing.is_empty() && self.violations.is_empty() && !self.attempts_exhausted
    }

    pub(super) fn hard_limit(&self) -> bool {
        self.attempts_exhausted
            || self.violations.iter().any(|violation| {
                matches!(
                    violation,
                    GuardViolation::TokenBudget
                        | GuardViolation::WallClockBudget
                        | GuardViolation::ProposalBudget
                )
            })
    }

    pub(super) fn known_violation(&self) -> bool {
        !self.violations.is_empty() || self.attempts_exhausted
    }

    pub(super) fn evidence(&self) -> Vec<Value> {
        let mut records: Vec<_> = self
            .violations
            .iter()
            .map(|violation| {
                let (code, gate) = match violation {
                    GuardViolation::TokenBudget => ("tokenBudget", None),
                    GuardViolation::WallClockBudget => ("wallClockBudget", None),
                    GuardViolation::ProposalBudget => ("proposalBudget", None),
                    GuardViolation::GateVisits(gate) => ("gateVisits", Some(gate)),
                    GuardViolation::RepeatedFindings(gate) => ("repeatedFindings", Some(gate)),
                    GuardViolation::Inactivity => ("inactivity", None),
                };
                json!({"kind":"guardViolation","violation":code,"gateId":gate})
            })
            .collect();
        if self.attempts_exhausted {
            records.push(json!({"kind":"guardViolation","violation":"attemptBudget"}));
        }
        records.extend(
            self.missing
                .iter()
                .map(|fact| json!({"kind":"guardEvidenceUnavailable","fact":fact})),
        );
        records
    }
}

pub(super) fn guard_evidence(
    tx: &Tx<'_>,
    task: &Task,
    attempt: &Attempt,
    snapshot: &SessionSnapshot,
    recorded: &Recorded,
) -> Result<Guards, TransitionError> {
    let mut assessment = Guards::default();
    let budget = task.guard.budget.as_ref();
    let convergence = task.guard.convergence.as_ref();
    let mut policy = GuardPolicy {
        max_tokens: budget.and_then(|budget| budget.max_total_tokens),
        max_wall_clock_ms: budget.and_then(|budget| budget.max_wall_clock_ms),
        max_proposals: budget.and_then(|budget| budget.max_proposals),
        max_gate_visits: convergence.and_then(|guard| guard.max_gate_visits),
        max_finding_rounds: convergence.and_then(|guard| guard.max_repeated_finding_rounds),
        // A terminal report has no active step. A still-running execution cannot
        // certify the terminal inactivity facts.
        ..GuardPolicy::default()
    };
    if task.guard.inactivity.is_some()
        && snapshot
            .executions
            .iter()
            .any(|execution| execution.status == ExecutionStatus::Running)
    {
        assessment.missing.insert("inactivity");
    }
    let conn = tx.connection();
    let mut stmt = conn.prepare(
        "SELECT attempt_id,session_id,payload_json FROM work_attempts WHERE task_id=?1 AND session_id<>?2 ORDER BY generation,attempt_id",
    ).map_err(backend)?;
    let rows = stmt
        .query_map(params![task.id.as_str(), attempt.session_id], |row| {
            Ok((
                row.get::<_, Option<String>>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
            ))
        })
        .map_err(backend)?;
    let mut observed = GuardSnapshot::default();
    let mut attempts = 1_u64;
    let mut gates = Vec::new();
    let wants_convergence = policy.max_gate_visits.is_some() || policy.max_finding_rounds.is_some();
    let mut complete_gates = recorded.gate_history_valid;
    for row in rows {
        let (id, session_id, payload) = row.map_err(backend)?;
        attempts = attempts.saturating_add(1);
        let history = payload
            .and_then(|value| serde_json::from_str::<Attempt>(&value).ok())
            .filter(|row| {
                id.as_deref() == Some(row.id.as_str())
                    && row.session_id == session_id
                    && row.task_id == task.id
            });
        let outcome = history.and_then(|row| row.outcome);
        if wants_convergence {
            complete_gates &= outcome.is_some();
            if let Some(outcome) = &outcome {
                gates.extend(outcome.gate_results.iter().cloned());
            }
        }
        let saved = (policy.max_tokens.is_some() || policy.max_wall_clock_ms.is_some())
            .then(|| {
                SessionId::new(session_id)
                    .ok()
                    .and_then(|id| session::load(tx, &id).ok())
            })
            .flatten()
            .filter(settled);
        if policy.max_wall_clock_ms.is_some() {
            collect_measure(
                &mut observed.wall_clock_ms,
                &mut assessment.missing,
                "wallClock",
                saved.as_ref().and_then(duration),
            );
        }
        if policy.max_tokens.is_some() {
            let costs = outcome
                .as_ref()
                .filter(|outcome| !outcome.costs.is_empty())
                .map(|outcome| {
                    tokens(
                        outcome
                            .costs
                            .iter()
                            .map(|cost| (cost.step_execution_id.as_str(), cost.total_tokens)),
                    )
                });
            let total = costs.unwrap_or_else(|| saved.as_ref().and_then(session_tokens));
            collect_measure(
                &mut observed.tokens,
                &mut assessment.missing,
                "tokens",
                total,
            );
        }
    }
    if policy.max_tokens.is_some() {
        collect_measure(
            &mut observed.tokens,
            &mut assessment.missing,
            "tokens",
            session_tokens(snapshot),
        );
    }
    if policy.max_wall_clock_ms.is_some() {
        collect_measure(
            &mut observed.wall_clock_ms,
            &mut assessment.missing,
            "wallClock",
            duration(snapshot),
        );
    }
    if policy.max_proposals.is_some() {
        observed.proposals = proposal_count(tx, task, &mut assessment.missing)?;
    }
    if wants_convergence {
        gates.extend(recorded.gates.iter().cloned());
        if complete_gates && !gates.is_empty() {
            if !observe_convergence(&gates, &mut observed) && policy.max_finding_rounds.is_some() {
                assessment.missing.insert("convergence");
            }
        } else {
            assessment.missing.insert("convergence");
            policy.max_gate_visits = None;
            policy.max_finding_rounds = None;
        }
    }
    // Lower bounds can still prove that a budget has been exhausted.
    assessment.violations = evaluate_guards(&policy, &observed);
    let retryable = match snapshot.failure_kind {
        Some(FailureKind::AdapterFailure | FailureKind::PromptTooLarge) => {
            task.director.deterministic.rerun_on_adapter_failure
        }
        Some(FailureKind::NodeTimeout) => task.director.deterministic.rerun_on_node_timeout,
        _ => false,
    };
    assessment.attempts_exhausted = snapshot.status == SessionStatus::Failed
        && retryable
        && budget
            .and_then(|budget| budget.max_attempts)
            .is_some_and(|max| attempts >= max);
    Ok(assessment)
}

fn settled(snapshot: &SessionSnapshot) -> bool {
    snapshot.status.is_terminal() || snapshot.status == SessionStatus::Suspended
}

fn duration(snapshot: &SessionSnapshot) -> Option<u64> {
    if snapshot.updated_at < snapshot.created_at {
        return None;
    }
    u64::try_from((snapshot.updated_at - snapshot.created_at).num_milliseconds()).ok()
}

fn session_tokens(snapshot: &SessionSnapshot) -> Option<u64> {
    tokens(snapshot.executions.iter().map(|execution| {
        (
            execution.execution_id.as_str(),
            u64::try_from(execution.tokens).ok(),
        )
    }))
}

fn tokens<'a>(items: impl Iterator<Item = (&'a str, Option<u64>)>) -> Option<u64> {
    let costs: BTreeMap<_, _> = items.collect();
    costs
        .into_values()
        .try_fold(0_u64, |total, cost| Some(total.saturating_add(cost?)))
}

fn collect_measure(
    total: &mut u64,
    missing: &mut BTreeSet<&'static str>,
    name: &'static str,
    value: Option<u64>,
) {
    if let Some(value) = value {
        *total = total.saturating_add(value);
    } else {
        missing.insert(name);
    }
}

fn proposal_count(
    tx: &Tx<'_>,
    task: &Task,
    missing: &mut BTreeSet<&'static str>,
) -> Result<u64, TransitionError> {
    let mut stmt = tx
        .connection()
        .prepare("SELECT id,payload_json FROM work_decisions WHERE task_id=?1")
        .map_err(backend)?;
    let rows = stmt
        .query_map(params![task.id.as_str()], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(backend)?;
    let mut count = 0_u64;
    for row in rows {
        let (id, payload) = row.map_err(backend)?;
        match serde_json::from_str::<Decision>(&payload) {
            Ok(decision) if decision.task_id == task.id && decision.id.as_str() == id => {
                if matches!(decision.kind, DecisionKind::ProposeWorkflowChange { .. }) {
                    count = count.saturating_add(1);
                }
            }
            _ => {
                missing.insert("proposals");
            }
        }
    }
    Ok(count)
}

fn observe_convergence(gates: &[GateResult], observed: &mut GuardSnapshot) -> bool {
    let mut previous = BTreeMap::new();
    let mut incomplete_rounds = BTreeSet::new();
    for gate in gates {
        let visits = observed
            .gate_visits
            .entry(gate.gate_id.clone())
            .or_default();
        *visits = visits.saturating_add(1);
        let rounds = observed
            .finding_rounds
            .entry(gate.gate_id.clone())
            .or_default();
        match gate.decision {
            GateDecision::Accepted => {
                *rounds = 0;
                previous.remove(&gate.gate_id);
                incomplete_rounds.remove(gate.gate_id.as_str());
            }
            GateDecision::Skipped => {}
            GateDecision::Rejected | GateDecision::NeedsWork => {
                if gate
                    .diagnostics
                    .iter()
                    .any(|diagnostic| diagnostic == BLOCKING_IDENTITIES_UNAVAILABLE)
                {
                    incomplete_rounds.insert(gate.gate_id.as_str());
                    previous.remove(&gate.gate_id);
                    *rounds = 0;
                    continue;
                }
                let findings: BTreeSet<_> = gate
                    .blocking_findings
                    .iter()
                    .map(|finding| (&finding.id, &finding.file_path, &finding.message))
                    .collect();
                *rounds = if previous.get(&gate.gate_id) == Some(&findings) {
                    rounds.saturating_add(1)
                } else {
                    1
                };
                previous.insert(gate.gate_id.clone(), findings);
            }
        }
    }
    incomplete_rounds.is_empty()
}
