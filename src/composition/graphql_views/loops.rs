use super::{err, required, sessions::snapshots, string};
use noko_graphql::{
    loop_views::{LoopViewAction, LoopViewSource},
    session_views::{SessionViewError, ViewScope},
};
use noko_session::{SessionId, SessionSnapshot, SessionStore};
use serde_json::{Value, json};
use std::{path::PathBuf, sync::Arc};

pub(super) struct Loops {
    pub store: Arc<noko_store_sqlite::SqliteStore>,
    pub cwd: PathBuf,
    #[allow(dead_code)]
    pub app_root: PathBuf,
}
impl Loops {
    fn load(&self, scope: &ViewScope, id: &str) -> Result<SessionSnapshot, String> {
        let id = SessionId::new(id.to_owned()).map_err(|e| e.to_string())?;
        if scope.allow_all_owners {
            self.store.load(&id).map_err(|e| e.to_string())
        } else {
            self.store
                .load_owned_snapshot(&id, &scope.owner)
                .map_err(|e| e.to_string())?
                .map(|(_, snapshot)| snapshot)
                .ok_or_else(|| "session not found".into())
        }
    }
    fn decisions(
        &self,
        snapshot: &SessionSnapshot,
        policy: Option<&noko_loop::Metadata>,
    ) -> Result<Vec<noko_loop::GateResult>, String> {
        let mut gates = Vec::new();
        for execution in &snapshot.executions {
            let Some(receipt) = self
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
            let mut gate = noko_loop::gate::parse_gate(
                output,
                noko_loop::gate::StepOutcome::Completed,
                authored.map_or(&default_policy, |g| &g.accept_when),
            );
            gate.gate_id = receipt.gate_id;
            gate.step_id = execution.step_id.to_string();
            gate.step_execution_id = execution.execution_id.to_string();
            gates.push(gate);
        }
        Ok(gates)
    }
    fn policy(
        &self,
        scope: &ViewScope,
        snapshot: &SessionSnapshot,
    ) -> Result<Option<noko_loop::Metadata>, String> {
        let admission = if scope.allow_all_owners {
            self.store
                .load_snapshot_with_persisted_owner_and_admission(&snapshot.session_id)
                .map_err(|e| e.to_string())?
                .ok_or("session not found")?
                .2
        } else {
            self.store
                .load_owned_snapshot_with_admission(&snapshot.session_id, &scope.owner)
                .map_err(|e| e.to_string())?
                .ok_or("session not found")?
                .admission
        };
        let source = admission
            .as_ref()
            .and_then(|a| a.get("workflowSource"))
            .ok_or("gate policy pending: session has no pinned workflow source")?;
        let field = |name| {
            source
                .get(name)
                .and_then(Value::as_str)
                .map(str::to_owned)
                .ok_or_else(|| format!("missing pinned workflow {name}"))
        };
        let _pin = noko_workflow::model::WorkflowSourcePin {
            origin_id: field("originId")?,
            mutable_registry_digest: field("mutableRegistryDigest")?,
            definition_revision: field("definitionRevision")?,
        };
        let visibility =
            crate::composition::execution::resolve::caller_visibility_for(&self.cwd, None);
        let record = noko_store_sqlite::workflows::lookup_visible_workflow(
            &self.store,
            snapshot.workflow_id.as_str(),
            &visibility,
        )
        .map_err(|e| e.to_string())?
        .ok_or("gate policy pending: session has no pinned workflow source")?;
        let workflow: noko_workflow::model::AuthoredWorkflow =
            serde_json::from_str(&record.definition_json).map_err(|e| e.to_string())?;
        if workflow.id != snapshot.workflow_id {
            return Err("pinned workflow id does not match session".into());
        }
        Ok(workflow.loop_metadata)
    }
    fn list(
        &self,
        scope: &ViewScope,
        input: &Value,
    ) -> Result<Vec<(SessionSnapshot, Vec<noko_loop::GateResult>)>, String> {
        let mut entries = Vec::new();
        for snapshot in snapshots(&self.store, scope)? {
            let policy = match self.policy(scope, &snapshot) {
                Ok(p) => p,
                Err(e) if e == "gate policy pending: session has no pinned workflow source" => {
                    continue;
                }
                Err(e) => return Err(e),
            };
            if policy.as_ref().is_none_or(|p| p.gates.is_empty()) {
                continue;
            }
            let gates = self.decisions(&snapshot, policy.as_ref())?;
            if string(input, "workflow").is_some_and(|v| v != snapshot.workflow_id.as_str())
                || string(input, "status").is_some_and(|v| {
                    serde_json::to_value(snapshot.status)
                        .ok()
                        .and_then(|s| s.as_str().map(str::to_owned))
                        .as_deref()
                        != Some(v)
                })
                || string(input, "gateDecision").is_some_and(|v| {
                    !gates.iter().any(|gate| {
                        serde_json::to_value(gate.decision)
                            .ok()
                            .and_then(|d| d.as_str().map(str::to_owned))
                            .as_deref()
                            == Some(v)
                    })
                })
            {
                continue;
            }
            entries.push((snapshot, gates));
        }
        entries.sort_by_key(|(s, _)| std::cmp::Reverse(s.created_at));
        entries.truncate(input.get("limit").and_then(Value::as_u64).unwrap_or(50) as usize);
        Ok(entries)
    }
    fn view_inner(
        &self,
        scope: &ViewScope,
        action: LoopViewAction,
        input: &Value,
    ) -> Result<Value, String> {
        match action {
            LoopViewAction::Evidence => {
                let snapshot = self.load(scope, required(input, "sessionId")?)?;
                serde_json::to_value(noko_loop::supporting::project_evidence(&snapshot, &[]))
                    .map_err(|e| e.to_string())
            }
            LoopViewAction::Sessions => {
                serde_json::to_value(self.list(scope, input)?).map_err(|e| e.to_string())
            }
            LoopViewAction::WorkflowStats => {
                let entries = self.list(scope, input)?;
                Ok(
                    json!({"sessions": entries.len(), "gates": entries.iter().map(|(_, gates)| gates.len()).sum::<usize>()}),
                )
            }
            LoopViewAction::EvidenceDiff => {
                let baseline = if let Some(id) = string(input, "baselineSessionId") {
                    id.to_owned()
                } else {
                    let entries = self
                        .store
                        .transaction(|tx| noko_store_sqlite::loop_baseline::list(tx))
                        .map_err(|e| e.to_string())?;
                    match entries.as_slice() {
                        [(_, id, _)] => id.clone(),
                        [] => return Err("missing baseline session".into()),
                        _ => {
                            return Err(
                                "multiple workflow baselines exist; specify a baseline session"
                                    .into(),
                            );
                        }
                    }
                };
                let before =
                    serde_json::to_value(self.decisions(&self.load(scope, &baseline)?, None)?)
                        .map_err(|e| e.to_string())?;
                let after = serde_json::to_value(
                    self.decisions(&self.load(scope, required(input, "sessionId")?)?, None)?,
                )
                .map_err(|e| e.to_string())?;
                Ok(Value::Array(
                    noko_loop::supporting::structural_diff(&before, &after)
                        .into_iter()
                        .map(|c| json!({"path":c.path,"before":c.before,"after":c.after}))
                        .collect(),
                ))
            }
        }
    }
}
impl LoopViewSource for Loops {
    fn view(
        &self,
        scope: &ViewScope,
        action: LoopViewAction,
        input: Value,
    ) -> Result<Value, SessionViewError> {
        self.view_inner(scope, action, &input).map_err(|error| {
            if error == "session not found" || error == "record not found" {
                SessionViewError {
                    code: "SESSION_NOT_FOUND".into(),
                    message: "session not found".into(),
                }
            } else {
                err(error)
            }
        })
    }
}
