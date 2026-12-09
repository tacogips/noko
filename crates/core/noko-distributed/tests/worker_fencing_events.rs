use noko_clock::FakeClock;
use noko_distributed::{
    controller::FileJobController,
    model::{JobRequest, JobStatus},
    worker::{WorkerExecutor, WorkerLoop},
};
use noko_session::contracts::{
    AdapterFuture, NodeOutcome, PluginAction, PluginError, PluginEventSink, PluginExecutionEvent,
    PluginExecutionRequest, PluginExecutor, PluginResolver,
};
use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};
use serde_json::json;
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::{Mutex, mpsc};
use tokio_util::sync::CancellationToken;

struct Plugin {
    rx: Mutex<mpsc::UnboundedReceiver<usize>>,
    sent: Arc<AtomicUsize>,
    started: Arc<AtomicUsize>,
    mode: usize,
}
impl PluginResolver for Plugin {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}
impl PluginExecutor for Plugin {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!(null),
            })
        })
    }
    fn execute_with_events<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
        events: Option<Arc<dyn PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let sink = events.unwrap();
            if self.mode == 1 {
                self.rx.lock().await.recv().await.unwrap();
                let sent = self.sent.clone();
                let started = self.started.clone();
                let producer = tokio::spawn(async move {
                    for i in 0..10000 {
                        started.store(i + 1, Ordering::SeqCst);
                        if sink
                            .emit(PluginExecutionEvent {
                                kind: "progress".into(),
                                payload: json!(i),
                            })
                            .await
                            .is_err()
                        {
                            break;
                        }
                        sent.store(i + 1, Ordering::SeqCst);
                    }
                });
                producer.await.unwrap();
            } else {
                let mut rx = self.rx.lock().await;
                while let Some(i) = rx.recv().await {
                    if sink
                        .emit(PluginExecutionEvent {
                            kind: "progress".into(),
                            payload: json!(i),
                        })
                        .await
                        .is_err()
                    {
                        break;
                    }
                    self.sent.fetch_add(1, Ordering::SeqCst);
                    if self.mode == 2 {
                        break;
                    }
                }
            }
            Ok(NodeOutcome {
                output: json!("done"),
            })
        })
    }
}
fn worker_setup(
    path: &std::path::Path,
    clock: Arc<FakeClock>,
    mode: usize,
) -> (
    WorkerLoop,
    Arc<FileJobController>,
    Arc<Plugin>,
    mpsc::UnboundedSender<usize>,
) {
    std::fs::create_dir(path.join("work")).unwrap();
    let controller = Arc::new(FileJobController::open(
        path.join("jobs"),
        clock.clone(),
        Default::default(),
    ));
    let (tx, rx) = mpsc::unbounded_channel();
    let plugin = Arc::new(Plugin {
        rx: Mutex::new(rx),
        sent: Arc::new(AtomicUsize::new(0)),
        started: Arc::new(AtomicUsize::new(0)),
        mode,
    });
    let mut executor = WorkerExecutor::default();
    let id = PluginId::new("noko/read").unwrap();
    executor.allowed_plugins.insert(id.clone());
    executor.catalog.allowed.insert(id);
    executor.resolver = Some(plugin.clone());
    executor.executor = Some(plugin.clone());
    let worker = WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(path).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: Duration::from_secs(3),
    };
    (worker, controller, plugin, tx)
}
async fn wait_job(
    controller: &FileJobController,
    predicate: impl Fn(&noko_distributed::model::Job) -> bool,
) -> noko_distributed::model::Job {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Some(job) = controller.list_jobs().await.unwrap().into_iter().next()
                && predicate(&job)
            {
                return job;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap()
}
async fn enqueue(controller: &FileJobController) {
    controller.enqueue("s/job", JobRequest::Raw(json!({"kind":"plugin", "pluginId":"noko/read", "workspace":"work", "operationId":"one"}))).await.unwrap();
}

#[tokio::test]
async fn streaming_events_do_not_starve_lease_renewal() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let (worker, controller, _, tx) = worker_setup(&path, clock.clone(), 0);
    enqueue(&controller).await;
    let cancel = CancellationToken::new();
    let task = tokio::spawn(async move { worker.run(cancel.clone()).await });
    let initial = wait_job(&controller, |j| {
        j.status == JobStatus::Leased && j.event_count >= 1
    })
    .await
    .lease
    .unwrap()
    .expires_at;
    for i in 0..8 {
        tx.send(i).unwrap();
        wait_job(&controller, |j| j.event_count >= i as u64 + 2).await;
        clock.advance(Duration::from_millis(500));
        tokio::task::yield_now().await;
    }
    let job = wait_job(&controller, |j| {
        j.lease.as_ref().is_some_and(|l| l.expires_at > initial)
    })
    .await;
    assert_eq!(job.status, JobStatus::Leased);
    drop(tx);
    let job = wait_job(&controller, |j| j.status == JobStatus::Succeeded).await;
    assert_eq!(job.event_count, 9);
    assert!(
        job.events
            .iter()
            .enumerate()
            .all(|(i, e)| e.seq == i as u64)
    );
    task.abort();
    let _ = task.await;
}

async fn fill_blocked_channel(plugin: &Plugin) {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let sent = plugin.sent.load(Ordering::SeqCst);
            let started = plugin.started.load(Ordering::SeqCst);
            if sent >= 64 && started == sent + 1 {
                for _ in 0..100 {
                    tokio::task::yield_now().await;
                }
                if plugin.sent.load(Ordering::SeqCst) == sent
                    && plugin.started.load(Ordering::SeqCst) == started
                {
                    return;
                }
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn parent_cancellation_with_streaming_plugin_acknowledges_stop() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let (worker, controller, plugin, tx) = worker_setup(&path, clock, 1);
    enqueue(&controller).await;
    let cancel = CancellationToken::new();
    let parent = cancel.clone();
    let task = tokio::spawn(async move { worker.run(parent).await });
    wait_job(&controller, |j| {
        j.status == JobStatus::Leased && j.event_count >= 1
    })
    .await;
    let lock = noko_distributed::store::StoreLock::new(&path.join("jobs"), Default::default());
    let guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
    tx.send(0).unwrap();
    fill_blocked_channel(&plugin).await;
    cancel.cancel();
    drop(guard);
    tokio::time::timeout(Duration::from_secs(10), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let job = controller.list_jobs().await.unwrap().remove(0);
    assert_eq!(job.status, JobStatus::Cancelled);
    assert!(job.stopped_at.is_some());
}

#[tokio::test]
async fn controller_cancellation_with_trailing_event_acknowledges_stop() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let (worker, controller, _, tx) = worker_setup(&path, clock.clone(), 2);
    enqueue(&controller).await;
    let cancel = CancellationToken::new();
    let parent = cancel.clone();
    let task = tokio::spawn(async move { worker.run(parent).await });
    wait_job(&controller, |j| {
        j.status == JobStatus::Leased && j.event_count >= 1
    })
    .await;
    controller.cancel("s/job").await.unwrap();
    tx.send(1).unwrap();
    let job = wait_job(&controller, |j| j.stopped_at.is_some()).await;
    assert_eq!(job.status, JobStatus::Cancelled);
    assert!(!task.is_finished(), "stale lease must not end the worker");
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn controller_cancellation_with_streaming_plugin_acknowledges_stop() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let (worker, controller, plugin, tx) = worker_setup(&path, clock, 1);
    enqueue(&controller).await;
    let cancel = CancellationToken::new();
    let parent = cancel.clone();
    let task = tokio::spawn(async move { worker.run(parent).await });
    wait_job(&controller, |j| {
        j.status == JobStatus::Leased && j.event_count >= 1
    })
    .await;
    let lock = noko_distributed::store::StoreLock::new(&path.join("jobs"), Default::default());
    let guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
    tx.send(0).unwrap();
    fill_blocked_channel(&plugin).await;
    let cancel_controller = controller.clone();
    let cancellation = tokio::spawn(async move { cancel_controller.cancel("s/job").await });
    tokio::task::yield_now().await;
    drop(guard);
    cancellation.await.unwrap().unwrap();
    let job = wait_job(&controller, |j| j.stopped_at.is_some()).await;
    assert_eq!(job.status, JobStatus::Cancelled);
    assert!(!task.is_finished(), "stale lease must not end the worker");
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn stale_lease_on_one_job_does_not_stop_later_claims() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let (worker, controller, _, tx) = worker_setup(&path, clock.clone(), 2);
    enqueue(&controller).await;
    let cancel = CancellationToken::new();
    let parent = cancel.clone();
    let task = tokio::spawn(async move { worker.run(parent).await });
    wait_job(&controller, |j| {
        j.status == JobStatus::Leased && j.event_count >= 1
    })
    .await;
    controller.cancel("s/job").await.unwrap();
    tx.send(1).unwrap();
    wait_job(&controller, |j| j.stopped_at.is_some()).await;
    controller.enqueue("s/next", JobRequest::Raw(json!({"kind":"plugin", "pluginId":"noko/read", "workspace":"work", "operationId":"two"}))).await.unwrap();
    tx.send(2).unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while !controller
            .list_jobs()
            .await
            .unwrap()
            .iter()
            .any(|j| j.id == "s/next" && j.status == JobStatus::Succeeded)
        {
            assert!(!task.is_finished(), "worker ended after a stale lease");
            // Wake the idle claim loop, which sleeps on the injected clock.
            clock.advance(Duration::from_millis(100));
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}
