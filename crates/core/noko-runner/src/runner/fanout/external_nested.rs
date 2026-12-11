//! Bounded pre-admission of the reachable callee graph.
use super::{self as external, ExternalCalleeResolver};
use crate::runner::{
    WorkflowRunner,
    execution::{SequentialRunError, StepFailure},
};
use noko_session::{FailureKind, MAX_CROSS_WORKFLOW_DEPTH, MAX_EXTERNAL_DEPTH, PinnedCallee};
use noko_workflow::{
    model::{StepId, TransitionTarget, WorkflowId},
    validate::ValidatedWorkflow,
};
use std::collections::{BTreeSet, VecDeque};

fn blocked(reason: &str) -> SequentialRunError {
    SequentialRunError::Step(StepFailure {
        kind: FailureKind::PolicyBlocked,
        message: reason.into(),
        rerun_restart: None,
        teardown: None,
    })
}

pub(crate) fn check(
    root: &WorkflowId,
    pins: &[PinnedCallee],
    next: &WorkflowId,
) -> Result<(), SequentialRunError> {
    if pins.len() >= MAX_EXTERNAL_DEPTH as usize {
        return Err(blocked("external_callee_depth_exceeded"));
    }
    if root == next || pins.iter().any(|pin| &pin.workflow_id == next) {
        return Err(blocked("external_callee_cycle"));
    }
    Ok(())
}

/// The authenticated chain accompanies each durable child snapshot.
pub(crate) fn chain(
    snapshot: &noko_session::SessionSnapshot,
) -> Result<Vec<PinnedCallee>, noko_session::StoreError> {
    match snapshot.metadata.get("externalPinChain") {
        Some(value) => serde_json::from_value(value.clone())
            .map_err(|_| noko_session::StoreError::InvocationConflict),
        None => Ok(Vec::new()),
    }
}

pub(crate) fn check_snapshot(
    snapshot: &noko_session::SessionSnapshot,
    next: &WorkflowId,
) -> Result<(), SequentialRunError> {
    let pins = chain(snapshot)?;
    let root = snapshot
        .metadata
        .get("externalRootWorkflowId")
        .map(|v| {
            serde_json::from_value(v.clone())
                .map_err(|_| noko_session::StoreError::InvocationConflict)
        })
        .transpose()?
        .unwrap_or_else(|| snapshot.workflow_id.clone());
    check(&root, &pins, next)
}
/// A workflow whose own calls still have to be admitted.
struct Pending {
    workflow: ValidatedWorkflow,
    /// Calls of either kind between the launched workflow and this one.
    depth: u32,
    /// Where the current run of consecutive external fanouts started.
    fanout_root: WorkflowId,
    fanout_pins: Vec<PinnedCallee>,
}

/// Admit every statically reachable callee, following cross-workflow and
/// external fanout edges in any combination, before any session is created.
///
/// The traversal is breadth first, so a workflow is first seen at its smallest
/// depth, and nothing past the dispatch depth is followed. Each (workflow,
/// entry) cross-workflow call is admitted once and expanded once, so call cycles
/// terminate. Consecutive external fanouts stay subject to [`check`].
pub(crate) fn admit_graph(
    runner: &WorkflowRunner,
    workflow: &ValidatedWorkflow,
    resolver: Option<&dyn ExternalCalleeResolver>,
    timeout: Option<u64>,
) -> Result<(), SequentialRunError> {
    let Some(resolver) = resolver else {
        return require_no_calls(workflow);
    };
    let root = workflow.definition.authored().id.clone();
    let mut admitted = BTreeSet::new();
    let mut expanded = BTreeSet::from([root.clone()]);
    let mut pending = VecDeque::from([Pending {
        workflow: workflow.clone(),
        depth: 0,
        fanout_root: root,
        fanout_pins: Vec::new(),
    }]);
    while let Some(caller) = pending.pop_front() {
        let depth = caller.depth + 1;
        for edge in caller.workflow.definition.transitions() {
            match &edge.target {
                TransitionTarget::CrossWorkflow {
                    workflow_id,
                    entry_step_id: Some(entry),
                    ..
                } => {
                    if !admitted.insert((workflow_id.clone(), entry.clone())) {
                        continue;
                    }
                    let callee = admit_cross_target(
                        runner,
                        resolver,
                        &caller.workflow,
                        workflow_id,
                        entry,
                        timeout,
                    )
                    .map_err(|error| match error {
                        // Name the callee: the failing call may be several levels down.
                        SequentialRunError::Step(failure) if caller.depth > 0 => {
                            blocked(&format!("{} (callee '{workflow_id}')", failure.message))
                        }
                        other => other,
                    })?;
                    if depth < MAX_CROSS_WORKFLOW_DEPTH && expanded.insert(workflow_id.clone()) {
                        pending.push_back(Pending {
                            workflow: callee.run.workflow,
                            depth,
                            fanout_root: workflow_id.clone(),
                            fanout_pins: Vec::new(),
                        });
                    }
                }
                TransitionTarget::Fanout {
                    fanout_decl,
                    external_workflow_id: Some(id),
                    target_step_id,
                    ..
                } => {
                    check(&caller.fanout_root, &caller.fanout_pins, id)?;
                    let callee = external::admit_callee(
                        runner,
                        resolver,
                        &caller.workflow.definition.authored().id,
                        None,
                        fanout_decl,
                        false,
                        id,
                        target_step_id,
                        timeout,
                        Default::default(),
                    )?;
                    if depth < MAX_CROSS_WORKFLOW_DEPTH {
                        let mut fanout_pins = caller.fanout_pins.clone();
                        fanout_pins.push(callee.pin);
                        pending.push_back(Pending {
                            workflow: callee.run.workflow,
                            depth,
                            fanout_root: caller.fanout_root.clone(),
                            fanout_pins,
                        });
                    }
                }
                _ => {}
            }
        }
    }
    Ok(())
}

/// Without a trusted resolver only a workflow that calls nothing is admissible.
fn require_no_calls(workflow: &ValidatedWorkflow) -> Result<(), SequentialRunError> {
    let targets = || workflow.definition.transitions().iter().map(|e| &e.target);
    if targets().any(|target| {
        matches!(
            target,
            TransitionTarget::CrossWorkflow {
                entry_step_id: Some(_),
                ..
            }
        )
    }) {
        return Err(blocked(
            "cross-workflow transitions require a trusted callee resolver",
        ));
    }
    if targets().any(|target| {
        matches!(
            target,
            TransitionTarget::Fanout {
                external_workflow_id: Some(_),
                ..
            }
        )
    }) {
        return Err(blocked(
            "external fanout requires a trusted callee resolver",
        ));
    }
    Ok(())
}

fn admit_cross_target(
    runner: &WorkflowRunner,
    resolver: &dyn ExternalCalleeResolver,
    caller: &ValidatedWorkflow,
    workflow_id: &WorkflowId,
    entry: &StepId,
    timeout: Option<u64>,
) -> Result<external::ResolvedCallee, SequentialRunError> {
    external::admit_callee(
        runner,
        resolver,
        &caller.definition.authored().id,
        None,
        &external::cross_workflow_declaration(),
        true,
        workflow_id,
        entry,
        timeout,
        Default::default(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id(value: &str) -> WorkflowId {
        WorkflowId::new(value).unwrap()
    }
    fn pin(value: &str) -> PinnedCallee {
        PinnedCallee {
            workflow_id: id(value),
            definition_digest: "a".repeat(64),
            authority: "owner".into(),
            entry_step_id: StepId::new("entry").unwrap(),
        }
    }
    fn reason(result: Result<(), SequentialRunError>) -> String {
        match result {
            Err(SequentialRunError::Step(failure)) => {
                assert_eq!(failure.kind, FailureKind::PolicyBlocked);
                failure.message
            }
            other => panic!("unexpected result: {other:?}"),
        }
    }
    #[test]
    fn cycle_and_depth_are_bounded_before_admission() {
        let root = id("root");
        let chain = vec![pin("one"), pin("two"), pin("three")];
        assert!(check(&root, &chain, &id("four")).is_ok());
        assert_eq!(reason(check(&root, &chain, &root)), "external_callee_cycle");
        assert_eq!(
            reason(check(&root, &chain, &id("one"))),
            "external_callee_cycle"
        );
        let mut full = chain;
        full.push(pin("four"));
        assert_eq!(
            reason(check(&root, &full, &id("five"))),
            "external_callee_depth_exceeded"
        );
    }
}
