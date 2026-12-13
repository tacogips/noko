use super::*;
use noko_clock::{Clock, InstantUtc};
use noko_graphql::handover::RuntimeEvidencePublisher;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{ExecutionId, SessionSnapshot, StepExecution};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use std::{
    future::Future,
    pin::Pin,
    sync::{Barrier, mpsc},
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

struct BlockingClock {
    entered: Arc<Barrier>,
    release: Arc<Barrier>,
}
impl Clock for BlockingClock {
    fn now(&self) -> InstantUtc {
        self.entered.wait();
        self.release.wait();
        "2026-12-01T04:00:02Z".parse().unwrap()
    }
    fn sleep(&self, _: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
    fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
}
struct Driver {
    ready: Arc<Notify>,
    release: Arc<Notify>,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.ready.notify_one();
            cancel.cancelled().await;
            self.release.notified().await;
            Err(StepFailure::from("cancelled".to_owned()))
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}

async fn contested(reconcile_first: bool) {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    let (schema, host) = fixture::mount_runtime_authority(&root, store.clone());
    let takeover = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId fence heartbeatToken errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    let take = &takeover["takeoverTask"];
    assert_eq!(take["errors"], json!([]));
    let token = base64::Engine::decode(
        &base64::engine::general_purpose::URL_SAFE_NO_PAD,
        take["heartbeatToken"].as_str().unwrap(),
    )
    .unwrap();
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: take["attemptId"].as_str().unwrap().into(),
        session_id: take["sessionId"].as_str().unwrap().into(),
        fence: take["fence"].as_u64().unwrap(),
        host_id: "host".into(),
    };
    store
        .immediate_transaction(|tx| {
            launch::mark_node_started(tx, &binding.session_id, fixture::now()).unwrap();
            Ok(())
        })
        .unwrap();
    let capability = host.register(binding.clone()).unwrap();
    let ready = Arc::new(Notify::new());
    let release_runner = Arc::new(Notify::new());
    let driver = Driver {
        ready: ready.clone(),
        release: release_runner.clone(),
    };
    let task_binding = binding.clone();
    let task_store = store.clone();
    let cleanup = CancellationToken::new();
    let task_cancel = cleanup.clone();
    let running = tokio::spawn(async move {
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let request = PreflightRequest {
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(
                    json!({"id":"workflow", "nodes":[{"id":"n", "kind":"agent"}]}),
                )
                .unwrap(),
            )
            .unwrap(),
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        RuntimeEvidencePublisher::new(capability, task_binding, task_store)
            .run_suspendable(
                &WorkflowRunner::default(),
                request,
                &context,
                Arc::new(FakeClock::new(fixture::now())),
                &driver,
                task_cancel,
                zeroize::Zeroizing::new(token),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(10), ready.notified())
        .await
        .unwrap();
    store
        .immediate_transaction(|tx| {
            request::request(
                tx,
                request::RequestInput {
                    request_id: "request",
                    task_id: "task",
                    reason: "handover",
                    immediate: true,
                    target: None,
                    sinks: &[],
                    requested_at: fixture::now(),
                },
            )
            .unwrap();
            tx.connection()
                .execute(
                    "UPDATE work_leases SET expires_at=?1 WHERE session_id=?2",
                    params!["2026-12-01T04:00:01+00:00", &binding.session_id],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let entered = Arc::new(Barrier::new(2));
    let release = Arc::new(Barrier::new(2));
    let clock: Arc<dyn Clock> = if reconcile_first {
        Arc::new(BlockingClock {
            entered: entered.clone(),
            release: release.clone(),
        })
    } else {
        Arc::new(FakeClock::new("2026-12-01T04:00:02Z".parse().unwrap()))
    };
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        host.clone(),
        clock,
        NonZeroUsize::new(1).unwrap(),
    ));
    let (contended_tx, contended_rx) = mpsc::channel();
    let (started_tx, started_rx) = mpsc::channel();
    let reconcile = |provider: Arc<HostTaskHandoverProvider>, binding: HandoverRuntimeBinding| {
        tokio::spawn(async move {
            provider
                .reconcile_expired_owner(&fixture::actor(), binding, "request".into())
                .await
        })
    };
    let deliver = |host: Arc<RuntimeHandoverHost>,
                   binding: HandoverRuntimeBinding,
                   root: std::path::PathBuf,
                   entered: Arc<Barrier>,
                   release: Arc<Barrier>,
                   hold: bool| {
        tokio::task::spawn_blocking(move || {
            let mut callback = |expected: Option<&HandoverRuntimeBinding>| {
                assert_eq!(expected, Some(&binding));
                if hold {
                    entered.wait();
                    release.wait();
                }
                Ok(Some((binding.clone(), "request".into(), fixture::now())))
            };
            started_tx.send(()).unwrap();
            host.request_with_delivery(&fixture::actor(), "task", &root, &mut callback)
        })
    };
    if reconcile_first {
        let reconciliation = reconcile(provider.clone(), binding.clone());
        entered.wait();
        host.observe_next_contention(binding.clone(), move || contended_tx.send(()).unwrap())
            .unwrap();
        let delivery = deliver(
            host.clone(),
            binding.clone(),
            root.clone(),
            entered.clone(),
            release.clone(),
            false,
        );
        started_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        contended_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        release.wait();
        assert_eq!(reconciliation.await.unwrap().unwrap(), binding.fence + 1);
        assert!(delivery.await.unwrap().is_err());
        assert!(
            host.confirm_cancellation(&fixture::actor(), &binding)
                .is_err()
        );
        assert!(!cleanup.is_cancelled());
        cleanup.cancel();
    } else {
        let delivery = deliver(
            host.clone(),
            binding.clone(),
            root.clone(),
            entered.clone(),
            release.clone(),
            true,
        );
        started_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        entered.wait();
        host.observe_next_contention(binding.clone(), move || contended_tx.send(()).unwrap())
            .unwrap();
        let reconciliation = reconcile(provider.clone(), binding.clone());
        contended_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        release.wait();
        assert!(delivery.await.unwrap().is_ok());
        assert!(cleanup.is_cancelled());
        assert_eq!(
            host.confirm_cancellation(&fixture::actor(), &binding),
            Ok(())
        );
        let result = reconciliation.await.unwrap();
        assert_eq!(result.unwrap(), binding.fence + 1);
    }
    release_runner.notify_one();
    let _ = tokio::time::timeout(Duration::from_secs(10), running)
        .await
        .unwrap();
    let durable = store.transaction(|tx| Ok(tx.connection().query_row("SELECT c.pending,c.pending_handover,r.consumed,l.state,l.fence FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_leases l ON l.session_id=c.session_id WHERE c.session_id=?1 AND r.id='request'", params![&binding.session_id], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?, row.get::<_, String>(3)?, row.get::<_, i64>(4)?))).unwrap())).unwrap();
    assert_eq!(
        durable,
        (
            0,
            0,
            1,
            "fenced".into(),
            i64::try_from(binding.fence).unwrap()
        )
    );
    drop(provider);
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn registered_reconciliation_before_delivery_never_signals() {
    contested(true).await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn registered_delivery_before_reconciliation_serializes() {
    contested(false).await;
}
