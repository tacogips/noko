use crate::composition::Composition;
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

use noko_session::SessionId;
use noko_specialist::{
    dispatch::{self, DispatchState, LaunchPhase},
    status_reply::{self, TaskStatus},
    store::{SpecialistError, SqliteSpecialistStore, TaskState},
};
use serde::Deserialize;

pub(super) fn task_by_id(
    tx: &noko_store_sqlite::Tx<'_>,
    id: &str,
) -> Result<TaskStatus, SpecialistError> {
    let mut stmt = tx
        .connection()
        .prepare("SELECT task_id,state,owner,version FROM specialist_tasks WHERE task_id=?1")?;
    let mut rows = stmt.query([id])?;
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
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>>;
}
pub(super) struct EnvironmentRunner<'a> {
    pub ctx: &'a Composition,
    pub root: PathBuf,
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
            let store = crate::composition::session_store::LocalSessionStore::open(
                Some(&self.root),
                self.ctx,
            )
            .map_err(|e| e.to_string())?;
            let config = crate::composition::execution::build::LocalExecutionConfig {
                working_dir: cwd.to_path_buf(),
                store,
                artifact_root: self.ctx.app_root.join("artifacts"),
                #[cfg(not(test))]
                scenario: None,
                #[cfg(test)]
                scenario: self.scenario.clone(),
                workflow_ref: crate::composition::execution::resolve::classify(workflow, None, cwd),
                scope: noko_registry::catalog::WorkflowScope::Auto,
            };
            let (execution, workflow_name, _) =
                crate::composition::execution::build::build_with_identity(self.ctx, config)
                    .await
                    .map_err(|e| e.to_string())?;
            let input = noko_graphql::execution::ExecuteWorkflowInput {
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
                        controls: Default::default(),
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
) -> Result<serde_json::Value, String> {
    runner.preflight(cwd)?;
    run_dispatch(store, id, cwd, runner).await
}

async fn run_dispatch(
    store: &SqliteSpecialistStore<'_>,
    id: &str,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
) -> Result<serde_json::Value, String> {
    let child_id = format!("specialist-{}", status_reply::deterministic_id(&[id]));
    let new_session = SessionId::new(&child_id).map_err(|e| e.to_string())?;
    let now = chrono::Utc::now();
    let (task_id, child_session, version, payload) = store.immediate(|tx| {
        let existing: Option<(String, String, i64, String)> = {
            let mut stmt = tx.connection().prepare("SELECT task_id,state,launch_phase,child_session_id FROM specialist_dispatches WHERE dispatch_id=?1")?;
            let mut rows = stmt.query([id])?;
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
            let exists: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM specialist_dispatches WHERE dispatch_id=?1)", [id], |r| r.get(0))?;
            if !exists { dispatch::reserve_dispatch_id_tx(tx, id, &task_id, &new_session)?; }
        }
        if task.owner.as_deref().is_some_and(|owner| owner != "specialist-runner") { return Err(SpecialistError::Conflict("task owned by another worker".into())); }
        let payload: String = tx.connection().query_row("SELECT payload FROM specialist_continuations WHERE task_id=?1 ORDER BY id LIMIT 1", [&task_id], |r| r.get(0))?;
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
    let result = runner.run(&payload, child_session, cwd).await;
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

#[derive(Deserialize)]
struct Scenario {
    #[serde(default = "default_provider")]
    provider: String,
    events: Vec<Event>,
}
fn default_provider() -> String {
    "mock".into()
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    id: String,
    task_id: String,
    #[serde(default = "default_provider")]
    principal: String,
    #[serde(default)]
    payload: serde_json::Value,
    cursor: String,
}

pub(super) async fn serve(
    store: &SqliteSpecialistStore<'_>,
    opts: &BTreeMap<String, String>,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
) -> Result<serde_json::Value, String> {
    let path = opts.get("mock-scenario").ok_or(
        "serve requires a mock scenario; live specialist transport/runner service is not available",
    )?;
    if !opts.contains_key("once") {
        return Err("mock transport requires --once".into());
    }
    for key in opts.keys() {
        if ![
            "mock-scenario",
            "once",
            "cursor",
            "limit",
            "working-dir",
            "state-root",
        ]
        .contains(&key.as_str())
        {
            return Err(format!("--{key} unsupported in mock transport"));
        }
    }
    runner.preflight(cwd)?;
    let scenario_path = cwd.join(path).canonicalize().map_err(|e| e.to_string())?;
    let scenario: Scenario =
        serde_json::from_slice(&std::fs::read(&scenario_path).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;
    let path_key = scenario_path.to_str().ok_or("scenario path is not UTF-8")?;
    let cursor_key = status_reply::deterministic_id(&[&scenario.provider, path_key]);
    let mut cursor = match opts.get("cursor") {
        Some(value) => Some(value.clone()),
        None => store
            .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, &cursor_key)?))
            .map_err(|e| e.to_string())?,
    };
    let limit = opts
        .get("limit")
        .map(|value| {
            value
                .parse::<usize>()
                .map_err(|_| "invalid --limit".to_string())
        })
        .transpose()?
        .unwrap_or(usize::MAX);
    if let Some(value) = &cursor
        && !scenario.events.iter().any(|event| &event.cursor == value)
    {
        return Err("cursor not found in mock scenario".into());
    }
    let mut past_cursor = cursor.is_none();
    let mut ingested = 0;
    let mut processed = 0;
    for event in &scenario.events {
        if !past_cursor {
            if cursor.as_deref() == Some(event.cursor.as_str()) {
                past_cursor = true;
            }
            continue;
        }
        if processed >= limit {
            break;
        }
        let payload = serde_json::to_string(&event.payload).map_err(|e| e.to_string())?;
        let created = store
            .immediate(|tx| {
                let created = store.ingest_request_tx(
                    tx,
                    &event.task_id,
                    &event.principal,
                    payload.as_bytes(),
                    chrono::Utc::now(),
                )?;
                status_reply::enqueue_continuation_tx(tx, &event.id, &event.task_id, &payload)?;
                status_reply::set_cursor_tx(tx, &cursor_key, &event.cursor)?;
                Ok(created)
            })
            .map_err(|e| e.to_string())?;
        ingested += usize::from(created);
        processed += 1;
        cursor = Some(event.cursor.clone());
    }
    // Only events at or before the durable cursor belong to this poll's scope.
    let mut dispatched = 0;
    let mut delivered = 0;
    for event in &scenario.events {
        if dispatched >= limit {
            break;
        }
        let eligible = store.immediate(|tx| {
            let mut stmt = tx.connection().prepare("SELECT t.state, COALESCE(d.dispatch_id,t.task_id), COALESCE(d.state,'prepared') FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id=?1 AND t.principal=?2 AND c.id=?3")?;
            let mut rows = stmt.query([&event.task_id, &event.principal, &event.id])?;
            Ok(match rows.next()? { Some(row) => Some((row.get::<_,String>(0)?, row.get::<_,String>(1)?, row.get::<_,String>(2)?)), None => None })
        }).map_err(|e| e.to_string())?;
        if let Some((state, dispatch_id, dispatch_state)) = eligible {
            if state == "queued" && dispatch_state == "prepared" {
                run_dispatch(store, &dispatch_id, cwd, runner).await?;
                dispatched += 1;
            }
            while let Some(head) = store
                .select_outbox_head(&event.task_id, &event.principal, chrono::Utc::now())
                .map_err(|e| e.to_string())?
            {
                let now = chrono::Utc::now();
                let generation = store
                    .begin_delivery(&head, now, now + chrono::Duration::minutes(1))
                    .map_err(|e| e.to_string())?
                    .ok_or("delivery fence rejected")?;
                store
                    .complete_delivery(head.seq, generation)
                    .map_err(|e| e.to_string())?;
                delivered += 1;
            }
        }
        if cursor.as_deref() == Some(event.cursor.as_str()) {
            break;
        }
    }
    Ok(
        serde_json::json!({"ingested": ingested, "dispatched": dispatched, "delivered": delivered, "cursor": cursor}),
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
        tx.connection()
            .execute("DELETE FROM specialist_outbox WHERE task_id=?1", [&id])?;
        tx.connection()
            .execute("DELETE FROM specialist_tasks WHERE task_id=?1", [&id])?;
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
        let workflow = root.join("fixture");
        std::fs::create_dir_all(&workflow).unwrap();
        std::fs::write(
            workflow.join("workflow.json"),
            r#"{"id":"fixture","nodes":[{"id":"start","kind":"agent"}]}"#,
        )
        .unwrap();
        let scenario = root.join("scenario.json");
        std::fs::write(
            &scenario,
            r#"{"mode":"strict","nodes":{"start":[{"output":{}}]}}"#,
        )
        .unwrap();
        let ctx = Composition {
            env: Default::default(),
            home: root.clone(),
            cwd: root.clone(),
            app_root: root.join("app"),
            executable: root.join("noko"),
        };
        let runner = EnvironmentRunner {
            ctx: &ctx,
            root: root.join("state"),
            scenario: Some(scenario),
        };
        let session = SessionId::new("specialist-test-child").unwrap();
        runner
            .run(
                &serde_json::json!({"workflow":"fixture","variables":{"sample":1}}).to_string(),
                session.clone(),
                &root,
            )
            .await
            .unwrap();
        let store =
            crate::composition::session_store::LocalSessionStore::open(Some(&runner.root), &ctx)
                .unwrap();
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
