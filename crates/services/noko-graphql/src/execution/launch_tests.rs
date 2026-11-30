use super::*;
use noko_clock::SystemClock;
use noko_store_sqlite::schema;
use noko_workflow::model::WorkflowId;
use std::{os::unix::fs::PermissionsExt, path::PathBuf, sync::mpsc, time::Duration};

struct HeldStore {
    release: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl HeldStore {
    fn new(store: Arc<SqliteStore>) -> Self {
        let (ready_tx, ready_rx) = mpsc::channel();
        let (release, release_rx) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            store
                .transaction(|_| {
                    ready_tx.send(()).unwrap();
                    let _ = release_rx.recv_timeout(Duration::from_secs(5));
                    Ok(())
                })
                .unwrap();
        });
        ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        Self {
            release: Some(release),
            thread: Some(thread),
        }
    }
}
impl Drop for HeldStore {
    fn drop(&mut self) {
        drop(self.release.take());
        self.thread.take().unwrap().join().unwrap();
    }
}

struct NoFactory;
impl ExecutionFactory for NoFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        unreachable!()
    }
    fn driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        unreachable!()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stop_admission_rejects_store_contention_without_signalling() {
    let fixture = Fixture::new();
    let held = HeldStore::new(fixture.store.clone());
    let error = tokio::time::timeout(Duration::from_secs(1), fixture.stop_task())
        .await
        .unwrap()
        .unwrap()
        .err()
        .expect("contention must fail");
    assert_eq!(error.code, "EXECUTION_READ_FAILED");
    assert_eq!(error.message, "Unable to read workflow execution");
    assert!(!fixture.cancel.is_cancelled());
    drop(held);
    assert_eq!(
        fixture
            .store
            .load(&fixture.snapshot.session_id)
            .unwrap()
            .status,
        SessionStatus::Running
    );
    drop(fixture.guard);
    drop(fixture.provider);
    drop(fixture.store);
    std::fs::remove_dir_all(fixture.root).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stop_terminal_reread_rejects_store_contention_after_persistence() {
    let mut fixture = Fixture::new();
    let stop = fixture.stop_task();
    tokio::time::timeout(Duration::from_secs(1), fixture.cancel.cancelled())
        .await
        .unwrap();
    fixture.snapshot.status = SessionStatus::Cancelled;
    fixture.store.save(&fixture.snapshot).unwrap();
    let held = HeldStore::new(fixture.store.clone());
    fixture.completion.send(true).unwrap();
    drop(fixture.guard);
    let error = tokio::time::timeout(Duration::from_secs(1), stop)
        .await
        .unwrap()
        .unwrap()
        .err()
        .expect("contention must fail");
    assert_eq!(error.code, "EXECUTION_FAILED");
    assert_eq!(error.message, "Workflow execution failed");
    assert!(
        !fixture
            .provider
            .runs
            .lock()
            .unwrap()
            .contains_key(fixture.snapshot.session_id.as_str())
    );
    drop(held);
    assert_eq!(
        fixture
            .store
            .load(&fixture.snapshot.session_id)
            .unwrap()
            .status,
        SessionStatus::Cancelled
    );
    drop(fixture.provider);
    drop(fixture.store);
    std::fs::remove_dir_all(fixture.root).unwrap();
}

struct Fixture {
    root: PathBuf,
    store: Arc<SqliteStore>,
    provider: Arc<SqliteExecutionProvider>,
    snapshot: SessionSnapshot,
    cancel: CancellationToken,
    completion: watch::Sender<bool>,
    guard: LiveGuard,
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!("noko-stop-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = Arc::new(SqliteStore::from_database(
            schema::open(&root.canonicalize().unwrap()).unwrap(),
        ));
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let provider = Arc::new(SqliteExecutionProvider::new(
            store.clone(),
            Arc::new(NoFactory),
            clock.clone(),
        ));
        let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
        let now = clock.now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("fixture").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, "owner", "trusted")
            .unwrap();
        let cancel = CancellationToken::new();
        let (completion, receiver) = watch::channel(false);
        provider.runs.lock().unwrap().insert(
            id.as_str().into(),
            LiveRun {
                owner: "owner".into(),
                workflow: "fixture".into(),
                cancel: cancel.clone(),
                completion: receiver,
            },
        );
        let guard = LiveGuard {
            runs: provider.runs.clone(),
            id: id.as_str().into(),
        };
        Self {
            root,
            store,
            provider,
            snapshot,
            cancel,
            completion,
            guard,
        }
    }
    fn stop_task(
        &self,
    ) -> tokio::task::JoinHandle<Result<SessionMutationPayload, ExecutionRejection>> {
        let provider = self.provider.clone();
        let id = self.snapshot.session_id.as_str().to_owned();
        tokio::spawn(async move {
            provider
                .stop_session(
                    &ExecutionPrincipal {
                        id: "owner".into(),
                        locally_trusted: true,
                        scope: crate::Scope::Operate,
                    },
                    StopSessionInput {
                        workflow_id: "fixture".into(),
                        session_id: id,
                        reason: None,
                        manager_session_id: None,
                    },
                )
                .await
        })
    }
}

#[tokio::test]
async fn stop_reports_concurrent_natural_completion() {
    let mut fixture = Fixture::new();
    let stop = fixture.stop_task();
    fixture.cancel.cancelled().await;
    fixture.snapshot.status = SessionStatus::Completed;
    fixture.store.save(&fixture.snapshot).unwrap();
    fixture.completion.send(true).unwrap();
    let result = stop.await.unwrap().unwrap();
    assert_eq!(result.result.status, "found");
    assert_eq!(result.status.as_deref(), Some("completed"));
    let lineage = result.lineage.unwrap();
    assert_eq!(lineage.session_id, fixture.snapshot.session_id.as_str());
    assert_eq!(
        lineage.root_session_id,
        fixture.snapshot.root_session_id.as_str()
    );
    drop(fixture.guard);
    drop(fixture.provider);
    drop(fixture.store);
    std::fs::remove_dir_all(fixture.root).unwrap();
}

#[tokio::test]
async fn stop_rejects_missing_terminal_persistence() {
    let fixture = Fixture::new();
    let stop = fixture.stop_task();
    fixture.cancel.cancelled().await;
    fixture.completion.send(true).unwrap();
    let error = match stop.await.unwrap() {
        Ok(_) => panic!("expected opaque failure"),
        Err(error) => error,
    };
    assert_eq!(error.code, "EXECUTION_FAILED");
    assert_eq!(error.message, "Workflow execution failed");
    drop(fixture.guard);
    drop(fixture.provider);
    drop(fixture.store);
    std::fs::remove_dir_all(fixture.root).unwrap();
}

#[tokio::test]
async fn aborted_stop_waiter_does_not_remove_runner_bookkeeping() {
    let fixture = Fixture::new();
    let stop = fixture.stop_task();
    fixture.cancel.cancelled().await;
    stop.abort();
    assert!(matches!(stop.await, Err(error) if error.is_cancelled()));
    assert!(
        fixture
            .provider
            .runs
            .lock()
            .unwrap()
            .contains_key(fixture.snapshot.session_id.as_str())
    );
    fixture.completion.send(true).unwrap();
    drop(fixture.guard);
    assert!(
        !fixture
            .provider
            .runs
            .lock()
            .unwrap()
            .contains_key(fixture.snapshot.session_id.as_str())
    );
    drop(fixture.provider);
    drop(fixture.store);
    std::fs::remove_dir_all(fixture.root).unwrap();
}
