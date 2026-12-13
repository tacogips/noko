use super::*;
use noko_graphql::handover::HostTaskHandoverProvider;
use noko_sqlitex::turso::params;
use noko_work::workstore::{launch, request};
use std::{
    num::NonZeroUsize,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

fn assert_lease_not_expired(
    store: &noko_store_sqlite::SqliteStore,
    binding: &HandoverRuntimeBinding,
    request_id: &str,
) {
    store.immediate_transaction(|tx| {
        let result = noko_work::workstore::orphan::reconcile_expired_owner(
            tx,
            noko_work::workstore::orphan::ReconcileExpiredOwner {
                request_id,
                task_id: &binding.task_id,
                attempt_id: &binding.attempt_id,
                session_id: &binding.session_id,
                host_id: &binding.host_id,
                fence: binding.fence,
                now: fixture::now(),
            },
        );
        assert!(matches!(result, Err(noko_work::error::WorkStoreError::Backend(message)) if message == "lease has not expired"));
        Ok(())
    }).unwrap();
}

async fn retired_case(commit_before_retire: bool) {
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
    if commit_before_retire {
        // GraphQL delivers immediately for a registered binding, so commit directly to exercise retirement before delivery.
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
                Ok(())
            })
            .unwrap();
    }
    host.retire(&binding).unwrap();
    if !commit_before_retire {
        let rejected = schema.execute(request()).await.data.into_json().unwrap();
        assert_eq!(
            rejected["requestTaskHandover"]["errors"][0]["code"],
            "unauthorized"
        );
    }
    assert!(!signalled.load(Ordering::SeqCst));
    assert!(!running.is_finished());
    let (request_id, pending): (String, (i64, i64, i64)) = store.transaction(|tx| {
        let id = tx.connection().query_row("SELECT id FROM work_handover_requests WHERE session_id=?1", params![&binding.session_id], |r| r.get(0)).unwrap();
        let state = tx.connection().query_row("SELECT c.pending,c.pending_handover,r.consumed FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id WHERE c.session_id=?1", params![&binding.session_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
        Ok((id,state))
    }).unwrap();
    assert_eq!(pending, (1, 1, 0));
    finish.notify_one();
    let outcome = tokio::time::timeout(Duration::from_secs(5), running)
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
    let snapshot = store
        .load(&noko_session::model::SessionId::new(binding.session_id.clone()).unwrap())
        .unwrap();
    assert_eq!(snapshot.status, noko_session::SessionStatus::Running);
    let conflict = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    assert_eq!(conflict["takeoverTask"]["errors"][0]["code"], "conflict");
    store
        .transaction(|tx| {
            assert!(matches!(
                launch::mark_node_started(tx, &binding.session_id, fixture::now()),
                Err(noko_work::error::WorkStoreError::CancellationPending)
            ));
            Ok(())
        })
        .unwrap();
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE work_leases SET expires_at=?1 WHERE session_id=?2",
                    params!["2026-12-01T04:00:01+00:00", &binding.session_id],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let provider = HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        host.clone(),
        clock.clone(),
        NonZeroUsize::new(1).unwrap(),
    );
    assert_lease_not_expired(&store, &binding, &request_id);
    assert_eq!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id.clone())
            .await,
        Err(noko_graphql::handover::HandoverErrorCode::Internal)
    );
    clock.advance(Duration::from_secs(2));
    assert_eq!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id.clone())
            .await
            .unwrap(),
        binding.fence + 1
    );
    assert!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id)
            .await
            .is_err()
    );
    drop(provider);
    drop(schema);
    drop(store);
    let reopened = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let durable = reopened.transaction(|tx| Ok(tx.connection().query_row("SELECT c.pending,c.pending_handover,r.consumed,l.state,(SELECT count(*) FROM work_evidence WHERE id=?2),(SELECT count(*) FROM work_handovers) FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_leases l ON l.session_id=c.session_id WHERE c.session_id=?1", params![&binding.session_id, &format!("evidence-{}-owner-loss", binding.attempt_id)], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?,r.get::<_, i64>(2)?,r.get::<_, String>(3)?,r.get::<_, i64>(4)?,r.get::<_, i64>(5)?))).unwrap())).unwrap();
    assert_eq!(durable, (0, 0, 1, "fenced".into(), 1, 1));
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn retired_runtime_with_committed_cancellation_retains_custody_until_expired_owner_recovery()
{
    retired_case(false).await;
}

#[tokio::test]
async fn retired_runtime_with_committed_cancellation_after_commit_before_retire() {
    retired_case(true).await;
}

#[tokio::test]
async fn unavailable_runtime_committed_cancellation_is_fail_closed() {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    let (schema, host) = fixture::mount_runtime_authority(&root, store.clone());
    let takeover = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId fence errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    let take = &takeover["takeoverTask"];
    assert_eq!(take["errors"], json!([]));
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
            let source = noko_session::model::SessionId::new("source-session").unwrap();
            let mut snapshot = noko_store_sqlite::session::load(tx, &source).unwrap();
            let id = noko_session::model::SessionId::new(binding.session_id.clone()).unwrap();
            snapshot.session_id = id.clone();
            snapshot.root_session_id = id;
            snapshot.status = noko_session::SessionStatus::Running;
            noko_store_sqlite::session::save(tx, &snapshot).unwrap();
            tx.connection()
                .execute(
                    "UPDATE work_leases SET expires_at=?1 WHERE session_id=?2",
                    params!["2026-12-01T04:00:01+00:00", &binding.session_id],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let result = schema.execute(Request::new("mutation { requestTaskHandover(input: {taskId: \"task\", reason: \"handover\", immediate: true}) { requestId errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    assert_eq!(
        result["requestTaskHandover"]["errors"][0]["code"],
        "conflict"
    );
    let (request_id, pending): (String, (i64, i64)) = store
        .transaction(|tx| {
            let id = tx
                .connection()
                .query_row(
                    "SELECT id FROM work_handover_requests WHERE session_id=?1",
                    params![&binding.session_id],
                    |r| r.get(0),
                )
                .unwrap();
            let flags = tx
                .connection()
                .query_row(
                    "SELECT pending,pending_handover FROM work_cancellations WHERE session_id=?1",
                    params![&binding.session_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert!(matches!(
                launch::mark_node_started(tx, &binding.session_id, fixture::now()),
                Err(noko_work::error::WorkStoreError::CancellationPending)
            ));
            Ok((id, flags))
        })
        .unwrap();
    assert_eq!(pending, (1, 1));
    let session_id = noko_session::model::SessionId::new(binding.session_id.clone()).unwrap();
    let mut terminal = store.load(&session_id).unwrap();
    terminal.status = noko_session::SessionStatus::Completed;
    assert!(matches!(
        store.save(&terminal),
        Err(noko_session::StoreError::CancellationPending)
    ));
    assert_eq!(
        store.load(&session_id).unwrap().status,
        noko_session::SessionStatus::Running
    );
    let conflict = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    assert_eq!(conflict["takeoverTask"]["errors"][0]["code"], "conflict");
    let clock = Arc::new(FakeClock::new(fixture::now()));
    let provider = HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        host,
        clock.clone(),
        NonZeroUsize::new(1).unwrap(),
    );
    assert_lease_not_expired(&store, &binding, &request_id);
    assert_eq!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id.clone())
            .await,
        Err(noko_graphql::handover::HandoverErrorCode::Internal)
    );
    clock.advance(Duration::from_secs(2));
    assert_eq!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id.clone())
            .await
            .unwrap(),
        binding.fence + 1
    );
    assert!(
        provider
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), request_id)
            .await
            .is_err()
    );
    drop(provider);
    drop(schema);
    drop(store);
    let reopened = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let durable = reopened.transaction(|tx| Ok(tx.connection().query_row("SELECT c.pending,c.pending_handover,r.consumed,l.state,(SELECT count(*) FROM work_evidence WHERE id=?2),(SELECT count(*) FROM work_handovers) FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_leases l ON l.session_id=c.session_id WHERE c.session_id=?1", params![&binding.session_id, &format!("evidence-{}-owner-loss", binding.attempt_id)], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?,r.get::<_, i64>(2)?,r.get::<_, String>(3)?,r.get::<_, i64>(4)?,r.get::<_, i64>(5)?))).unwrap())).unwrap();
    assert_eq!(durable, (0, 0, 1, "fenced".into(), 1, 1));
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
