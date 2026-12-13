//! Interrupted calls, reruns and admission that must leave no session behind.
use super::*;
use noko_graphql::execution::{
    RerunSessionInput, RerunSessionOptionsInput, SessionMutationPayload,
};
use noko_sqlitex::turso::params;

/// The caller output is staged, but the journal refuses to pin the call.
const BEFORE_PIN: &str = "BEFORE INSERT ON workflow_local_fanout_waves";

/// As `BEFORE_PIN`, for a call made by a callee.
const BEFORE_CALLEE_PIN: &str = "BEFORE INSERT ON workflow_local_fanout_waves \
     WHEN NEW.parent_session_id LIKE 'fanout-%'";

/// The proof of an executed callee attempt cannot be settled.
const BEFORE_CALLEE_SETTLEMENT: &str = "BEFORE UPDATE ON workflow_attempt_proofs \
     WHEN NEW.session_id LIKE 'fanout-%' AND NEW.settled=1";

/// As `BEFORE_CALLEE_SETTLEMENT`, for a callee of a callee.
const BEFORE_NESTED_SETTLEMENT: &str = "BEFORE UPDATE ON workflow_attempt_proofs \
     WHEN NEW.settled=1 AND EXISTS(SELECT 1 FROM workflow_runtime_snapshots \
     WHERE session_id=NEW.session_id AND parent_session_id LIKE 'fanout-%')";

const UNSETTLED: &str = "SELECT COUNT(*) FROM workflow_attempt_proofs \
     WHERE session_id LIKE 'fanout-%' AND settled=0";

const SESSIONS: &str = "SELECT COUNT(*) FROM workflow_execution_owners";

#[tokio::test]
async fn resume_pins_a_call_whose_output_was_only_staged() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(&host, &script, "xwf-caller", BEFORE_PIN, &["start"]).await;
    let execution = host.execution("xwf-caller", &script).await;
    let staged = load(&execution, &id);
    assert_eq!(staged.executions[0].status, ExecutionStatus::Running);
    assert!(staged.executions[0].accepted_output.is_some());
    assert_eq!(count(&execution, SESSIONS), 1, "no callee has started");

    let resumed = execution
        .resume(resume_input("xwf-caller", &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    assert_eq!(script.steps(), ["start", "work", "finish", "after"]);
    assert_eq!(count(&execution, SESSIONS), 2, "one callee session");
    let root = load(&execution, &id);
    assert_eq!(
        delivery(&root, "after")["_rielaCrossWorkflow"]["status"],
        "completed"
    );
}

#[tokio::test]
async fn resume_refuses_a_callee_holding_a_staged_call() {
    crash_and_refuse("xwf-outer", BEFORE_CALLEE_PIN, &["open", "start"]).await;
}

/// The call is reclaimed from its staged output and then cannot be admitted. The
/// reserved claim publishes the failure and is released.
#[tokio::test]
async fn resume_refusing_a_staged_call_releases_its_claim() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(&host, &script, "xwf-caller", BEFORE_PIN, &["start"]).await;
    let path = host
        .ctx
        .app_root
        .join("workflows/workflows/xwf-callee/workflow.json");
    let mut callee: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    callee["entryStepId"] = json!("renamed");
    callee["steps"][0]["id"] = json!("renamed");
    std::fs::write(&path, callee.to_string()).unwrap();

    let execution = host.execution("xwf-caller", &script).await;
    resume_refused(&execution, "xwf-caller", &id).await;
    assert_eq!(script.steps(), ["start"]);
    let root = load(&execution, &id);
    let reason = root.executions[0].failure_reason.as_deref().unwrap();
    assert!(
        reason.contains("cross-workflow dispatch to 'xwf-callee' failed"),
        "{reason}"
    );
    assert_eq!(
        count(
            &execution,
            "SELECT COUNT(*) FROM workflow_session_claims WHERE phase<>'released'"
        ),
        0
    );
}

/// The last branch of a callee wave cannot admit its second step. It is the last
/// branch, so the failure leaves no queued sibling for the runner to cancel,
/// which a stopped process could not do either.
const IN_LAST_CALLEE_BRANCH: &str = "BEFORE INSERT ON workflow_attempt_proofs \
     WHEN EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=NEW.session_id) \
     AND EXISTS(SELECT 1 FROM workflow_runtime_snapshots \
     WHERE session_id=NEW.session_id AND parent_session_id LIKE 'fanout-%') \
     AND (SELECT COUNT(*) FROM workflow_attempt_proofs p \
     JOIN workflow_runtime_snapshots s ON s.session_id=p.session_id \
     WHERE s.parent_session_id LIKE 'fanout-%') >= 3";

#[tokio::test]
async fn resume_refuses_a_callee_with_a_running_fanout() {
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [("split", json!({"items": [1, 2]}))].into(),
        ..Default::default()
    });
    let before = ["start", "split", "item", "polish", "item"];
    let name = "xwf-fan-caller";
    let id = crash_run(&host, &script, name, IN_LAST_CALLEE_BRANCH, &before).await;
    let execution = host.execution(name, &script).await;
    resume_refused(&execution, name, &id).await;
    assert_eq!(script.steps(), before);
    // The caller, the callee and one child per item.
    assert_eq!(count(&execution, SESSIONS), 4);
}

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

fn destination(payload: &SessionMutationPayload) -> SessionId {
    SessionId::new(payload.session_id.as_deref().unwrap()).unwrap()
}

#[tokio::test]
async fn rerun_of_the_calling_step_runs_a_new_callee() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    let source = SessionId::new(launch(&execution, "xwf-caller").await.unwrap()).unwrap();
    let first = script.session_of("work");

    let payload = rerun(&execution, "xwf-caller", &source, "start", false)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(payload.status.as_deref(), Some("completed"));
    assert_eq!(
        script.steps(),
        [
            "start", "work", "finish", "after", "start", "work", "finish", "after"
        ]
    );
    let id = destination(&payload);
    let snapshot = load(&execution, &id);
    let second = delivery(&snapshot, "after")["_rielaCrossWorkflow"]["sessionId"].clone();
    assert_ne!(second, json!(first));
    let callee = load(
        &execution,
        &SessionId::new(second.as_str().unwrap()).unwrap(),
    );
    assert_eq!(callee.parent_session_id.as_ref(), Some(&id));
}

#[tokio::test]
async fn rerun_of_the_resume_step_reuses_the_delivered_result() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    let source = SessionId::new(launch(&execution, "xwf-caller").await.unwrap()).unwrap();
    let delivered = delivery(&load(&execution, &source), "after");

    let payload = rerun(&execution, "xwf-caller", &source, "after", false)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(payload.status.as_deref(), Some("completed"));
    assert_eq!(
        script.steps(),
        ["start", "work", "finish", "after", "after"]
    );
    let snapshot = load(&execution, &destination(&payload));
    assert_eq!(delivery(&snapshot, "after"), delivered);
}

#[tokio::test]
async fn rerun_preserving_history_continues_past_a_completed_call() {
    let host = Host::new();
    let failing = Arc::new(Script {
        failing: Some("after"),
        ..Default::default()
    });
    let execution = host.execution("xwf-caller", &failing).await;
    assert!(launch(&execution, "xwf-caller").await.is_err());
    let source = only_session(&execution, "xwf-caller");
    assert_eq!(load(&execution, &source).status, SessionStatus::Failed);

    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    let payload = rerun(&execution, "xwf-caller", &source, "after", true)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(payload.status.as_deref(), Some("completed"));
    assert_eq!(script.steps(), ["after"]);
    let snapshot = load(&execution, &destination(&payload));
    assert_eq!(snapshot.executions.len(), 2);
    assert_eq!(snapshot.executions[0].step_id.as_str(), "start");
}

#[tokio::test]
async fn an_interrupted_rerun_refuses_its_running_callee() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    let source = SessionId::new(launch(&execution, "xwf-caller").await.unwrap()).unwrap();
    // The new callee session is the first one to need a second attempt again.
    sql(
        &execution,
        &format!(
            "CREATE TRIGGER synthetic_crash {BETWEEN_CALLEE_STEPS} \
             BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;"
        ),
    );
    assert!(
        rerun(&execution, "xwf-caller", &source, "start", false)
            .await
            .is_err()
    );
    sql(&execution, "DROP TRIGGER synthetic_crash;");
    let before = ["start", "work", "finish", "after", "start", "work"];
    assert_eq!(script.steps(), before);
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
    let id = SessionId::new(id).unwrap();

    let execution = host.execution("xwf-caller", &script).await;
    resume_refused(&execution, "xwf-caller", &id).await;
    assert_eq!(script.steps(), before);
}

/// The callee passes validation but has a timed node without a timeout route.
#[tokio::test]
async fn a_direct_callee_failing_admission_leaves_no_session() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-untimed-caller", &script).await;
    let rejection = launch(&execution, "xwf-untimed-caller")
        .await
        .expect_err("the callee has no timeout route");
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert!(
        rejection
            .message
            .contains("external callee admission failed"),
        "{}",
        rejection.message
    );
    assert!(script.steps().is_empty());
    for table in ["workflow_execution_owners", "workflow_runtime_snapshots"] {
        let rows = count(&execution, &format!("SELECT COUNT(*) FROM {table}"));
        assert_eq!(rows, 0, "{table}");
    }
}

/// The effect of an in-flight callee attempt is unknown: it is not repeated, the
/// journal names the reason and every session of the call is settled.
async fn assert_unsettled_settles_root(name: &str, crash: &str, before: &[&str]) {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(&host, &script, name, crash, before).await;
    let execution = host.execution(name, &script).await;
    assert_eq!(count(&execution, UNSETTLED), 1);

    let resumed = execution
        .resume(resume_input(name, &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("failed"));
    assert_eq!(script.steps(), before);
    assert_eq!(count(&execution, UNSETTLED), 1);
    let root = load(&execution, &id);
    assert_eq!(root.status, SessionStatus::Failed);
    assert_eq!(root.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    let source = &root.executions[0];
    assert_eq!(source.status, ExecutionStatus::Completed);
    let reason = source.failure_reason.as_deref().unwrap();
    assert!(
        reason.contains("has an unresolved in-flight effect"),
        "{reason}"
    );
    assert!(root.messages.is_empty());
    assert_every_session_settled(&execution);
    assert_eq!(
        count(
            &execution,
            &format!(
                "SELECT COUNT(*) FROM workflow_nested_invocations WHERE entry_json LIKE '%{}%'",
                noko_session::UNSETTLED_CALLEE_RECOVERY_REASON
            )
        ),
        1
    );
    assert_eq!(
        count(
            &execution,
            "SELECT COUNT(*) FROM workflow_session_claims \
             WHERE session_id NOT LIKE 'fanout-%' AND phase<>'released'"
        ),
        0
    );
}

#[tokio::test]
async fn resume_over_an_unsettled_callee_attempt_settles_the_root() {
    assert_unsettled_settles_root("xwf-caller", BEFORE_CALLEE_SETTLEMENT, &["start", "work"]).await;
}

#[tokio::test]
async fn resume_over_an_unsettled_nested_attempt_settles_the_root() {
    assert_unsettled_settles_root(
        "xwf-outer",
        BEFORE_NESTED_SETTLEMENT,
        &["open", "start", "work"],
    )
    .await;
}

/// A settled root can be rerun, which calls a new callee instead of reusing the
/// one whose effect is unknown.
#[tokio::test]
async fn rerun_after_an_unsettled_callee_calls_a_new_callee() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let before = ["start", "work"];
    let id = crash_run(
        &host,
        &script,
        "xwf-caller",
        BEFORE_CALLEE_SETTLEMENT,
        &before,
    )
    .await;
    let execution = host.execution("xwf-caller", &script).await;
    execution
        .resume(resume_input("xwf-caller", &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));

    let payload = rerun(&execution, "xwf-caller", &id, "start", false)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(payload.status.as_deref(), Some("completed"));
    assert_eq!(
        script.steps()[before.len()..],
        ["start", "work", "finish", "after"]
    );
    assert_eq!(
        count(&execution, UNSETTLED),
        1,
        "the old attempt is untouched"
    );
}
