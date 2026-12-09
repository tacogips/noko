use std::{sync::Arc, time::Duration};

use noko_distributed::{
    controller::FileJobController,
    model::{JobRequest, JobStatus, NodeRequest},
    worker::{WorkerEvent, WorkerEventSender, WorkerExecutor, WorkerLoop, WorkerNodeExecutor},
};
use noko_fsafe::Root;
use noko_session::contracts::{AdapterFuture, NodeOutcome};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

struct EventAdapter;
impl WorkerNodeExecutor for EventAdapter {
    fn execute_node<'a>(
        &'a self,
        _: &'a Root,
        _: &'a NodeRequest,
        _: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
    fn execute_raw<'a>(
        &'a self,
        _: &'a Root,
        _: &'a Value,
        _: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
    fn execute_raw_with_events<'a>(
        &'a self,
        _: &'a Root,
        _: &'a Value,
        _: CancellationToken,
        events: Option<WorkerEventSender>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let sender = events.unwrap();
            for index in 0..40 {
                sender
                    .send(WorkerEvent {
                        kind: "adapter.progress".into(),
                        payload: json!(index),
                    })
                    .await
                    .unwrap();
            }
            Ok(NodeOutcome {
                output: json!("done"),
            })
        })
    }
}

#[tokio::test]
async fn worker_relays_adapter_events_before_completing() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(FileJobController::open(
        path.join("jobs.json"),
        clock.clone(),
        Default::default(),
    ));
    controller
        .enqueue("session/execution", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let executor = WorkerExecutor {
        node_executor: Some(Arc::new(EventAdapter)),
        ..Default::default()
    };
    let worker = WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&path).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: Duration::from_secs(3),
    };
    let cancel = CancellationToken::new();
    let run = worker.run(cancel.clone());
    tokio::pin!(run);
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("worker stopped: {result:?}"),
                () = tokio::time::sleep(Duration::from_millis(10)) => {
                    let jobs = controller.list_jobs().await.unwrap();
                    if jobs[0].status == JobStatus::Succeeded { break; }
                }
            }
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    run.await.unwrap();
    let job = controller.list_jobs().await.unwrap().remove(0);
    assert_eq!(job.event_count, 41);
    for (index, event) in job.events.iter().skip(1).enumerate() {
        assert_eq!(event.seq, index as u64 + 1);
        assert_eq!(event.kind, "adapter.progress");
        assert_eq!(event.payload, json!(index));
    }
}

struct StreamingPlugin(std::sync::atomic::AtomicUsize);
impl noko_session::contracts::PluginResolver for StreamingPlugin {
    fn resolve(
        &self,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> Result<noko_session::contracts::PluginAction, noko_session::contracts::PluginError> {
        Ok(noko_session::contracts::PluginAction {
            target: target.clone(),
        })
    }
}
impl noko_session::contracts::PluginExecutor for StreamingPlugin {
    fn execute<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        _: &'a noko_session::contracts::PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!("done"),
            })
        })
    }
    fn execute_with_events<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        _: &'a noko_session::contracts::PluginExecutionRequest,
        events: Option<Arc<dyn noko_session::contracts::PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            for index in 0..40 {
                events
                    .as_ref()
                    .unwrap()
                    .emit(noko_session::contracts::PluginExecutionEvent {
                        kind: "plugin.progress".into(),
                        payload: json!(index),
                    })
                    .await?;
            }
            Ok(NodeOutcome {
                output: json!("done"),
            })
        })
    }
}

#[tokio::test]
async fn plugin_events_relay_and_denial_emits_none() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    std::fs::create_dir(path.join("work")).unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(FileJobController::open(
        path.join("jobs.json"),
        clock.clone(),
        Default::default(),
    ));
    let raw = |id: &str| {
        JobRequest::Raw(
            json!({"kind":"plugin", "pluginId":id, "workspace":"work", "operationId":"one"}),
        )
    };
    controller
        .enqueue("session/allowed", raw("noko/read"))
        .await
        .unwrap();
    controller
        .enqueue("session/denied", raw("noko/other"))
        .await
        .unwrap();
    let plugin = Arc::new(StreamingPlugin(std::sync::atomic::AtomicUsize::new(0)));
    let id = noko_workflow::model::PluginId::new("noko/read").unwrap();
    let mut executor = WorkerExecutor::default();
    executor.allowed_plugins.insert(id.clone());
    executor.catalog.allowed.insert(id);
    executor.resolver = Some(plugin.clone());
    executor.executor = Some(plugin.clone());
    let worker = WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(executor),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&path).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity: 1,
        lease_duration: Duration::from_secs(3),
    };
    let cancel = CancellationToken::new();
    let run = worker.run(cancel.clone());
    tokio::pin!(run);
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("worker stopped: {result:?}"),
                () = tokio::time::sleep(Duration::from_millis(10)) => {
                    if controller.list_jobs().await.unwrap().iter().all(|job| job.status.is_terminal()) { break; }
                }
            }
        }
    }).await.unwrap();
    cancel.cancel();
    run.await.unwrap();
    let jobs = controller.list_jobs().await.unwrap();
    let allowed = jobs.iter().find(|job| job.id == "session/allowed").unwrap();
    assert_eq!(allowed.status, JobStatus::Succeeded);
    assert_eq!(allowed.event_count, 41);
    for (index, event) in allowed.events.iter().skip(1).enumerate() {
        assert_eq!(event.seq, index as u64 + 1);
        assert_eq!(event.kind, "plugin.progress");
        assert_eq!(event.payload, json!(index));
    }
    let denied = jobs.iter().find(|job| job.id == "session/denied").unwrap();
    assert_eq!(denied.status, JobStatus::Failed);
    assert_eq!(denied.event_count, 1);
    assert_eq!(plugin.0.load(std::sync::atomic::Ordering::SeqCst), 1);
}
