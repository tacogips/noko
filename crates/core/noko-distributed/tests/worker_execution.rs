use noko_distributed::{
    model::{JobRequest, NodeRequest},
    worker::WorkerExecutor,
};
use noko_session::{
    contracts::{
        AdapterFuture, NodeOutcome, PluginAction, PluginError, PluginExecutionRequest,
        PluginExecutor, PluginResolver,
    },
    model::FailureKind,
};
use noko_workflow::{
    model::{NodeKind, PluginId, PluginNode},
    placement::{Placement, PlacementTarget},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Map, Value};
use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Adapter(Arc<AtomicUsize>);
impl PluginResolver for Adapter {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        assert_eq!(
            target,
            &AuthorizedPluginTarget::BuiltIn {
                canonical_id: PluginId::new("noko/read").unwrap()
            }
        );
        self.0.fetch_add(1, Ordering::SeqCst);
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}
impl PluginExecutor for Adapter {
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        assert_eq!(
            target,
            &AuthorizedPluginTarget::BuiltIn {
                canonical_id: PluginId::new("noko/read").unwrap()
            }
        );
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
}
fn setup(path: &Path) -> (WorkerExecutor, JobRequest, Arc<AtomicUsize>) {
    std::fs::create_dir(path.join("workspace")).unwrap();
    let id = PluginId::new("noko/read").unwrap();
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: id.clone(),
    };
    let mut worker = WorkerExecutor::default();
    worker.allowed_plugins.insert(id.clone());
    worker.catalog.allowed.insert(id.clone());
    let calls = Arc::new(AtomicUsize::new(0));
    worker.resolver = Some(Arc::new(Adapter(calls.clone())));
    worker.executor = Some(Arc::new(Adapter(calls.clone())));
    let request = JobRequest::Typed(Box::new(NodeRequest {
        execution_key: "session/execution".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: Vec::new(),
        },
        node_kind: NodeKind::Plugin(PluginNode {
            plugin_id: id.clone(),
            attributes: Map::new(),
        }),
        plugin_id: Some(id),
        preflight_plugin_target: Some(target),
        version: None,
        integrity_digest: None,
        input: Value::Null,
        exports: Vec::new(),
    }));
    (worker, request, calls)
}
#[tokio::test]
async fn placed_job_requires_preflight_and_never_calls_adapters_on_denial() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (worker, mut request, calls) = setup(&dir);
    let root = WorkerExecutor::open_workspace(&dir).unwrap();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.preflight_plugin_target = None;
    assert_eq!(
        worker
            .execute_job(&root, &request, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}
#[tokio::test]
async fn placed_job_executes_exact_preflight_target() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (worker, request, calls) = setup(&dir);
    let root = WorkerExecutor::open_workspace(&dir).unwrap();
    assert!(
        worker
            .execute_job(&root, &request, CancellationToken::new())
            .await
            .is_ok()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn subprocess_worker_helper() {
    let Ok(path) = std::env::var("NOKO_DISTRIBUTED_WORKER_TEST_DIR") else {
        return;
    };
    let dir = std::path::PathBuf::from(path);
    let calls = Arc::new(AtomicUsize::new(0));
    let id = PluginId::new("noko/read").unwrap();
    let mut executor = WorkerExecutor::default();
    executor.allowed_plugins.insert(id.clone());
    executor.catalog.allowed.insert(id);
    executor.resolver = Some(Arc::new(Adapter(calls.clone())));
    executor.executor = Some(Arc::new(Adapter(calls)));
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(noko_distributed::controller::FileJobController::open(
        dir.join("controller.json"),
        clock.clone(),
        Default::default(),
    ));
    let worker = noko_distributed::worker::WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&dir).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: std::time::Duration::from_secs(3),
    };
    let cancel = CancellationToken::new();
    let run = worker.run(cancel.clone());
    tokio::pin!(run);
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("worker stopped before completion: {result:?}"),
                () = tokio::time::sleep(std::time::Duration::from_millis(20)) => {
                    if controller.list_jobs().await.unwrap().iter().any(|j| j.status == noko_distributed::model::JobStatus::Succeeded) { break; }
                }
            }
        }
    }).await.unwrap();
    cancel.cancel();
    run.await.unwrap();
}

#[tokio::test]
async fn controller_and_worker_exchange_artifact_across_processes() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (_, mut request, _) = setup(&dir);
    std::fs::write(dir.join("workspace/result.txt"), b"artifact").unwrap();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.exports = vec!["result.txt".into()];
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = noko_distributed::controller::FileJobController::open(
        dir.join("controller.json"),
        clock,
        Default::default(),
    );
    controller
        .enqueue("session/execution", request)
        .await
        .unwrap();
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("subprocess_worker_helper")
        .arg("--nocapture")
        .env("NOKO_DISTRIBUTED_WORKER_TEST_DIR", &dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let jobs = controller.list_jobs().await.unwrap();
    let job = &jobs[0];
    assert_eq!(job.status, noko_distributed::model::JobStatus::Succeeded);
    assert!(job.events.iter().any(|e| e.kind == "worker.started"));
    let artifacts = &job.result.as_ref().unwrap().artifacts;
    assert_eq!(artifacts.len(), 1);
    assert_eq!(artifacts[0].bytes, b"artifact");
    assert!(
        dir.join("controller.json.artifacts")
            .join(&artifacts[0].digest)
            .exists()
    );
}

struct WaitingAdapter(Arc<AtomicUsize>);
impl PluginExecutor for WaitingAdapter {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            self.0.store(1, Ordering::SeqCst);
            request.cancel.cancelled().await;
            self.0.store(2, Ordering::SeqCst);
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
}
#[tokio::test]
async fn cancellation_records_stop_after_executor_exits() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (mut executor, request, _) = setup(&dir);
    let state = Arc::new(AtomicUsize::new(0));
    executor.executor = Some(Arc::new(WaitingAdapter(state.clone())));
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(noko_distributed::controller::FileJobController::open(
        dir.join("controller.json"),
        clock.clone(),
        Default::default(),
    ));
    controller
        .enqueue("session/execution", request)
        .await
        .unwrap();
    let worker = noko_distributed::worker::WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&dir).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: std::time::Duration::from_secs(3),
    };
    let cancel = CancellationToken::new();
    let run = worker.run(cancel.clone());
    tokio::pin!(run);
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("worker stopped early: {result:?}"),
                () = tokio::time::sleep(std::time::Duration::from_millis(10)) => {
                    if state.load(Ordering::SeqCst) == 1 { break; }
                }
            }
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    run.await.unwrap();
    assert_eq!(state.load(Ordering::SeqCst), 2);
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(
        jobs[0].status,
        noko_distributed::model::JobStatus::Cancelled
    );
    assert!(jobs[0].stopped_at.is_some());
}

#[tokio::test]
async fn active_worker_renews_lease() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (mut executor, request, _) = setup(&dir);
    let state = Arc::new(AtomicUsize::new(0));
    executor.executor = Some(Arc::new(WaitingAdapter(state.clone())));
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(noko_distributed::controller::FileJobController::open(
        dir.join("controller.json"),
        clock.clone(),
        Default::default(),
    ));
    controller
        .enqueue("session/execution", request)
        .await
        .unwrap();
    let worker = noko_distributed::worker::WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&dir).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: std::time::Duration::from_millis(900),
    };
    let cancel = CancellationToken::new();
    let run = worker.run(cancel.clone());
    tokio::pin!(run);
    let mut initial = None;
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("worker stopped early: {result:?}"),
                () = tokio::time::sleep(std::time::Duration::from_millis(20)) => {
                    if state.load(Ordering::SeqCst) == 1 {
                        let jobs = controller.list_jobs().await.unwrap();
                        let expiry = jobs[0].lease.as_ref().unwrap().expires_at;
                        if let Some(first) = initial { if expiry > first { break; } } else { initial = Some(expiry); }
                    }
                }
            }
        }
    }).await.unwrap();
    cancel.cancel();
    run.await.unwrap();
    assert_eq!(state.load(Ordering::SeqCst), 2);
}

#[cfg(unix)]
#[tokio::test]
async fn workspace_escape_and_symlinked_paths_are_blocked() {
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let (worker, mut request, _) = setup(&dir);
    let root = WorkerExecutor::open_workspace(&dir).unwrap();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.placement.workspace = "../escape".into();
    assert_eq!(
        worker
            .execute_job(&root, &request, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    symlink(dir.join("workspace"), dir.join("link")).unwrap();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.placement.workspace = "link".into();
    assert_eq!(
        worker
            .execute_job(&root, &request, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
    assert!(matches!(
        WorkerExecutor::open_workspace(&dir.join("link")),
        Err(FailureKind::PolicyBlocked)
    ));
    symlink(dir.join("outside"), dir.join("workspace/out")).unwrap();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.placement.workspace = "workspace".into();
    node.exports = vec!["out".into()];
    assert_eq!(
        worker
            .execute_job(&root, &request, CancellationToken::new())
            .await,
        Err(FailureKind::PolicyBlocked)
    );
}
