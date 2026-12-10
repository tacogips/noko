//! Branch steps interrupted mid-execution. Their effect is unknown, so a resume
//! runs them again only when the operator names them (Riela re-runs them).
use super::{super::route_witness, *};
use noko_session::{ExecutionId, InterruptedStep};
use noko_workflow::{model::NodeId, validate::ValidatedWorkflow};
use std::collections::BTreeSet;

/// The host routes, by node, that a local branch of this workflow may record
/// besides its registered agent driver.
pub(super) fn branch_routes(
    workflow: &ValidatedWorkflow,
    driver: &DispatchDriver,
    gather: Option<&route_witness::CatalogGatherRouteWitness>,
) -> Vec<(NodeId, String)> {
    workflow
        .steps
        .iter()
        .filter_map(|step| {
            let identity = if matches!(
                driver.nodes.get(&step.step.node_id),
                Some(DispatchNode::Projection)
            ) {
                route_witness::PROJECTION_ROUTE_IDENTITY
            } else if let Some(witness) = gather.filter(|witness| witness.matches(driver, step)) {
                witness.identity.as_str()
            } else if route_witness::dispatch_route(driver, step) {
                route_witness::DISPATCH_ROUTE_IDENTITY
            } else {
                return None;
            };
            Some((step.step.node_id.clone(), identity.to_owned()))
        })
        .collect()
}

/// Name every interrupted step and both ways out of the run.
fn refusal(root: &SessionId, steps: &[InterruptedStep]) -> ExecutionRejection {
    let root = root.as_str();
    let named: Vec<_> = steps
        .iter()
        .map(|step| {
            format!(
                "step '{}' (execution {}, branch session {})",
                step.step_id,
                step.execution_id.as_str(),
                step.session_id.as_str()
            )
        })
        .collect();
    let flags: Vec<_> = steps
        .iter()
        .map(|step| format!("--acknowledge-interrupted {}", step.execution_id.as_str()))
        .collect();
    reject(
        "INTERRUPTED_STEP_UNKNOWN_EFFECT",
        &format!(
            "interrupted branch {}: its effect is unknown, so it is not run again \
             automatically. Check what it did, then either re-run it with \
             `noko session resume {root} {}` (GraphQL: resumeSession \
             options.acknowledgeInterruptedExecutions), or end the run with \
             `noko session resume {root} --cancel-interrupted` (GraphQL: stopSession)",
            named.join(", "),
            flags.join(" ")
        ),
    )
}

/// A git step stopped inside its attempt: its effect is recorded in its own
/// lineage and a claimed attempt cannot be adopted, so the run cannot go on.
pub(super) fn git_refusal(
    root: &SessionId,
    execution: &noko_session::StepExecution,
) -> ExecutionRejection {
    reject(
        "INTERRUPTED_STEP_UNKNOWN_EFFECT",
        &format!(
            "interrupted git step '{}' (execution {}): the run stopped inside a git \
             attempt, whose effect is unknown and cannot be adopted, so it is not run \
             again. Check the repository, then end the run with \
             `noko session resume {} --cancel-interrupted` (GraphQL: stopSession)",
            execution.step_id,
            execution.execution_id.as_str(),
            root.as_str()
        ),
    )
}

/// What a resume over interrupted branch steps carries forward.
#[derive(Default)]
pub(super) struct Interrupted {
    /// Recorded in the run's recovery lineage after an acknowledgement.
    pub reason: Option<String>,
    /// The refusal that answers a run which then cannot proceed.
    pub deferred: Option<ExecutionRejection>,
}

impl SqliteExecutionProvider {
    /// Decide what a resume does with the step of the root run that stopped
    /// inside its attempt. An effect-free step runs again; any other runs again
    /// only when the operator names its execution. Returns the execution to
    /// settle and the reason to record.
    pub(super) fn admit_interrupted_root(
        &self,
        snapshot: &SessionSnapshot,
        step: &noko_workflow::validate::ValidatedStep,
        kind: &str,
        effect_free: bool,
        acknowledged: &mut Vec<String>,
    ) -> Result<Option<(ExecutionId, String)>, ExecutionRejection> {
        let Some(execution) = snapshot
            .executions
            .iter()
            .find(|entry| entry.status == noko_session::ExecutionStatus::Running)
        else {
            return Ok(None);
        };
        // Settled and awaiting publication: nothing is unknown.
        if execution.accepted_output.is_some() {
            return Ok(None);
        }
        self.store
            .interrupted_root_step(snapshot)
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        let id = execution.execution_id.as_str().to_owned();
        let named = acknowledged.contains(&id);
        let describe = format!(
            "step '{}' ({} node '{}', execution {})",
            step.step.id, kind, step.step.node_id, id
        );
        if named {
            acknowledged.retain(|item| *item != id);
            return Ok(Some((
                execution.execution_id.clone(),
                format!("operator acknowledged the re-run of interrupted {describe}"),
            )));
        }
        if effect_free {
            return Ok(Some((
                execution.execution_id.clone(),
                format!("interrupted {describe} has no effect outside the session and ran again"),
            )));
        }
        let root = snapshot.session_id.as_str();
        Err(reject(
            "INTERRUPTED_STEP_UNKNOWN_EFFECT",
            &format!(
                "interrupted {describe}: its effect is unknown, so it is not run again \
                 automatically. Check what it did, then either re-run it with \
                 `noko session resume {root} --acknowledge-interrupted {id}` (GraphQL: \
                 resumeSession options.acknowledgeInterruptedExecutions), or end the run \
                 with `noko session resume {root} --cancel-interrupted` (GraphQL: stopSession)"
            ),
        ))
    }

    /// Refuse a resume over an interrupted branch step unless exactly those
    /// steps are acknowledged.
    ///
    /// `external` is a fanout into another workflow: the runner must first
    /// report a drifted callee, so an unacknowledged resume goes on and the
    /// refusal is returned for it to answer if the run cannot proceed.
    pub(super) fn admit_interrupted(
        &self,
        snapshot: &SessionSnapshot,
        owner: &str,
        source: Option<&ExecutionId>,
        acknowledged: Vec<String>,
        external: bool,
    ) -> Result<Interrupted, ExecutionRejection> {
        let steps = match source {
            Some(source) => self
                .store
                .interrupted_local_steps(&snapshot.session_id, source)
                .map_err(|_| unavailable())?,
            None => Vec::new(),
        };
        let unmatched = || {
            reject(
                "UNSUPPORTED_OVERRIDE",
                "the session has no interrupted branch step to acknowledge",
            )
        };
        let (Some(source), false) = (source, steps.is_empty()) else {
            return if acknowledged.is_empty() {
                Ok(Interrupted::default())
            } else {
                Err(unmatched())
            };
        };
        let acknowledged: BTreeSet<ExecutionId> = acknowledged
            .into_iter()
            .map(|id| ExecutionId::new(id).map_err(|_| unmatched()))
            .collect::<Result<_, _>>()?;
        if acknowledged != steps.iter().map(|step| step.execution_id.clone()).collect() {
            let refused = refusal(&snapshot.session_id, &steps);
            if external && acknowledged.is_empty() {
                return Ok(Interrupted {
                    deferred: Some(refused),
                    ..Interrupted::default()
                });
            }
            return Err(refused);
        }
        self.store
            .acknowledge_interrupted_steps(snapshot, owner, source, &acknowledged, self.clock.now())
            .map_err(|_| unavailable())?;
        Ok(Interrupted {
            reason: Some(format!(
                "operator acknowledged the re-run of interrupted execution(s) {}",
                acknowledged
                    .iter()
                    .map(ExecutionId::as_str)
                    .collect::<Vec<_>>()
                    .join(", ")
            )),
            deferred: None,
        })
    }
}
