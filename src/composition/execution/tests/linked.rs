use super::*;
use crate::composition::execution::{
    host_overrides::HostOverrides,
    provider::{LocalRunOverrides, ResolvedCaller},
    request::LocalLaunch,
};
use noko_session::SessionId;
use noko_workflow::model::WorkflowId;

fn launch() -> LocalLaunch {
    LocalLaunch {
        input: input(),
        controls: LaunchControls::default(),
        run: LocalRunOverrides::default(),
        host: HostOverrides::default(),
    }
}
fn workflow() -> Value {
    json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]})
}
#[tokio::test]
async fn run_reserved_launches_preassigned_session() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, _) = setup(temp.path(), workflow());
    let id = SessionId::new("reserved-session").unwrap();
    let result = execution.run_reserved(id.clone(), launch()).await.unwrap();
    assert_eq!(result.session_id, id.as_str());
    assert_eq!(
        execution.snapshot(&id).unwrap().unwrap().parent_session_id,
        None
    );
}
#[tokio::test]
async fn run_reserved_conflict_fails_closed() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, _) = setup(temp.path(), workflow());
    let id = SessionId::new("reserved-conflict").unwrap();
    execution.run_reserved(id.clone(), launch()).await.unwrap();
    let err = execution.run_reserved(id, launch()).await.err().unwrap();
    assert_eq!(err.code, "SESSION_CONFLICT");
}
#[tokio::test]
async fn call_workflow_links_child_to_anchor() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, _) = setup(temp.path(), workflow());
    let caller = ResolvedCaller {
        name: "caller".into(),
        id: WorkflowId::new("caller").unwrap(),
    };
    let result = execution.call_workflow(caller, launch()).await.unwrap();
    let child = execution
        .snapshot(&SessionId::new(&result.session_id).unwrap())
        .unwrap()
        .unwrap();
    let anchor = execution
        .snapshot(child.parent_session_id.as_ref().unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(anchor.workflow_id.as_str(), "caller");
    assert!(
        anchor
            .messages
            .iter()
            .any(|m| m.payload.get("_rielaCrossWorkflow").is_some())
    );
}

#[tokio::test]
async fn timed_out_in_flight_call_closes_anchor() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, store) = setup_with_delay(temp.path(), workflow(), 60_000);
    let cancel = tokio_util::sync::CancellationToken::new();
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let mut request = launch();
    request.controls.cancel = Some(cancel.clone());
    request.controls.session_started = Some(started_tx);
    let caller = ResolvedCaller {
        name: "caller".into(),
        id: WorkflowId::new("caller").unwrap(),
    };
    let call = execution.call_workflow(caller, request);
    tokio::pin!(call);
    tokio::select! {
        _ = &mut call => panic!("call completed before timeout"),
        started = started_rx => { started.unwrap(); }
    }
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(50), &mut call)
            .await
            .is_err()
    );
    cancel.cancel();
    let _ = call.await;
    let anchor_id: String = store
        .transaction(|tx| {
            tx.connection().query_row(
            "SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id IS NULL",
            [], |row| row.get(0),
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    let anchor = execution
        .snapshot(&SessionId::new(&anchor_id).unwrap())
        .unwrap()
        .unwrap();
    assert!(matches!(
        anchor.status,
        noko_session::SessionStatus::Completed
            | noko_session::SessionStatus::Failed
            | noko_session::SessionStatus::Cancelled
    ));
}
