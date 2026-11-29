use chrono::{Duration, Utc};
use noko_distributed::{
    model::{Job, JobRequest, JobStatus, Lease},
    stop_proof::{RemoteSteps, SessionTreeReader, TreeFuture, proves_cancellation_stopped},
};
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    StoreError,
};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};

struct Tree {
    snapshots: BTreeMap<SessionId, SessionSnapshot>,
    children: BTreeMap<SessionId, Vec<SessionId>>,
    fail_children: bool,
}
impl SessionTreeReader for Tree {
    fn nested_child_session_ids<'a>(&'a self, id: &'a SessionId) -> TreeFuture<'a, Vec<SessionId>> {
        Box::pin(async move {
            if self.fail_children {
                Err(StoreError::NotFound)
            } else {
                Ok(self.children.get(id).cloned().unwrap_or_default())
            }
        })
    }
    fn load_strict_read_only<'a>(&'a self, id: &'a SessionId) -> TreeFuture<'a, SessionSnapshot> {
        Box::pin(async move { self.snapshots.get(id).cloned().ok_or(StoreError::NotFound) })
    }
}
fn snapshot(id: &str, executions: Vec<StepExecution>) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let now = Utc::now();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("flow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions,
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}
fn execution(id: &str, status: ExecutionStatus, metadata: serde_json::Value) -> StepExecution {
    StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new("remote").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: Utc::now(),
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata,
    }
}
fn job(id: &str, status: JobStatus, lease: Option<Lease>) -> Job {
    Job {
        id: id.into(),
        status,
        request: JobRequest::Raw(json!({})),
        lease,
        result: None,
        stopped_at: None,
        events: vec![],
        event_count: 0,
        archived: false,
    }
}
fn lease() -> Lease {
    Lease {
        worker_id: "worker".into(),
        incarnation: "inc".into(),
        token: "token".into(),
        expires_at: Utc::now() - Duration::seconds(1),
    }
}
fn remote() -> RemoteSteps {
    BTreeMap::from([(
        WorkflowId::new("flow").unwrap(),
        BTreeSet::from([StepId::new("remote").unwrap()]),
    )])
}
#[tokio::test]
async fn cycle_missing_descendants_and_excluded_executions() {
    let a = SessionId::new("a").unwrap();
    let b = SessionId::new("b").unwrap();
    let tree = Tree {
        snapshots: BTreeMap::from([
            (
                a.clone(),
                snapshot(
                    "a",
                    vec![
                        execution("one", ExecutionStatus::Running, json!({})),
                        execution("skip", ExecutionStatus::Skipped, json!({})),
                        execution(
                            "import",
                            ExecutionStatus::Running,
                            json!({"importedFrom":"elsewhere"}),
                        ),
                    ],
                ),
            ),
            (
                b.clone(),
                snapshot(
                    "b",
                    vec![execution("two", ExecutionStatus::Running, json!({}))],
                ),
            ),
        ]),
        children: BTreeMap::from([(a.clone(), vec![b.clone()]), (b.clone(), vec![a.clone()])]),
        fail_children: false,
    };
    let mut jobs = vec![job("a/one", JobStatus::Succeeded, None)];
    assert!(
        !proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    jobs.push(job("b/two", JobStatus::Failed, None));
    assert!(
        proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    let broken = Tree {
        fail_children: true,
        ..tree
    };
    assert!(
        proves_cancellation_stopped(&a, Utc::now(), &remote(), &broken, &mut jobs)
            .await
            .is_err()
    );
}
#[tokio::test]
async fn all_owned_jobs_must_prove_stop_even_if_not_expected() {
    let a = SessionId::new("a").unwrap();
    let tree = Tree {
        snapshots: BTreeMap::from([(a.clone(), snapshot("a", vec![]))]),
        children: BTreeMap::new(),
        fail_children: false,
    };
    for status in [JobStatus::Queued, JobStatus::Leased, JobStatus::Lost] {
        let mut jobs = vec![job("a/x", status, Some(lease()))];
        assert!(
            !proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
                .await
                .unwrap()
        );
    }
    let mut jobs = vec![job("a/x", JobStatus::Cancelled, Some(lease()))];
    assert!(
        !proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    jobs[0].stopped_at = Some(Utc::now());
    assert!(
        proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    jobs[0].stopped_at = None;
    jobs[0].lease = None;
    assert!(
        proves_cancellation_stopped(&a, Utc::now(), &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
}

#[tokio::test]
async fn persisted_controller_jobs_support_stop_proof() {
    use noko_clock::FakeClock;
    use noko_distributed::controller::FileJobController;
    use noko_flock::LockRegistry;
    use std::sync::Arc;

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap().join("jobs.json");
    let now = Utc::now();
    let controller =
        FileJobController::open(path, Arc::new(FakeClock::new(now)), LockRegistry::new());
    let a = SessionId::new("a").unwrap();
    let tree = Tree {
        snapshots: BTreeMap::from([(
            a.clone(),
            snapshot(
                "a",
                vec![execution("one", ExecutionStatus::Running, json!({}))],
            ),
        )]),
        children: BTreeMap::new(),
        fail_children: false,
    };
    let mut jobs = controller.list_jobs().await.unwrap();
    assert!(
        !proves_cancellation_stopped(&a, now, &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    controller
        .enqueue("a/one", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    controller.cancel("a/one").await.unwrap();
    let mut jobs = controller.list_jobs().await.unwrap();
    assert!(
        proves_cancellation_stopped(&a, now, &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
}

#[tokio::test]
async fn active_unexpired_lease_does_not_prove_stop() {
    let a = SessionId::new("a").unwrap();
    let tree = Tree {
        snapshots: BTreeMap::from([(a.clone(), snapshot("a", vec![]))]),
        children: BTreeMap::new(),
        fail_children: false,
    };
    let now = Utc::now();
    let mut active = lease();
    active.expires_at = now + Duration::seconds(60);
    let mut jobs = vec![job("a/x", JobStatus::Leased, Some(active))];
    assert!(
        !proves_cancellation_stopped(&a, now, &remote(), &tree, &mut jobs)
            .await
            .unwrap()
    );
    assert_eq!(jobs[0].status, JobStatus::Leased);
}

#[tokio::test]
async fn controller_proof_persists_expiry_and_reads_archived_jobs() {
    use noko_clock::FakeClock;
    use noko_distributed::controller::FileJobController;
    use noko_flock::LockRegistry;
    use std::sync::Arc;

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap().join("jobs.json");
    let clock = Arc::new(FakeClock::new(Utc::now()));
    let controller = FileJobController::open(&path, clock.clone(), LockRegistry::new());
    let a = SessionId::new("a").unwrap();
    let mut tree = Tree {
        snapshots: BTreeMap::from([(
            a.clone(),
            snapshot(
                "a",
                vec![execution("one", ExecutionStatus::Running, json!({}))],
            ),
        )]),
        children: BTreeMap::new(),
        fail_children: false,
    };
    assert!(
        !controller
            .proves_cancellation_stopped(&a, &remote(), &tree)
            .await
            .unwrap()
    );
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("a/one", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    controller
        .claim("worker", &incarnation, Duration::seconds(1))
        .await
        .unwrap()
        .unwrap();
    clock.advance(std::time::Duration::from_secs(2));
    assert!(
        !controller
            .proves_cancellation_stopped(&a, &remote(), &tree)
            .await
            .unwrap()
    );
    let reopened = FileJobController::open(&path, clock.clone(), LockRegistry::new());
    assert_eq!(
        reopened.list_jobs().await.unwrap()[0].status,
        JobStatus::Lost
    );

    // Use a separate session tree so the Lost job does not prevent the proof.
    let b = SessionId::new("b").unwrap();
    tree.snapshots.insert(b.clone(), snapshot("b", vec![]));
    for index in 0..17 {
        let id = format!("b/{index:02}");
        controller
            .enqueue(&id, JobRequest::Raw(json!({})))
            .await
            .unwrap();
        controller.cancel(&id).await.unwrap();
    }
    let state: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert!(
        state["archives"]
            .as_object()
            .unwrap()
            .keys()
            .any(|id| id.starts_with("b/"))
    );
    assert!(
        state["jobs"]
            .as_object()
            .unwrap()
            .keys()
            .any(|id| id.starts_with("b/"))
    );
    assert!(
        controller
            .proves_cancellation_stopped(&b, &remote(), &tree)
            .await
            .unwrap()
    );
    std::fs::write(&path, b"invalid json").unwrap();
    assert!(
        controller
            .proves_cancellation_stopped(&b, &remote(), &tree)
            .await
            .is_err()
    );
}
