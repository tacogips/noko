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
    let owned = store
        .store
        .load_owned_snapshot_with_admission(&snapshot.session_id, &owner)
        .map_err(|e| e.to_string())?
        .ok_or("session not found")?;
    let source = owned
        .admission
        .as_ref()
        .and_then(|a| a.get("workflowSource"))
        .ok_or(POLICY_PENDING)?;
    let field = |name| {
        source
            .get(name)
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| format!("missing pinned workflow {name}"))
    };
    let pin = noko_workflow::model::WorkflowSourcePin {
        origin_id: field("originId")?,
        mutable_registry_digest: field("mutableRegistryDigest")?,
        definition_revision: field("definitionRevision")?,
    };
    let home = ctx.app_root.join("workflows");
    let registry = noko_registry::mutable::MutableRegistry::new(
        home.join("temporary-workflows"),
        ctx.app_root.join("tmp"),
    );
    let catalog = crate::composition::parents::with_installed_parents(
        noko_registry::catalog::Catalog::new(ctx.cwd.clone(), home, registry),
        &ctx.app_root,
        &ctx.cwd,
    );
    let document = catalog
        .open_pinned_definition(&pin)
        .map_err(|e| e.to_string())?;
    if document.runtime.workflow.id != snapshot.workflow_id {
        return Err("pinned workflow id does not match session".into());
    }
    Ok(document.runtime.workflow.loop_metadata)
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
