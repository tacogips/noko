//! Structured turn execution using the local workflow provider.
use crate::composition::{
    Composition,
    execution::{
        build::{self, LocalExecutionConfig},
        resolve::WorkflowRef,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls},
    registry::WorkflowJsonObject,
};
use noko_orchestrator::{
    archetypes::{Archetypes, DistillProposals, ResearchAnswer, RouteDecision},
    launcher::{BoxFuture, StructuredTurn, TurnError, TurnKind, TurnRunner},
};
use noko_workflow::instance::Backend;
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;

/// Runs validated structured turns through the owner-bound local provider.
pub struct CompositionTurnRunner {
    context: Composition,
    working_dir: PathBuf,
    scenario: Option<PathBuf>,
    vendor: Backend,
    model: String,
}
impl CompositionTurnRunner {
    /// Construct with the persona's explicitly configured backend and model.
    pub fn new(
        context: Composition,
        working_dir: PathBuf,
        scenario: Option<PathBuf>,
        vendor: Backend,
        model: String,
    ) -> Self {
        Self {
            context,
            working_dir,
            scenario,
            vendor,
            model,
        }
    }
}
impl TurnRunner for CompositionTurnRunner {
    fn run_structured(
        &self,
        turn: StructuredTurn,
    ) -> BoxFuture<'_, Result<serde_json::Value, TurnError>> {
        Box::pin(async move {
            let deadline = tokio::time::Instant::now()
                .checked_add(turn.timeout)
                .ok_or_else(|| TurnError("turn timeout is too large".into()))?;
            if self.scenario.is_none() {
                return Err(TurnError(
                    "read-only drone sandbox enforcement is unavailable".into(),
                ));
            }
            if matches!(self.vendor, Backend::Cursor) {
                return Err(TurnError("Cursor turns require cursor-acp".into()));
            }
            let kind = match turn.kind {
                TurnKind::Route => noko_orchestrator::archetypes::TurnKind::Route,
                TurnKind::GenerateWorkflow => {
                    noko_orchestrator::archetypes::TurnKind::GenerateWorkflow
                }
                TurnKind::ResearchAnswer => noko_orchestrator::archetypes::TurnKind::ResearchAnswer,
                TurnKind::Distill => noko_orchestrator::archetypes::TurnKind::Distill,
            };
            let bound = Archetypes::load()
                .and_then(|a| a.bind_turn(kind, self.vendor.clone(), &self.model))
                .map_err(TurnError)?;
            let node_patch = bound_agent_patch(&bound.payloads)?;
            let temp_parent = self.context.app_root.join("tmp");
            noko_fsafe::ensure_private_dir(&temp_parent, &Default::default())
                .map_err(|e| TurnError(e.to_string()))?;
            let temp = tempfile::Builder::new()
                .prefix("drone-turn-")
                .tempdir_in(temp_parent)
                .map_err(|e| TurnError(e.to_string()))?;
            let workflow = temp.path().join("workflow");
            noko_fsafe::ensure_private_dir(&workflow, &Default::default())
                .map_err(|e| TurnError(e.to_string()))?;
            let definition = super::materialize_bound_agents(
                &workflow,
                &bound.definition,
                &bound.payloads,
                Some(&turn.input),
            )
            .map_err(TurnError)?;
            std::fs::write(
                workflow.join("workflow.json"),
                serde_json::to_vec(&definition).map_err(|e| TurnError(e.to_string()))?,
            )
            .map_err(|e| TurnError(e.to_string()))?;
            // A single mock file can supply different outputs for the host's
            // structured turn kinds while remaining a normal runner scenario.
            let scenario = if let Some(path) = &self.scenario {
                let bytes = std::fs::read(path).map_err(|e| TurnError(e.to_string()))?;
                let mut value: serde_json::Value =
                    serde_json::from_slice(&bytes).map_err(|e| TurnError(e.to_string()))?;
                let key = match turn.kind {
                    TurnKind::Route => "route",
                    TurnKind::GenerateWorkflow => "generate_workflow",
                    TurnKind::ResearchAnswer => "research_answer",
                    TurnKind::Distill => "distill",
                };
                let selected = value.get("turns").and_then(|turns| turns.get(key)).cloned();
                if value.get("turns").is_some() {
                    if let Some(output) = selected {
                        value["nodes"]["agent"] = serde_json::json!([{"output": output}]);
                    }
                    if let Some(object) = value.as_object_mut() {
                        object.remove("turns");
                    }
                    let path = temp.path().join("scenario.json");
                    std::fs::write(
                        &path,
                        serde_json::to_vec(&value).map_err(|e| TurnError(e.to_string()))?,
                    )
                    .map_err(|e| TurnError(e.to_string()))?;
                    Some(path)
                } else {
                    Some(path.clone())
                }
            } else {
                None
            };
            let store = LocalSessionStore::open_db_file(
                &temp.path().join("sessions/runtime-message-log.sqlite"),
            )
            .map_err(|e| TurnError(e.to_string()))?;
            let workflow_id =
                crate::composition::execution::resolve::seed_bundle_into_db(&store, &workflow)
                    .map_err(TurnError)?;
            let build = build::build_with_identity(
                &self.context,
                LocalExecutionConfig {
                    sandbox_policy: None,
                    working_dir: self.working_dir.clone(),
                    store,
                    artifact_root: temp.path().join("artifacts"),
                    scenario,
                    workflow_ref: WorkflowRef::Registered(workflow_id),
                    scope: noko_registry::catalog::WorkflowScope::Auto,
                },
            );
            tokio::pin!(build);
            let (execution, name, _) = tokio::select! {
                value = &mut build => value.map_err(|e| TurnError(e.to_string()))?,
                _ = tokio::time::sleep_until(deadline) => {
                    // Construction has no cancellation hook; wait for it to finish
                    // before dropping resources it may still be using.
                    let _ = build.await;
                    return Err(TurnError("turn timed out".into()));
                }
            };
            let params = WorkflowJsonObject::new(turn.input)
                .ok_or_else(|| TurnError("turn input must be an object".into()))?;
            let input = ExecuteWorkflowInput {
                topic: None,
                workflow_name: name,
                runtime_variables: Some(params),
                instance_identity: None,
                node_patch: Some(node_patch),
                max_steps: None,
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            };
            let cancel = CancellationToken::new();
            let future = execution.launch(
                input,
                LaunchControls {
                    cancel: Some(cancel.clone()),
                    session_started: None,
                },
            );
            tokio::pin!(future);
            let payload = tokio::select! {
                value = &mut future => value.map_err(|e| TurnError(e.message))?,
                _ = tokio::time::sleep_until(deadline) => { cancel.cancel(); let _ = future.await; return Err(TurnError("turn timed out".into())); }
            };
            if payload.exit_code != 0 {
                return Err(TurnError("turn execution failed".into()));
            }
            let id = noko_session::SessionId::new(&payload.session_id)
                .map_err(|e| TurnError(e.to_string()))?;
            let snapshot = execution
                .snapshot(&id)
                .map_err(|e| TurnError(e.to_string()))?
                .ok_or_else(|| TurnError("turn session unavailable".into()))?;
            let value = snapshot
                .executions
                .iter()
                .rev()
                .find_map(|e| e.accepted_output.clone())
                .ok_or_else(|| TurnError("turn output missing".into()))?;
            let output = parse_turn_output(turn.kind, value)?;
            if tokio::time::Instant::now() >= deadline {
                return Err(TurnError("turn timed out".into()));
            }
            Ok(output)
        })
    }
}

/// Parse a structured turn's JSON text or JSON object and validate its contract.
pub fn parse_turn_output(
    kind: TurnKind,
    value: serde_json::Value,
) -> Result<serde_json::Value, TurnError> {
    let value = match value {
        serde_json::Value::String(s) => {
            serde_json::from_str(&s).map_err(|e| TurnError(format!("invalid turn JSON: {e}")))?
        }
        value => value,
    };
    match kind {
        TurnKind::Route => {
            serde_json::from_value::<RouteDecision>(value.clone())
                .map_err(|e| TurnError(e.to_string()))?;
        }
        TurnKind::ResearchAnswer => {
            serde_json::from_value::<ResearchAnswer>(value.clone())
                .map_err(|e| TurnError(e.to_string()))?;
        }
        TurnKind::Distill => {
            serde_json::from_value::<DistillProposals>(value.clone())
                .map_err(|e| TurnError(e.to_string()))?;
        }
        TurnKind::GenerateWorkflow => {
            let bytes = serde_json::to_vec(&value).map_err(|e| TurnError(e.to_string()))?;
            noko_workflow::validate::validate_authored_bytes(&bytes)
                .map_err(|e| TurnError(format!("invalid generated workflow: {e:?}")))?;
        }
    }
    Ok(value)
}

fn bound_agent_patch(
    payloads: &noko_workflow::validate::NodePayloads,
) -> Result<WorkflowJsonObject, TurnError> {
    let id = noko_workflow::model::NodeId::new("agent").map_err(|e| TurnError(e.to_string()))?;
    let payload = payloads
        .get(&id)
        .ok_or_else(|| TurnError("bound turn archetype has no agent node".into()))?;
    let fields = [
        "executionBackend",
        "model",
        "effort",
        "agentSandbox",
        "sandbox",
    ]
    .into_iter()
    .filter_map(|key| {
        payload
            .get(key)
            .map(|value| (key.to_owned(), value.clone()))
    })
    .collect::<serde_json::Map<_, _>>();
    WorkflowJsonObject::new(serde_json::json!({"agent": fields}))
        .ok_or_else(|| TurnError("invalid bound node patch".into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_agent_returns_turn_error() {
        let error = bound_agent_patch(&Default::default()).err().unwrap();
        assert!(error.to_string().contains("no agent node"));
    }
}
