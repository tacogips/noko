//! Cross-workflow transitions through the CLI composition used by `workflow run`.
//!
//! Agent vendors are replaced by a scripted backend; sessions, claims, the callee
//! journal and recovery are the durable production ones.
use super::{
    input,
    run_smoke::{bundles, isolated},
};
use crate::composition::{
    Composition,
    execution::{
        build::{LocalExecutionConfig, build_with_overrides},
        host_overrides::HostOverrides,
        provider::LocalExecution,
        resolve::WorkflowRef,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::{
    execution::{ExecutionRejection, LaunchControls, ResumeSessionInput},
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use noko_runner::dispatch::{AttemptExecutionContext, MonitoredNodeAdapter};
use noko_session::{
    AdapterError, AdapterFuture, ExecutionStatus, FailureKind, NodeOutcome, NodePayload, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StoreError,
};
use noko_sqlitex::turso::params;
use serde_json::{Value, json};
mod branch_calls;
mod call_free;
mod coverage;
mod durability;
mod kill;
mod native;
mod parity;

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

/// Replies per step; unlisted steps return their own name. A sequence gives one
/// reply per call of its step and takes precedence over a fixed reply.
#[derive(Default)]
struct Script {
    replies: BTreeMap<&'static str, Value>,
    sequences: BTreeMap<&'static str, Vec<Value>>,
    failing: Option<&'static str>,
    /// A step that records its session in the file and then never returns
    /// unless it is cancelled.
    hanging: Option<(&'static str, PathBuf)>,
    /// Earlier calls of the hanging step that still return.
    returns_before_hanging: usize,
    calls: Mutex<Vec<(String, String)>>,
}

impl Script {
    fn steps(&self) -> Vec<String> {
        let calls = self.calls.lock().unwrap();
        calls.iter().map(|(step, _)| step.clone()).collect()
    }
    fn session_of(&self, step: &str) -> SessionId {
        let calls = self.calls.lock().unwrap();
        let (_, session) = calls.iter().find(|(name, _)| name == step).unwrap();
        SessionId::new(session).unwrap()
    }
}

impl MonitoredNodeAdapter for Script {
    fn execute_monitored<'a>(
        &'a self,
        _payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        let step = ctx.step_envelope.step_id.to_string();
        let call = {
            let mut calls = self.calls.lock().unwrap();
            let earlier = calls.iter().filter(|(name, _)| *name == step).count();
            calls.push((step.clone(), ctx.session_envelope.session_id.to_string()));
            earlier
        };
        Box::pin(async move {
            if let Some((_, marker)) = self
                .hanging
                .as_ref()
                .filter(|(name, _)| *name == step && call >= self.returns_before_hanging)
            {
                let staged = marker.with_extension("staged");
                std::fs::write(&staged, ctx.session_envelope.session_id.to_string()).unwrap();
                std::fs::rename(staged, marker).unwrap();
                // As a real adapter, it stops only when it is cancelled.
                ctx.cancel.cancelled().await;
                return Err(AdapterError("synthetic attempt cancelled".into()));
            }
            if self.failing == Some(step.as_str()) {
                return Err(AdapterError("synthetic callee failure".into()));
            }
            let output = match self.sequences.get(step.as_str()) {
                Some(sequence) => sequence
                    .get(call)
                    .cloned()
                    .ok_or_else(|| AdapterError(format!("unscripted call of {step}")))?,
                None => self
                    .replies
                    .get(step.as_str())
                    .cloned()
                    .unwrap_or_else(|| json!({"from": step})),
            };
            Ok(NodeOutcome {
                output: json!({"text": output.to_string()}),
            })
        })
    }
}

struct Host {
    _temp: tempfile::TempDir,
    root: PathBuf,
    ctx: Composition,
}

impl Host {
    fn new() -> Self {
        let source =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/riela-compat/cross-workflow");
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let ctx = isolated(&root, &bundles(&source));
        Self {
            _temp: temp,
            root,
            ctx,
        }
    }

    async fn execution(&self, name: &str, script: &Arc<Script>) -> LocalExecution {
        let overrides = HostOverrides {
            agent_replacement: Some(script.clone()),
            ..Default::default()
        };
        self.execution_with(name, overrides).await
    }

    async fn execution_with(&self, name: &str, overrides: HostOverrides) -> LocalExecution {
        let store = LocalSessionStore::open(&self.ctx).unwrap();
        if let Ok(entries) = std::fs::read_dir(self.ctx.app_root.join("workflows/workflows")) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.join("workflow.json").is_file() {
                    crate::composition::execution::resolve::test_support::register_bundle(
                        &store, &path,
                    );
                }
            }
        }
        let (execution, _, _) = build_with_overrides(
            &self.ctx,
            LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: self.ctx.cwd.clone(),
                store,
                artifact_root: self.ctx.app_root.join("artifacts"),
                scenario: None,
                workflow_ref: WorkflowRef::Registered(name.to_owned()),
                scope: WorkflowScope::Auto,
            },
            &overrides,
        )
        .await
        .unwrap_or_else(|error| panic!("{name}: {error}"));
        execution
    }
}

async fn launch(execution: &LocalExecution, name: &str) -> Result<String, ExecutionRejection> {
    let mut launch = input();
    launch.workflow_name = name.into();
    launch.runtime_variables = WorkflowJsonObject::new(json!({"workflowInput":{}}));
    execution
        .launch(launch, LaunchControls::default())
        .await
        .map(|payload| payload.session_id)
}

fn load(execution: &LocalExecution, id: &SessionId) -> SessionSnapshot {
    execution.store.store.load(id).unwrap()
}

fn sql(execution: &LocalExecution, statement: &str) {
    execution
        .store
        .store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch(statement)
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
}

fn count(execution: &LocalExecution, query: &str) -> i64 {
    execution
        .store
        .store
        .immediate_transaction(|tx| {
            tx.connection()
                .query_row(query, [], |row| row.get(0))
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap()
}

fn only_session(execution: &LocalExecution, workflow: &str) -> SessionId {
    let id: String = execution
        .store
        .store
        .immediate_transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT session_id FROM workflow_execution_owners WHERE workflow_name=?1",
                    params![workflow],
                    |row| row.get(0),
                )
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    SessionId::new(id).unwrap()
}

fn addressed_to(snapshot: &SessionSnapshot, step: &str) -> bool {
    snapshot
        .messages
        .iter()
        .any(|message| message.to_step_id.as_str() == step)
}

/// The delivery a resume step received from its callee.
fn delivery(snapshot: &SessionSnapshot, step: &str) -> Value {
    let mut messages = snapshot
        .messages
        .iter()
        .filter(|message| message.to_step_id.as_str() == step);
    let message = messages.next().expect("callee delivery");
    assert!(
        messages.next().is_none(),
        "the callee result is delivered once"
    );
    message.payload.clone()
}

#[tokio::test]
async fn callee_output_resumes_the_caller_through_a_linked_session() {
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [
            ("start", json!({"topic": "synthetic"})),
            ("finish", json!({"answer": 42})),
        ]
        .into(),
        ..Default::default()
    });
    let execution = host.execution("xwf-caller", &script).await;
    let id = SessionId::new(launch(&execution, "xwf-caller").await.unwrap()).unwrap();
    assert_eq!(script.steps(), ["start", "work", "finish", "after"]);
    let caller = load(&execution, &id);
    assert_eq!(caller.status, SessionStatus::Completed);
    let callee_id = script.session_of("work");
    let callee = load(&execution, &callee_id);
    assert_eq!(callee.workflow_id.as_str(), "xwf-callee");
    assert_eq!(callee.parent_session_id.as_ref(), Some(&id));
    assert_eq!(callee.root_session_id, id);
    assert_eq!(callee.variables, json!({"topic": "synthetic"}));
    assert_eq!(
        delivery(&caller, "after"),
        json!({"answer": 42, "_rielaCrossWorkflow": {
            "workflowId": "xwf-callee", "sessionId": callee_id, "status": "completed"
        }})
    );
}

#[tokio::test]
async fn nested_calls_map_each_output_to_its_own_caller() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-outer", &script).await;
    let id = SessionId::new(launch(&execution, "xwf-outer").await.unwrap()).unwrap();
    assert_eq!(
        script.steps(),
        ["open", "start", "work", "finish", "after", "done"]
    );
    let outer = load(&execution, &id);
    assert_eq!(outer.status, SessionStatus::Completed);
    let middle_id = script.session_of("start");
    let inner = load(&execution, &script.session_of("work"));
    assert_eq!(inner.parent_session_id.as_ref(), Some(&middle_id));
    assert_eq!(inner.root_session_id, id);
    let received = delivery(&outer, "done");
    assert_eq!(received["from"], "after");
    assert_eq!(received["_rielaCrossWorkflow"]["workflowId"], "xwf-caller");
}

#[tokio::test]
async fn callee_failure_fails_the_caller_without_resuming_it() {
    let host = Host::new();
    let script = Arc::new(Script {
        failing: Some("finish"),
        ..Default::default()
    });
    let execution = host.execution("xwf-caller", &script).await;
    let id = SessionId::new(launch(&execution, "xwf-caller").await.unwrap()).unwrap();
    assert_eq!(script.steps(), ["start", "work", "finish"]);
    let caller = load(&execution, &id);
    assert_eq!(caller.status, SessionStatus::Failed);
    assert_eq!(caller.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    // As in Riela, the accepted caller output stays completed.
    assert_eq!(caller.executions[0].status, ExecutionStatus::Completed);
    assert_eq!(caller.executions[0].failure_kind, None);
    let reason = caller.executions[0].failure_reason.as_deref().unwrap();
    let callee = script.session_of("work");
    assert!(
        reason.contains("cross-workflow dispatch to 'xwf-callee' failed")
            && reason.contains(callee.as_str())
            && reason.contains("synthetic callee failure"),
        "{reason}"
    );
    assert_eq!(load(&execution, &callee).status, SessionStatus::Failed);
    assert!(
        !addressed_to(&caller, "after"),
        "a failed callee delivers nothing"
    );
}

#[tokio::test]
async fn cycles_run_until_riela_depth_limit() {
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [("spin", json!({"when": {"again": true}, "payload": {}}))].into(),
        ..Default::default()
    });
    let execution = host.execution("xwf-recur", &script).await;
    let id = SessionId::new(launch(&execution, "xwf-recur").await.unwrap()).unwrap();
    // The root plus eight callees; the ninth call is refused.
    assert_eq!(script.steps(), vec!["spin"; 9]);
    let root = load(&execution, &id);
    assert_eq!(root.status, SessionStatus::Failed);
    let reason = root.executions[0].failure_reason.as_deref().unwrap();
    assert!(
        reason.contains("cross-workflow dispatch depth exceeded 8"),
        "{reason}"
    );
}

#[tokio::test]
async fn a_cycle_that_exits_completes_every_level() {
    let host = Host::new();
    let again = |again: bool| json!({"when": {"again": again}, "payload": {}});
    let script = Arc::new(Script {
        sequences: [("spin", vec![again(true), again(false)])].into(),
        ..Default::default()
    });
    let execution = host.execution("xwf-recur", &script).await;
    let id = SessionId::new(launch(&execution, "xwf-recur").await.unwrap()).unwrap();
    assert_eq!(script.steps(), ["spin", "spin", "settle", "settle"]);
    let child_id = SessionId::new(script.calls.lock().unwrap()[1].1.clone()).unwrap();
    assert_ne!(child_id, id);
    let root = load(&execution, &id);
    let child = load(&execution, &child_id);
    assert_eq!(child.parent_session_id.as_ref(), Some(&id));
    assert_eq!(child.root_session_id, id);
    assert_eq!(child.status, SessionStatus::Completed);
    assert_eq!(root.status, SessionStatus::Completed);
    assert_eq!(
        delivery(&root, "settle")["_rielaCrossWorkflow"],
        json!({"workflowId": "xwf-recur", "sessionId": child_id, "status": "completed"})
    );
}

#[tokio::test]
async fn unresolvable_targets_are_rejected_before_any_session() {
    let host = Host::new();
    for name in ["xwf-missing", "xwf-bad-entry"] {
        let script = Arc::new(Script::default());
        let execution = host.execution(name, &script).await;
        assert!(launch(&execution, name).await.is_err(), "{name}");
        assert!(script.steps().is_empty(), "{name}");
        for table in ["workflow_execution_owners", "workflow_runtime_snapshots"] {
            let rows = count(&execution, &format!("SELECT COUNT(*) FROM {table}"));
            assert_eq!(rows, 0, "{name}: {table}");
        }
    }
}

/// Launch a run that a store trigger stops, and return the unfinished root.
async fn crash_run(
    host: &Host,
    script: &Arc<Script>,
    name: &str,
    crash: &str,
    before: &[&str],
) -> SessionId {
    let execution = host.execution(name, script).await;
    sql(
        &execution,
        &format!(
            "CREATE TRIGGER synthetic_crash {crash} BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;"
        ),
    );
    assert!(launch(&execution, name).await.is_err());
    assert_eq!(script.steps(), before);
    let id = only_session(&execution, name);
    assert_eq!(load(&execution, &id).status, SessionStatus::Running);
    sql(&execution, "DROP TRIGGER synthetic_crash;");
    id
}

fn resume_input(name: &str, id: &SessionId) -> ResumeSessionInput {
    ResumeSessionInput {
        workflow_id: name.into(),
        session_id: id.to_string(),
        manager_session_id: None,
    }
}

/// Stop the run with a store failure, then resume it in a fresh composition.
async fn crash_and_resume(name: &str, crash: &str, before: &[&str], after: &[&str]) {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(&host, &script, name, crash, before).await;

    let execution = host.execution(name, &script).await;
    let resumed = execution
        .resume(resume_input(name, &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    // No completed callee or caller step ran twice.
    assert_eq!(script.steps(), [before, after].concat());
    let root = load(&execution, &id);
    assert_eq!(root.status, SessionStatus::Completed);
}

/// No session is left running, whatever its depth.
fn assert_every_session_settled(execution: &LocalExecution) {
    let ids: Vec<String> = execution
        .store
        .store
        .immediate_transaction(|tx| {
            let mut statement = tx
                .connection()
                .prepare("SELECT session_id FROM workflow_runtime_snapshots")
                .map_err(|error| StoreError::Backend(error.to_string()))?;
            statement
                .query_map([], |row| row.get(0))
                .and_then(Iterator::collect)
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    for id in ids {
        let snapshot = load(execution, &SessionId::new(id).unwrap());
        assert!(snapshot.status.is_terminal(), "{snapshot:?}");
        assert!(
            snapshot
                .executions
                .iter()
                .all(|e| e.status != ExecutionStatus::Running),
            "{snapshot:?}"
        );
    }
}

/// As Riela, a resume that finds a running callee runs nothing again: it fails
/// the caller and settles the callee sessions.
async fn resume_refused(execution: &LocalExecution, name: &str, id: &SessionId) {
    let resumed = execution
        .resume(resume_input(name, id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("failed"));
    let root = load(execution, id);
    assert_eq!(root.status, SessionStatus::Failed);
    assert_eq!(root.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    assert_every_session_settled(execution);
}

async fn crash_and_refuse(name: &str, crash: &str, before: &[&str]) {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(&host, &script, name, crash, before).await;
    let execution = host.execution(name, &script).await;
    resume_refused(&execution, name, &id).await;
    assert_eq!(script.steps(), before);
}

/// The journal refuses to mark a call delivered: the callee is complete and the
/// caller has not advanced.
const BEFORE_DELIVERY: &str = "BEFORE UPDATE ON workflow_nested_invocations \
     WHEN lower(NEW.entry_json) LIKE '%\"delivered\"%'";

/// The second attempt of a callee session cannot be admitted.
const BETWEEN_CALLEE_STEPS: &str = "BEFORE INSERT ON workflow_attempt_proofs \
     WHEN NEW.session_id LIKE 'fanout-%' \
     AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=NEW.session_id)";

#[tokio::test]
async fn resume_delivers_a_completed_callee_without_running_it_again() {
    crash_and_resume(
        "xwf-caller",
        BEFORE_DELIVERY,
        &["start", "work", "finish"],
        &["after"],
    )
    .await;
}

#[tokio::test]
async fn resume_refuses_a_partly_run_callee() {
    crash_and_refuse("xwf-caller", BETWEEN_CALLEE_STEPS, &["start", "work"]).await;
}

#[tokio::test]
async fn resume_refuses_a_partly_run_nested_callee() {
    // The first callee session to need a second attempt is the innermost one.
    crash_and_refuse(
        "xwf-outer",
        BETWEEN_CALLEE_STEPS,
        &["open", "start", "work"],
    )
    .await;
}

/// A callee that has not entered its first node can still be run.
#[tokio::test]
async fn resume_runs_a_callee_that_had_not_started() {
    crash_and_resume(
        "xwf-caller",
        "BEFORE INSERT ON workflow_attempt_proofs WHEN NEW.session_id LIKE 'fanout-%'",
        &["start"],
        &["work", "finish", "after"],
    )
    .await;
}

#[tokio::test]
async fn resume_rejects_a_changed_callee_definition() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let before = ["start", "work"];
    let id = crash_run(&host, &script, "xwf-caller", BETWEEN_CALLEE_STEPS, &before).await;
    let node = host
        .ctx
        .app_root
        .join("workflows/workflows/xwf-callee/nodes/node-finish.json");
    let authored = std::fs::read_to_string(&node).unwrap();
    let changed = authored.replace("Synthetic {{", "Changed {{");
    assert_ne!(changed, authored);
    std::fs::write(&node, changed).unwrap();

    let execution = host.execution("xwf-caller", &script).await;
    let rejection = execution
        .resume(resume_input("xwf-caller", &id), LaunchControls::default())
        .await
        .err()
        .expect("a drifted callee must not resume");
    assert_eq!(rejection.code, "EXTERNAL_CALLEE_DRIFT");
    assert_eq!(script.steps(), before);
    assert_eq!(
        count(
            &execution,
            "SELECT COUNT(*) FROM workflow_nested_invocations \
             WHERE entry_json LIKE '%external_callee_drift%'"
        ),
        1
    );
    let caller = load(&execution, &id);
    assert_ne!(caller.status, SessionStatus::Completed);
    assert!(!addressed_to(&caller, "after"));
}
