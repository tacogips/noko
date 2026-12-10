//! Views of a validated workflow and its executions as `noko-loop` inputs.

use std::collections::BTreeSet;

use noko_loop::{
    GateDecision, GateResult, SeverityCounts,
    convergence::{ConvergenceViolation, ConvergenceViolationKind},
    corridor::collect_gate_step_ids,
    gate_visit::{GateExecution, GateVisit, project_gate_visit},
};
use noko_session::{ExecutionStatus, StepExecution};
use noko_workflow::{
    model::{StepId, WorkflowGraph},
    step_policy::{self, StepFailurePolicy},
    validate::ValidatedWorkflow,
};

/// The local topology and the gate steps of one workflow.
pub(super) struct Topology {
    pub graph: WorkflowGraph,
    pub gates: BTreeSet<StepId>,
}

pub(super) fn topology(workflow: &ValidatedWorkflow) -> Topology {
    Topology {
        graph: WorkflowGraph {
            steps: workflow
                .steps
                .iter()
                .map(|step| step.step.id.clone())
                .collect(),
            transitions: workflow.definition.transitions().to_vec(),
        },
        gates: collect_gate_step_ids(&workflow.definition),
    }
}

/// The gate visit recorded by one execution, with an optional intended status
/// for an execution whose publication is not yet committed.
pub(super) fn visit(
    workflow: &ValidatedWorkflow,
    execution: &StepExecution,
    intended: Option<ExecutionStatus>,
) -> Option<GateVisit> {
    let gates = workflow
        .definition
        .authored()
        .loop_metadata
        .as_ref()
        .map_or(&[][..], |metadata| metadata.gates.as_slice());
    let step = workflow
        .steps
        .iter()
        .find(|step| step.step.id == execution.step_id);
    let metadata = step.and_then(|step| step_policy::step_loop(&step.step));
    let status = intended.unwrap_or(execution.status);
    let advisory = step
        .is_some_and(|step| step_policy::failure_policy(&step.step) == StepFailurePolicy::Advisory);
    project_gate_visit(
        GateExecution {
            accepted_output: execution.accepted_output.as_ref(),
            step_id: execution.step_id.as_str(),
            step_gate_id: metadata.as_ref().and_then(|m| m.gate_id.as_deref()),
            is_gate_step: metadata.as_ref().is_some_and(|m| m.is_gate()),
            skipped: status == ExecutionStatus::Skipped,
            advisory_failed: status == ExecutionStatus::Failed && advisory,
        },
        gates,
    )
}

/// The tracker input for a projected visit.
pub(super) fn gate_result(decision: GateDecision, visit: GateVisit) -> GateResult {
    GateResult {
        gate_id: visit.gate_id,
        step_id: String::new(),
        step_execution_id: String::new(),
        decision,
        severity_counts: SeverityCounts::default(),
        blocking_findings: visit.findings,
        evidence_refs: Vec::new(),
        rerun_policy: None,
        residual_risks: Vec::new(),
        accepted_at: None,
        diagnostics: Vec::new(),
    }
}

pub(super) const fn kind_name(kind: ConvergenceViolationKind) -> &'static str {
    match kind {
        ConvergenceViolationKind::GateVisitsExceeded => "gateVisitsExceeded",
        ConvergenceViolationKind::RepeatedFindingsStall => "repeatedFindingsStall",
    }
}

pub(super) fn diagnostic(violation: &ConvergenceViolation) -> String {
    let summary = violation.fingerprints.join(", ");
    let suffix = if summary.is_empty() {
        String::new()
    } else {
        format!("; fingerprints: [{summary}]")
    };
    format!(
        "loop convergence stalled at gate '{}' with {} visits and {} repeated finding rounds{suffix}",
        violation.gate_id, violation.gate_visits, violation.repeated_rounds
    )
}
