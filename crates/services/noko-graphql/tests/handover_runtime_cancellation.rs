#![cfg(unix)]

#[cfg(feature = "test-hooks")]
#[path = "handover_runtime_cancellation/contested_settlement.rs"]
mod contested_settlement;

#[path = "handover_runtime_cancellation/retired_recovery.rs"]
mod retired_recovery;

#[path = "handover_disk.rs"]
mod fixture;

use std::{future::Future, pin::Pin, sync::Arc};

use async_graphql::Request;
use noko_clock::FakeClock;
use noko_graphql::handover::{HandoverHost, HandoverRuntimeBinding, RuntimeEvidencePublisher};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{ExecutionId, SessionSnapshot, SessionStore, StepExecution};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

struct WaitingDriver(Arc<Notify>);
impl StepExecutionDriver for WaitingDriver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.0.notify_one();
            cancel.cancelled().await;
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

async fn wait_for_driver<T: std::fmt::Debug>(
    ready: &Notify,
    running: &mut tokio::task::JoinHandle<T>,
) {
    tokio::select! {
        result = running => panic!("runner exited before driver dispatch: {result:?}"),
        result = tokio::time::timeout(std::time::Duration::from_secs(5), ready.notified()) => {
            result.expect("runner did not dispatch the waiting driver");
        }
    }
}

#[tokio::test]
async fn committed_request_replay_signals_real_runner() {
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
            noko_work::workstore::launch::mark_node_started(
                tx,
                &binding.session_id,
                fixture::now(),
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
    let capability = host.register(binding.clone()).unwrap();
    let request = || {
        Request::new("mutation { requestTaskHandover(input: {taskId: \"task\", reason: \"handover\", immediate: true}) { requestId errors { code } } }").data(fixture::actor())
    };
    let first = schema.execute(request()).await.data.into_json().unwrap();
    assert_eq!(
        first["requestTaskHandover"]["errors"][0]["code"],
        "conflict"
    );
    let ready = Arc::new(Notify::new());
    let task_ready = ready.clone();
    let task_store = store.clone();
    let task_binding = binding.clone();
    let mut running = tokio::spawn(async move {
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
                &WaitingDriver(task_ready),
                CancellationToken::new(),
                zeroize::Zeroizing::new(token),
            )
            .await
    });
    wait_for_driver(&ready, &mut running).await;
    let request_id: String = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT id FROM work_handover_requests", [], |row| {
                    row.get(0)
                })
                .unwrap())
        })
        .unwrap();
    let admission = noko_work::workstore::request::committed_immediate_cancellation(
        &root,
        noko_work::workstore::request::CancellationAdmission {
            request_id: &request_id,
            task_id: &binding.task_id,
            attempt_id: &binding.attempt_id,
            session_id: &binding.session_id,
            host_id: &binding.host_id,
            fence: binding.fence,
            now: fixture::now(),
        },
    );
    assert!(
        matches!(admission, Ok(Some(_))),
        "admission failed: {admission:?}"
    );
    let delivered = schema.execute(request()).await.data.into_json().unwrap();
    assert_eq!(delivered["requestTaskHandover"]["errors"], json!([]));
    let outcome = tokio::time::timeout(std::time::Duration::from_secs(5), running)
        .await
        .unwrap()
        .unwrap();
    let snapshot = outcome.unwrap();
    assert_eq!(
        host.verify_report(&fixture::actor(), &binding, &snapshot),
        Ok(())
    );
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

struct ControlledDriver {
    ready: Arc<Notify>,
    finish: Arc<Notify>,
    signalled: Arc<std::sync::atomic::AtomicBool>,
}
impl StepExecutionDriver for ControlledDriver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.ready.notify_one();
            tokio::select! {
                () = cancel.cancelled() => {
                    self.signalled.store(true, std::sync::atomic::Ordering::SeqCst);
                    Err(StepFailure::from("cancelled".to_owned()))
                }
                () = self.finish.notified() => Ok(StagedStepOutput { accepted_output: json!({}), pending_route_publication: json!({}) }),
            }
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

async fn run_controlled_case(case: &str) {
    use std::sync::atomic::{AtomicBool, Ordering};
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
            noko_work::workstore::launch::mark_node_started(
                tx,
                &binding.session_id,
                fixture::now(),
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
    let capability = host.register(binding.clone()).unwrap();
    let request = || {
        Request::new("mutation { requestTaskHandover(input: {taskId: \"task\", reason: \"handover\", immediate: true}) { requestId errors { code } } }").data(fixture::actor())
    };
    let ready = Arc::new(Notify::new());
    let finish = Arc::new(Notify::new());
    let signalled = Arc::new(AtomicBool::new(false));
    let driver = ControlledDriver {
        ready: ready.clone(),
        finish: finish.clone(),
        signalled: signalled.clone(),
    };
    let cleanup = CancellationToken::new();
    let run_cancel = cleanup.clone();
    let task_store = store.clone();
    let task_binding = binding.clone();
    let mut running = tokio::spawn(async move {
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
                run_cancel,
                zeroize::Zeroizing::new(token),
            )
            .await
    });
    wait_for_driver(&ready, &mut running).await;
    match case {
        "rollback" => {
            store.immediate_transaction(|tx| { tx.connection().execute_batch("CREATE TRIGGER fail_handover BEFORE INSERT ON work_handover_requests BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;").unwrap(); Ok(()) }).unwrap();
            let failed = schema.execute(request()).await.data.into_json().unwrap();
            assert_ne!(failed["requestTaskHandover"]["errors"], json!([]));
            let counts: (i64, i64) = store.transaction(|tx| Ok(tx.connection().query_row("SELECT (SELECT count(*) FROM work_handover_requests), (SELECT count(*) FROM work_cancellations)", [], |row| Ok((row.get(0)?, row.get(1)?))).unwrap())).unwrap();
            assert_eq!(counts, (0, 0));
            assert!(!signalled.load(Ordering::SeqCst));
            assert!(!running.is_finished());
            store
                .immediate_transaction(|tx| {
                    tx.connection()
                        .execute_batch("DROP TRIGGER fail_handover")
                        .unwrap();
                    Ok(())
                })
                .unwrap();
            let delivered = schema.execute(request()).await.data.into_json().unwrap();
            assert_eq!(delivered["requestTaskHandover"]["errors"], json!([]));
            let snapshot = tokio::time::timeout(std::time::Duration::from_secs(5), running)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            assert!(signalled.load(Ordering::SeqCst));
            assert_eq!(
                host.verify_report(&fixture::actor(), &binding, &snapshot),
                Ok(())
            );
        }
        "retire" => {
            host.retire(&binding).unwrap();
            let rejected = schema.execute(request()).await.data.into_json().unwrap();
            assert_ne!(rejected["requestTaskHandover"]["errors"], json!([]));
            assert!(!signalled.load(Ordering::SeqCst));
            assert!(!running.is_finished());
            cleanup.cancel();
            let outcome = tokio::time::timeout(std::time::Duration::from_secs(5), running)
                .await
                .unwrap()
                .unwrap();
            assert!(matches!(
                outcome,
                Err(noko_graphql::handover::RuntimePublisherError::Runner(
                    noko_runner::runner::execution::SequentialRunError::Store(
                        noko_session::StoreError::CancellationPending
                    )
                ))
            ));
        }
        "terminal-first" => {
            finish.notify_one();
            let snapshot = tokio::time::timeout(std::time::Duration::from_secs(5), running)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            assert_eq!(snapshot.status, noko_session::SessionStatus::Completed);
            let rejected = schema.execute(request()).await.data.into_json().unwrap();
            assert_ne!(rejected["requestTaskHandover"]["errors"], json!([]));
            assert!(!signalled.load(Ordering::SeqCst));
            assert_eq!(store.load(&snapshot.session_id).unwrap(), snapshot);
            assert!(
                host.deliver_cancellation(
                    &fixture::actor(),
                    &binding,
                    "new-request-after-settlement",
                    &root,
                    fixture::now()
                )
                .is_err()
            );
            assert_eq!(
                host.verify_report(&fixture::actor(), &binding, &snapshot),
                Ok(())
            );
        }
        "delivery-first" => {
            let delivered = schema.execute(request()).await.data.into_json().unwrap();
            assert_eq!(delivered["requestTaskHandover"]["errors"], json!([]));
            let snapshot = tokio::time::timeout(std::time::Duration::from_secs(5), running)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            assert!(signalled.load(Ordering::SeqCst));
            assert_eq!(snapshot.status, noko_session::SessionStatus::Cancelled);
            assert_eq!(store.load(&snapshot.session_id).unwrap(), snapshot);
            assert_eq!(
                host.verify_report(&fixture::actor(), &binding, &snapshot),
                Ok(())
            );
        }
        _ => unreachable!(),
    }
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn failed_request_commit_never_signals_and_retry_delivers() {
    run_controlled_case("rollback").await;
}
#[tokio::test]
async fn retired_live_binding_rejects_delivery() {
    run_controlled_case("retire").await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn terminal_settlement_before_delivery_rejects_cancellation() {
    run_controlled_case("terminal-first").await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn delivery_before_terminal_settlement_cancels_runner() {
    run_controlled_case("delivery-first").await;
}
