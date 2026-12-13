#![cfg(unix)]

#[path = "handover_disk.rs"]
mod fixture;

#[path = "handover_owner_loss/race.rs"]
mod race;

#[path = "handover_owner_loss/absent_reservation.rs"]
mod absent_reservation;

use noko_sqlitex::turso::params;
use std::{num::NonZeroUsize, sync::Arc};

use async_graphql::Request;
use noko_clock::FakeClock;
use noko_graphql::handover::{
    HandoverErrorCode, HandoverHost, HandoverPlacement, HandoverPrincipalPolicy,
    HandoverRuntimeBinding, HostTaskHandoverProvider, RuntimeHandoverHost,
};
use noko_session::model::{SessionId, SessionStatus};
use noko_store_sqlite::SqliteStore;
use noko_work::workstore::{launch, request};
use serde_json::json;

#[tokio::test]
async fn authenticated_expired_owner_reconciliation_survives_reopen() {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    let (schema, host) = fixture::mount_runtime_authority(&root, store.clone());
    let result = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId fence errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    let take = &result["takeoverTask"];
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
            let source = SessionId::new("source-session").unwrap();
            let mut snapshot = noko_store_sqlite::session::load(tx, &source).unwrap();
            let session_id = SessionId::new(binding.session_id.clone()).unwrap();
            snapshot.session_id = session_id.clone();
            snapshot.root_session_id = session_id;
            snapshot.status = SessionStatus::Running;
            noko_store_sqlite::session::save(tx, &snapshot).unwrap();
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
                    params![fixture::now().to_rfc3339().as_str(), &binding.session_id],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let provider = |now| {
        HostTaskHandoverProvider::new(
            root.clone(),
            store.clone(),
            host.clone(),
            Arc::new(FakeClock::new(now)),
            NonZeroUsize::new(1).unwrap(),
        )
    };
    // A lease is live strictly before `expires_at` (`fixture::now()` above).
    let before_expiry = provider("2026-12-01T03:59:59.999Z".parse().unwrap());
    assert!(
        before_expiry
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), "request".into())
            .await
            .is_err()
    );
    let expired = provider("2026-12-01T04:00:01Z".parse().unwrap());
    let mut other_task_actor = fixture::actor();
    other_task_actor.id = "other-task-actor".into();
    let other_task_host = Arc::new(
        RuntimeHandoverHost::new(
            vec![HandoverPrincipalPolicy {
                principal_id: other_task_actor.id.clone(),
                tasks: ["other-task".to_owned()].into_iter().collect(),
                placement: HandoverPlacement {
                    host_id: binding.host_id.clone(),
                    traits: vec!["screen".into()],
                    backend: None,
                    model: None,
                },
            }],
            NonZeroUsize::new(1).unwrap(),
            NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    assert_eq!(
        other_task_host
            .placement(&other_task_actor)
            .unwrap()
            .host_id,
        binding.host_id
    );
    let other_task_provider = HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        other_task_host,
        Arc::new(FakeClock::new("2026-12-01T04:00:01Z".parse().unwrap())),
        NonZeroUsize::new(1).unwrap(),
    );
    assert_eq!(
        other_task_provider
            .reconcile_expired_owner(&other_task_actor, binding.clone(), "request".into())
            .await,
        Err(HandoverErrorCode::Unauthorized)
    );
    let unchanged = store.transaction(|tx| Ok(tx.connection().query_row(
        "SELECT c.pending,c.pending_handover,r.consumed,l.state,l.fence FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_leases l ON l.session_id=c.session_id WHERE c.session_id=?1 AND r.id='request'",
        params![&binding.session_id],
        |row| Ok((row.get::<_, i64>(0)?,row.get::<_, i64>(1)?,row.get::<_, i64>(2)?,row.get::<_, String>(3)?,row.get::<_, i64>(4)?)),
    ).unwrap())).unwrap();
    assert_eq!(
        unchanged,
        (
            1,
            1,
            0,
            "active".into(),
            i64::try_from(binding.fence).unwrap()
        )
    );
    drop(other_task_provider);
    let mut outsider = fixture::actor();
    outsider.id = "outsider".into();
    assert!(
        expired
            .reconcile_expired_owner(&outsider, binding.clone(), "request".into())
            .await
            .is_err()
    );
    for invalid in [
        HandoverRuntimeBinding {
            host_id: "other".into(),
            ..binding.clone()
        },
        HandoverRuntimeBinding {
            attempt_id: "stale".into(),
            ..binding.clone()
        },
        HandoverRuntimeBinding {
            session_id: "stale".into(),
            ..binding.clone()
        },
        HandoverRuntimeBinding {
            fence: binding.fence + 1,
            ..binding.clone()
        },
        HandoverRuntimeBinding {
            task_id: "other".into(),
            ..binding.clone()
        },
    ] {
        assert!(
            expired
                .reconcile_expired_owner(&fixture::actor(), invalid, "request".into())
                .await
                .is_err()
        );
    }
    assert!(
        expired
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), "wrong".into())
            .await
            .is_err()
    );
    let before = store.transaction(|tx| Ok(tx.connection().query_row("SELECT pending,pending_handover,(SELECT consumed FROM work_handover_requests WHERE id='request') FROM work_cancellations WHERE session_id=?1", params![&binding.session_id], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?,r.get::<_, i64>(2)?))).unwrap())).unwrap();
    assert_eq!(before, (1, 1, 0));
    let registered_other = HandoverRuntimeBinding {
        attempt_id: "different-registered-attempt".into(),
        ..binding.clone()
    };
    let _capability = host.register(registered_other.clone()).unwrap();
    assert_eq!(
        expired
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), "request".into())
            .await,
        Err(HandoverErrorCode::Conflict)
    );
    let after_mismatch = store.transaction(|tx| Ok(tx.connection().query_row(
        "SELECT t.fence,l.state,l.fence,c.pending,c.pending_handover,r.consumed FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id JOIN work_cancellations c ON c.session_id=a.session_id JOIN work_handover_requests r ON r.session_id=a.session_id WHERE t.id=?1 AND a.session_id=?2 AND r.id='request'",
        params![&binding.task_id, &binding.session_id],
        |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?, row.get::<_, i64>(2)?, row.get::<_, i64>(3)?, row.get::<_, i64>(4)?, row.get::<_, i64>(5)?)),
    ).unwrap())).unwrap();
    assert_eq!(
        after_mismatch,
        (
            i64::try_from(binding.fence).unwrap(),
            "active".into(),
            i64::try_from(binding.fence).unwrap(),
            1,
            1,
            0
        )
    );
    host.retire(&registered_other).unwrap();
    assert_eq!(
        expired
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), "request".into())
            .await
            .unwrap(),
        binding.fence + 1
    );
    assert!(
        expired
            .reconcile_expired_owner(&fixture::actor(), binding.clone(), "request".into())
            .await
            .is_err()
    );
    drop(before_expiry);
    drop(expired);
    drop(schema);
    drop(store);
    let reopened = SqliteStore::from_database(noko_store_sqlite::schema::open(&root).unwrap());
    let durable = reopened.transaction(|tx| Ok(tx.connection().query_row("SELECT c.pending,c.pending_handover,r.consumed,l.state,(SELECT count(*) FROM work_evidence WHERE id=?2),(SELECT count(*) FROM work_handovers) FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_leases l ON l.session_id=c.session_id WHERE c.session_id=?1", params![&binding.session_id, &format!("evidence-{}-owner-loss", binding.attempt_id)], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?,r.get::<_, i64>(2)?,r.get::<_, String>(3)?,r.get::<_, i64>(4)?,r.get::<_, i64>(5)?))).unwrap())).unwrap();
    assert_eq!(durable, (0, 0, 1, "fenced".into(), 1, 1));
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
