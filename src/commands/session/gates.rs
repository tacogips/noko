//! Reconstruct gate decisions from trusted receipts and the admitted workflow policy.
use crate::composition::{Composition, session_store::LocalSessionStore};
use noko_loop::{
    GateResult, Metadata,
    gate::{StepOutcome, parse_gate},
};
use noko_session::{SessionSnapshot, SessionStore};

pub(super) const POLICY_PENDING: &str =
    "gate policy pending: session has no pinned workflow source";

pub(super) fn policy(
    store: &LocalSessionStore,
    ctx: &Composition,
    snapshot: &SessionSnapshot,
) -> Result<Option<Metadata>, String> {
    let owner = crate::composition::session_store::local_session_owner_id();
    let _owned = store
        .store
        .load_owned_snapshot_with_admission(&snapshot.session_id, &owner)
        .map_err(|e| e.to_string())?
        .ok_or("session not found")?;
    let db_snapshot = match crate::composition::execution::resolve::resolve_db_workflow(
        ctx,
        store,
        snapshot.workflow_id.as_str(),
        None,
        false,
    ) {
        Ok(db_snapshot) => db_snapshot,
        Err(crate::composition::execution::resolve::ResolutionError::UnknownWorkflow) => {
            return Err(POLICY_PENDING.into());
        }
        Err(err) => return Err(err.to_string()),
    };
    let workflow: noko_workflow::model::AuthoredWorkflow =
        serde_json::from_str(&db_snapshot.record.definition_json).map_err(|e| e.to_string())?;
    if workflow.id != snapshot.workflow_id {
        return Err("pinned workflow id does not match session".into());
    }
    Ok(workflow.loop_metadata)
}

pub(super) fn decisions(
    store: &LocalSessionStore,
    snapshot: &SessionSnapshot,
    policy: Option<&Metadata>,
) -> Result<Vec<GateResult>, String> {
    let mut gates = Vec::new();
    for execution in &snapshot.executions {
        let Some(receipt) = store
            .store
            .review_receipt(&snapshot.session_id, &execution.execution_id)
            .map_err(|e| e.to_string())?
        else {
            continue;
        };
        let Some(output) = execution.accepted_output.as_ref() else {
            continue;
        };
        let authored = policy.and_then(|p| {
            p.gates
                .iter()
                .find(|g| g.id == receipt.gate_id && g.step_id == execution.step_id.as_str())
        });
        if policy.is_some() && authored.is_none() {
            continue;
        }
        let default_policy = Default::default();
        let mut gate = parse_gate(
            output,
            StepOutcome::Completed,
            authored.map_or(&default_policy, |g| &g.accept_when),
        );
        gate.gate_id = receipt.gate_id;
        gate.step_id = execution.step_id.to_string();
        gate.step_execution_id = execution.execution_id.to_string();
        gates.push(gate);
    }
    Ok(gates)
}
