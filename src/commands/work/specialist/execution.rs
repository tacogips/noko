use crate::composition::Composition;
use noko_sqlitex::turso::params;
#[cfg(test)]
use std::path::PathBuf;
use std::{future::Future, path::Path, pin::Pin};

use noko_session::SessionId;
use noko_specialist::{
    dispatch::{self, DispatchState, LaunchPhase},
    status_reply::{self, TaskStatus},
    store::{SpecialistError, SqliteSpecialistStore, TaskState},
};

pub(super) fn task_by_id(
    tx: &noko_store_sqlite::Tx<'_>,
    id: &str,
) -> Result<TaskStatus, SpecialistError> {
    let mut stmt = tx
        .connection()
        .prepare("SELECT task_id,state,owner,version FROM specialist_tasks WHERE task_id=?1")?;
    let mut rows = stmt.query(params![id])?;
    let row = rows.next()?.ok_or(SpecialistError::NotFound)?;
    Ok(TaskStatus {
        task_id: row.get(0)?,
        state: row.get(1)?,
        owner: row.get(2)?,
        version: row.get(3)?,
    })
}

// Both entry points use the same runner; only the explicit test gate enables the synthetic runner.
pub(crate) trait SpecialistRunner: Sync {
    fn preflight(&self, cwd: &Path) -> Result<(), String>;
    fn run<'a>(
        &'a self,
        payload: &'a str,
        session: SessionId,
        cwd: &'a Path,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>>;
}
pub(super) struct EnvironmentRunner<'a> {
    pub ctx: &'a Composition,
    #[cfg(test)]
    pub scenario: Option<PathBuf>,
}
impl EnvironmentRunner<'_> {
    fn synthetic(&self) -> bool {
        self.ctx
            .env
            .get("NOKO_SPECIALIST_TEST_RUNNER")
            .is_some_and(|v| v == "1")
    }
}
impl SpecialistRunner for EnvironmentRunner<'_> {
    fn preflight(&self, cwd: &Path) -> Result<(), String> {
        if !cwd.is_dir() {
            return Err("working directory does not exist".into());
        }
        if self.synthetic() {
            eprintln!("warning: using synthetic test-only specialist runner");
        }
        Ok(())
    }
    fn run<'a>(
        &'a self,
        payload: &'a str,
        session: SessionId,
        cwd: &'a Path,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>> {
        Box::pin(async move {
            if self.synthetic() {
                return Ok(());
            }
            let request: serde_json::Value =
                serde_json::from_str(payload).map_err(|e| e.to_string())?;
            let workflow = request
                .get("workflow")
                .and_then(|v| v.as_str())
                .ok_or("specialist request requires workflow")?;
            let variables = request
                .get("variables")
                .cloned()
                .unwrap_or_else(|| serde_json::json!({}));
            let variables = noko_graphql::registry::WorkflowJsonObject::new(variables)
                .ok_or("variables must be an object")?;
            let runtime_cfg = self.ctx.runtime_config().map_err(|e| e.to_string())?;
            let store = crate::composition::session_store::LocalSessionStore::open(self.ctx)
                .map_err(|e| e.to_string())?;
            let cwd_ctx = Composition {
                cwd: cwd.to_path_buf(),
                ..self.ctx.clone()
            };
            let snapshot = crate::composition::execution::resolve::resolve_db_workflow(
                &cwd_ctx, &store, workflow, None, false,
            )
            .map_err(|e| e.to_string())?;
            let config = crate::composition::execution::build::LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: cwd.to_path_buf(),
                store,
                artifact_root: runtime_cfg.paths.artifact_root.clone(),
                #[cfg(not(test))]
                scenario: None,
                #[cfg(test)]
                scenario: self.scenario.clone(),
                workflow_ref: crate::composition::execution::resolve::WorkflowRef::Registered(
                    snapshot.record.id,
                ),
                scope: noko_registry::catalog::WorkflowScope::Auto,
            };
            let (execution, workflow_name, _) =
                crate::composition::execution::build::build_with_identity(self.ctx, config)
                    .await
                    .map_err(|e| e.to_string())?;
            let input = noko_graphql::execution::ExecuteWorkflowInput {
                topic: None,
                workflow_name,
                runtime_variables: Some(variables),
                instance_identity: None,
                node_patch: None,
                max_steps: None,
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            };
            let result = execution
                .run_reserved(
                    session,
                    crate::composition::execution::request::LocalLaunch {
                        input,
                        controls: noko_graphql::execution::LaunchControls {
                            cancel: Some(cancel),
                            ..Default::default()
                        },
                        run: Default::default(),
                        host: Default::default(),
                    },
                )
                .await
                .map_err(|e| format!("{}: {}", e.code, e.message))?;
            if result.exit_code != 0 || result.status != "completed" {
                return Err(format!(
                    "specialist workflow ended with status {} (exit {})",
                    result.status, result.exit_code
                ));
            }
            Ok(())
        })
    }
}

pub(super) async fn execute(
    store: &SqliteSpecialistStore<'_>,
    id: &str,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, String> {
    runner.preflight(cwd)?;
    run_dispatch(store, id, cwd, runner, cancel).await
}

pub(super) async fn run_dispatch(
    store: &SqliteSpecialistStore<'_>,
    id: &str,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, String> {
    let child_id = format!("specialist-{}", status_reply::deterministic_id(&[id]));
    let new_session = SessionId::new(&child_id).map_err(|e| e.to_string())?;
    let now = chrono::Utc::now();
    let (task_id, child_session, version, payload) = store.immediate(|tx| {
        let existing: Option<(String, String, i64, String)> = {
            let mut stmt = tx.connection().prepare("SELECT task_id,state,launch_phase,child_session_id FROM specialist_dispatches WHERE dispatch_id=?1")?;
            let mut rows = stmt.query(params![id])?;
            match rows.next()? { Some(r) => Some((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)), None => None }
        };
        let (task_id, phase, session) = match existing {
            Some((task, state, phase, session)) => {
                if state != "prepared" { return Err(SpecialistError::Conflict(format!("dispatch requires recovery: {state}"))); }
                (task, phase, SessionId::new(&session).map_err(|e| SpecialistError::Store(e.to_string()))?)
            }
            None => (id.to_string(), 0, new_session.clone()),
        };
        let task = task_by_id(tx, &task_id)?;
        if task.state != "queued" { return Err(SpecialistError::Conflict(format!("task is not dispatchable: {}", task.state))); }
        if phase == 0 && session == new_session {
            let exists: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM specialist_dispatches WHERE dispatch_id=?1)", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            if !exists { dispatch::reserve_dispatch_id_tx(tx, id, &task_id, &new_session)?; }
        }
        if task.owner.as_deref().is_some_and(|owner| owner != "specialist-runner") { return Err(SpecialistError::Conflict("task owned by another worker".into())); }
        let payload: String = tx.connection().query_row("SELECT payload FROM specialist_continuations WHERE task_id=?1 ORDER BY id LIMIT 1", params![&task_id], |r| r.get(0))?;
        let mut version = task.version;
        if task.owner.is_none() {
            store.claim_tx(tx, &task_id, version, "specialist-runner", i64::MAX, now)?;
            version += 1;
        }
        store.transition_tx(tx, &task_id, version, TaskState::Queued, TaskState::Running, now)?;
        version += 1;
        for (rank, next) in [(1, LaunchPhase::LaunchAuthorized), (2, LaunchPhase::MonitorBound), (3, LaunchPhase::NodeStarted)] {
            if rank > phase { dispatch::advance_launch_phase_tx(tx, id, next)?; }
        }
        Ok((task_id, session, version, payload))
    }).map_err(|e| e.to_string())?;
    let result = runner.run(&payload, child_session, cwd, cancel).await;
    store
        .immediate(|tx| {
            let (dispatch_state, task_state) = if result.is_ok() {
                (DispatchState::Completed, TaskState::Completed)
            } else {
                (DispatchState::RecoveryRequired, TaskState::Failed)
            };
            store.transition_tx(
                tx,
                &task_id,
                version,
                TaskState::Running,
                task_state,
                chrono::Utc::now(),
            )?;
            dispatch::finish_dispatch_tx(tx, id, dispatch_state)?;
            Ok(())
        })
        .map_err(|e| e.to_string())?;
    result?;
    Ok(
        serde_json::json!({"dispatchId": id, "taskId": task_id, "state": "completed", "workingDir": cwd}),
    )
}

pub(super) fn smoke(store: &SqliteSpecialistStore<'_>) -> Result<serde_json::Value, String> {
    // Remove synthetic rows after checking the readback in the same transaction.
    let result = store.immediate(|tx| {
        let id = format!(
            "smoke-{}",
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default()
        );
        let now = chrono::Utc::now();
        store.ingest_request_tx(tx, &id, "smoke", b"synthetic", now)?;
        store.claim_tx(tx, &id, 0, "smoke", 1, now)?;
        store.transition_tx(tx, &id, 1, TaskState::Queued, TaskState::Running, now)?;
        let task = task_by_id(tx, &id)?;
        if task.state != "running" || task.version != 2 {
            return Err(SpecialistError::InvalidTransition);
        }
        tx.connection().execute(
            "DELETE FROM specialist_outbox WHERE task_id=?1",
            params![&id],
        )?;
        tx.connection().execute(
            "DELETE FROM specialist_tasks WHERE task_id=?1",
            params![&id],
        )?;
        Ok(())
    });
    result.map_err(|e| e.to_string())?;
    Ok(serde_json::json!({"store": "ok", "state": "running", "version": 2}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn production_runner_executes_reserved_child_with_mock_backend() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let workflow = root.join(".noko/workflows/fixture");
        std::fs::create_dir_all(&workflow).unwrap();
        let def_json = r#"{"id":"fixture","nodes":[{"id":"start","kind":"agent"}],"steps":[{"id":"s1","nodeId":"start"}]}"#;
        std::fs::write(workflow.join("workflow.json"), def_json).unwrap();
        let scenario = root.join("scenario.json");
        std::fs::write(
            &scenario,
            r#"{"mode":"strict","nodes":{"start":[{"output":{}}]}}"#,
        )
        .unwrap();
        let ctx = Composition::from_parts(
            Default::default(),
            Default::default(),
            root.clone(),
            root.clone(),
            root.join("app"),
            root.join("noko"),
        );
        {
            let store = crate::composition::session_store::LocalSessionStore::open(&ctx).unwrap();
            let catalog = noko_workflow::validate::PluginCatalog::default();
            let validation_ctx = noko_workflow::validate::ValidationContext {
                catalog: &catalog,
                actions: &[],
            };
            let admitted =
                noko_store_sqlite::workflows::admit_workflow(def_json, "{}", &[], &validation_ctx)
                    .unwrap();
            noko_store_sqlite::workflows::register_user_workflow(&store.store, &admitted, true)
                .unwrap();
        }
        let runner = EnvironmentRunner {
            ctx: &ctx,
            scenario: Some(scenario),
        };
        let session = SessionId::new("specialist-test-child").unwrap();
        runner
            .run(
                &serde_json::json!({"workflow":"fixture","variables":{"sample":1}}).to_string(),
                session.clone(),
                &root,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .unwrap();
        let store = crate::composition::session_store::LocalSessionStore::open(&ctx).unwrap();
        let (_, snapshot) = store
            .store
            .try_load_owned_snapshot(
                &session,
                &crate::composition::session_store::local_session_owner_id(),
            )
            .unwrap()
            .unwrap();
        assert_eq!(snapshot.status, noko_session::SessionStatus::Completed);
        assert_eq!(snapshot.variables["sample"], 1);
    }
}
