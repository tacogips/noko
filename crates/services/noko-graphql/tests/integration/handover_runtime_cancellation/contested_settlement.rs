use super::*;
use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::Duration,
};

struct TestRoot(std::path::PathBuf);

impl Drop for TestRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn contested(terminal_first: bool) {
    let root = fixture::test_root();
    let _root_cleanup = TestRoot(root.clone());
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
    let _cancel_on_drop = cleanup.clone().drop_guard();
    let run_cancel = cleanup.clone();
    let task_store = store.clone();
    let task_binding = binding.clone();
    let clock = Arc::new(FakeClock::new(fixture::now()));
    let task_clock = clock.clone();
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
                task_clock,
                &driver,
                run_cancel,
                zeroize::Zeroizing::new(token),
            )
            .await
    });
    wait_for_driver(&ready, &mut running).await;

    let (entered_tx, entered_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let (contended_tx, contended_rx) = mpsc::channel();
    let delivery;
    if terminal_first {
        host.observe_next_terminal_settlement(binding.clone(), move || {
            entered_tx.send(()).unwrap();
            release_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        })
        .unwrap();
        finish.notify_one();
        entered_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        host.observe_next_contention(binding.clone(), move || contended_tx.send(()).unwrap())
            .unwrap();
        let task_schema = schema.clone();
        delivery = tokio::spawn(async move {
            task_schema
                .execute(request())
                .await
                .data
                .into_json()
                .unwrap()
        });
    } else {
        let task_host = host.clone();
        let task_binding = binding.clone();
        let task_root = root.clone();
        let task_store = store.clone();
        delivery = tokio::task::spawn_blocking(move || {
            let mut callback = |expected: Option<&HandoverRuntimeBinding>| {
                assert_eq!(expected, Some(&task_binding));
                entered_tx.send(()).unwrap();
                release_rx.recv_timeout(Duration::from_secs(5)).unwrap();
                task_store
                    .immediate_transaction(|tx| {
                        noko_work::workstore::request::request(
                            tx,
                            noko_work::workstore::request::RequestInput {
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
                        Ok(())
                    })
                    .unwrap();
                Ok(Some((
                    task_binding.clone(),
                    "request".into(),
                    fixture::now(),
                )))
            };
            let result = task_host.request_with_delivery(
                &fixture::actor(),
                "task",
                &task_root,
                &mut callback,
            );
            json!({"result": result.is_ok()})
        });
        entered_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        host.observe_next_contention(binding.clone(), move || contended_tx.send(()).unwrap())
            .unwrap();
        finish.notify_one();
    }
    contended_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    release_tx.send(()).unwrap();
    let response = tokio::time::timeout(Duration::from_secs(5), delivery)
        .await
        .unwrap()
        .unwrap();
    let snapshot = tokio::time::timeout(Duration::from_secs(5), running)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    if terminal_first {
        assert_eq!(
            response["requestTaskHandover"]["errors"][0]["code"],
            "conflict"
        );
        assert!(!signalled.load(Ordering::SeqCst));
        assert_eq!(snapshot.status, noko_session::SessionStatus::Completed);
    } else {
        assert_eq!(response["result"], true);
        assert_eq!(snapshot.status, noko_session::SessionStatus::Cancelled);
    }
    assert_eq!(
        host.verify_report(&fixture::actor(), &binding, &snapshot),
        Ok(())
    );
    drop(schema);
    drop(store);
    let reopened = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    assert_eq!(reopened.load(&snapshot.session_id).unwrap(), snapshot);
    let rows: (i64, i64) = reopened.transaction(|tx| Ok(tx.connection().query_row(
        "SELECT (SELECT count(*) FROM work_handover_requests), (SELECT count(*) FROM work_cancellations WHERE pending=1)", [], |r| Ok((r.get(0)?, r.get(1)?))
    ).unwrap())).unwrap();
    assert_eq!(rows, (1, 1));
    drop(reopened);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn contested_terminal_settlement_holds_gate_before_delivery() {
    contested(true).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn contested_delivery_holds_gate_before_terminal_settlement() {
    contested(false).await;
}
