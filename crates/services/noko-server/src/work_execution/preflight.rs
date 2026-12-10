//! Callee preflight of Work admission.
//!
//! A claimed run writes its session row at admission, so the whole reachable
//! callee graph is admitted before that, by the checks a launch uses.

use std::sync::{Arc, OnceLock};

use noko_graphql::execution::{ExecutionFactory, ExecutionRejection, admit_callees};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{WorkflowRunner, execution::StepExecutionDriver},
};
use noko_workflow::{
    model::{TransitionTarget, WorkflowDefinition},
    validate::ValidationContext,
};

use super::{WorkAdmissionError, WorkIngress, WorkLauncher};

/// The executing catalog, shared by a launcher and its ingress.
pub(super) type CalleeCatalog = Arc<OnceLock<Arc<dyn ExecutionFactory>>>;

fn calls_workflows(definition: &WorkflowDefinition) -> bool {
    definition.transitions().iter().any(|edge| {
        matches!(
            edge.target,
            TransitionTarget::CrossWorkflow { .. }
                | TransitionTarget::Fanout {
                    external_workflow_id: Some(_),
                    ..
                }
        )
    })
}

/// Admit every callee reachable from the Work workflow `workflow_name`:
/// resolution, preflight, entry step and timeout route, with the resolver the
/// claimed run will use. It has no side effects and does nothing for a workflow
/// that calls no other workflow.
pub fn admit_work_callees(
    factory: &dyn ExecutionFactory,
    workflow_name: &str,
) -> Result<(), ExecutionRejection> {
    let workflow = factory.resolve(workflow_name, None)?;
    if !calls_workflows(&workflow.definition) {
        return Ok(());
    }
    let runner = WorkflowRunner::default();
    let validated = runner
        .prepare(
            PreflightRequest {
                definition: workflow.definition.clone(),
                payloads: &workflow.payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps: None,
                max_loop_iterations: workflow.max_loop_iterations,
                stall_recovery: None,
                supports_live_cross_workflow: true,
            },
            &ValidationContext {
                catalog: &workflow.catalog,
                actions: &workflow.actions,
            },
        )
        .map_err(|error| ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message: format!("workflow validation failed: {error}"),
        })?;
    let driver = factory.driver(&validated.workflow, &workflow.payloads)?;
    let claimed = factory.claimed_callees();
    admit_callees(
        &runner,
        &validated.workflow,
        claimed.as_deref().or_else(|| driver.external_callees()),
        // A claimed run has no default step timeout.
        None,
    )
}

/// Whether the admission evidence records a workflow that calls another.
fn evidence_calls(evidence: &serde_json::Value) -> bool {
    evidence
        .get("workflow")
        .and_then(|workflow| serde_json::from_value(workflow.clone()).ok())
        .and_then(|workflow| WorkflowDefinition::materialize(workflow).ok())
        .is_some_and(|definition| calls_workflows(&definition))
}

impl WorkLauncher {
    /// Give admission the catalog that executes this launcher's work. A serving
    /// host binds its own; the first binding stays. Until then a workflow that
    /// calls another workflow is refused. This is a host-only port.
    pub fn bind_callee_preflight(&self, factory: Arc<dyn ExecutionFactory>) {
        let _ = self.callees.set(factory);
    }

    /// Refuse a start before any row exists. A successor passes the evidence its
    /// predecessor was admitted with.
    pub(super) fn preflight_callees(
        &self,
        workflow_name: &str,
        evidence: Option<&serde_json::Value>,
    ) -> Result<(), WorkAdmissionError> {
        let declared = evidence.is_some_and(evidence_calls);
        let Some(factory) = self.callees.get() else {
            return if declared {
                Err(WorkAdmissionError::Callees(
                    "callee preflight is not available".into(),
                ))
            } else {
                Ok(())
            };
        };
        // A workflow the catalog cannot resolve fails when it runs, as before,
        // unless it is known to call others.
        if !declared && factory.resolve(workflow_name, None).is_err() {
            return Ok(());
        }
        admit_work_callees(factory.as_ref(), workflow_name)
            .map_err(|rejection| WorkAdmissionError::Callees(rejection.message))
    }
}

impl WorkIngress {
    pub(crate) fn bind_callee_preflight(&self, factory: Arc<dyn ExecutionFactory>) {
        let _ = self.callees.set(factory);
    }
}
