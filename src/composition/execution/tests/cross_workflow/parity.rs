//! Riela parity for reruns, whole-graph admission and callee settlement.
use super::*;
use noko_graphql::execution::{
    RerunSessionInput, RerunSessionOptionsInput, SessionMutationPayload,
};
use noko_sqlitex::turso::params;

async fn rerun(
    execution: &LocalExecution,
    name: &str,
    source: &SessionId,
    step: &str,
    preserve_history: bool,
) -> Result<SessionMutationPayload, ExecutionRejection> {
    execution
        .rerun_with_options(
            RerunSessionInput {
                workflow_id: name.into(),
                session_id: source.to_string(),
                step_id: step.into(),
                manager_session_id: None,
            },
            RerunSessionOptionsInput {
                preserve_history: Some(preserve_history),
                max_steps: None,
            },
        )
        .await
}

/// The root session that is not `source`.
fn other_root(execution: &LocalExecution, source: &SessionId) -> SessionId {
    let id: String = execution
        .store
        .store
        .immediate_transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT session_id FROM workflow_runtime_snapshots \
                     WHERE session_id NOT LIKE 'fanout-%' AND session_id<>?1",
                    params![source.as_str()],
                    |row| row.get(0),
                )
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    SessionId::new(id).unwrap()
}

#[tokio::test]
async fn resume_continues_a_crashed_preserve_history_rerun() {
    let host = Host::new();
    let failing = Arc::new(Script {
        failing: Some("after"),
        ..Default::default()
    });
    let execution = host.execution("xwf-caller", &failing).await;
    assert!(launch(&execution, "xwf-caller").await.is_err());
    let source = only_session(&execution, "xwf-caller");

    // The destination holds the imported call but cannot admit its first attempt.
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    sql(
        &execution,
        "CREATE TRIGGER synthetic_crash BEFORE INSERT ON workflow_attempt_proofs \
         WHEN NEW.session_id NOT LIKE 'fanout-%' \
         BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;",
    );
    assert!(
        rerun(&execution, "xwf-caller", &source, "after", true)
            .await
            .is_err()
    );
    sql(&execution, "DROP TRIGGER synthetic_crash;");
    assert!(script.steps().is_empty());
    let id = other_root(&execution, &source);
    let crashed = load(&execution, &id);
    assert_eq!(crashed.status, SessionStatus::Running);
    assert!(crashed.executions[0].imported_from().is_some());

    let execution = host.execution("xwf-caller", &script).await;
    let resumed = execution
        .resume(resume_input("xwf-caller", &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    assert_eq!(script.steps(), ["after"]);
}

fn items() -> Value {
    json!({"items": [1, 2]})
}

fn splitting(failing: Option<&'static str>) -> Arc<Script> {
    Arc::new(Script {
        replies: [("split", items())].into(),
        failing,
        ..Default::default()
    })
}

fn succeeded(
    result: Result<SessionMutationPayload, ExecutionRejection>,
) -> (SessionId, SessionMutationPayload) {
    let payload =
        result.unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(payload.status.as_deref(), Some("completed"));
    let id = SessionId::new(payload.session_id.as_deref().unwrap()).unwrap();
    (id, payload)
}

/// A rerun of the fanout source runs a new wave; a rerun of the join reuses the
/// joined result.
async fn rerun_fanout(name: &str, wave: &[&str]) {
    let host = Host::new();
    let script = splitting(None);
    let execution = host.execution(name, &script).await;
    let source = SessionId::new(
        launch(&execution, name)
            .await
            .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message)),
    )
    .unwrap();
    let first: Vec<&str> = [&["split"], wave, &["merge"]].concat();
    assert_eq!(script.steps(), first);

    let (id, _) = succeeded(rerun(&execution, name, &source, "split", false).await);
    assert_eq!(script.steps()[first.len()..], first);
    assert_eq!(load(&execution, &id).status, SessionStatus::Completed);

    let before = script.steps().len();
    let (joined, _) = succeeded(rerun(&execution, name, &source, "merge", false).await);
    assert_eq!(script.steps()[before..], ["merge"]);
    assert_eq!(
        delivery(&load(&execution, &joined), "merge"),
        delivery(&load(&execution, &source), "merge")
    );
}

#[tokio::test]
async fn rerun_runs_a_local_fanout_again() {
    rerun_fanout("xwf-fan-callee", &["item", "polish", "item", "polish"]).await;
}

#[tokio::test]
async fn rerun_runs_a_local_fanout_with_calling_branches_again() {
    rerun_fanout(
        "xwf-branch-join",
        &["item", "work", "finish", "item", "work", "finish"],
    )
    .await;
}

#[tokio::test]
async fn rerun_runs_an_external_fanout_again() {
    rerun_fanout("xwf-ext-fan", &["work", "finish", "work", "finish"]).await;
}

#[tokio::test]
async fn rerun_preserving_history_continues_past_a_completed_fanout() {
    let host = Host::new();
    for name in ["xwf-fan-callee", "xwf-ext-fan"] {
        let failing = splitting(Some("merge"));
        let execution = host.execution(name, &failing).await;
        assert!(launch(&execution, name).await.is_err(), "{name}");
        let source = only_session(&execution, name);
        assert_eq!(load(&execution, &source).status, SessionStatus::Failed);

        let script = splitting(None);
        let execution = host.execution(name, &script).await;
        let (id, _) = succeeded(rerun(&execution, name, &source, "merge", true).await);
        assert_eq!(script.steps(), ["merge"], "{name}");
        assert_eq!(load(&execution, &id).executions.len(), 2, "{name}");
    }
}

fn assert_no_session(execution: &LocalExecution) {
    for table in ["workflow_execution_owners", "workflow_runtime_snapshots"] {
        assert_eq!(
            count(execution, &format!("SELECT COUNT(*) FROM {table}")),
            0,
            "{table}"
        );
    }
}

fn assert_refused(rejection: &ExecutionRejection) {
    assert_eq!(rejection.code, "INVALID_EXECUTION", "{}", rejection.message);
    assert!(
        rejection
            .message
            .contains("external callee admission failed"),
        "{}",
        rejection.message
    );
}

/// The grand-callee passes validation but has a timed node without a route.
#[tokio::test]
async fn a_grand_callee_without_a_timeout_route_leaves_no_session() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-deep-untimed", &script).await;
    let rejection = launch(&execution, "xwf-deep-untimed")
        .await
        .expect_err("the grand-callee has no timeout route");
    assert_refused(&rejection);
    assert!(
        rejection.message.contains("xwf-untimed-callee"),
        "{}",
        rejection.message
    );
    assert!(script.steps().is_empty());
    assert_no_session(&execution);
}

/// Replace the innermost callee entry step, which only its caller refers to.
fn break_callee(host: &Host) {
    let path = host
        .ctx
        .app_root
        .join("workflows/workflows/xwf-callee/workflow.json");
    let authored = std::fs::read_to_string(&path).unwrap();
    let mut workflow: Value = serde_json::from_str(&authored).unwrap();
    workflow["entryStepId"] = json!("renamed");
    workflow["steps"][0]["id"] = json!("renamed");
    std::fs::write(&path, workflow.to_string()).unwrap();
}

#[tokio::test]
async fn a_grand_callee_missing_its_entry_leaves_no_session() {
    let host = Host::new();
    break_callee(&host);
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-outer", &script).await;
    let rejection = launch(&execution, "xwf-outer")
        .await
        .expect_err("the grand-callee lacks the entry step");
    assert_refused(&rejection);
    assert!(script.steps().is_empty());
    assert_no_session(&execution);
}

#[tokio::test]
async fn rerun_rejects_a_failing_callee_before_creating_a_session() {
    for (name, step) in [("xwf-caller", "start"), ("xwf-outer", "open")] {
        let host = Host::new();
        let script = Arc::new(Script::default());
        let execution = host.execution(name, &script).await;
        let source = SessionId::new(launch(&execution, name).await.unwrap()).unwrap();
        let sessions = count(&execution, SESSIONS);
        let ran = script.steps().len();
        break_callee(&host);

        let execution = host.execution(name, &script).await;
        let rejection = rerun(&execution, name, &source, step, false)
            .await
            .err()
            .expect("the callee lacks its entry step");
        assert_refused(&rejection);
        assert_eq!(script.steps().len(), ran, "{name}");
        assert_eq!(count(&execution, SESSIONS), sessions, "{name}");
    }
}

const SESSIONS: &str = "SELECT COUNT(*) FROM workflow_execution_owners";
