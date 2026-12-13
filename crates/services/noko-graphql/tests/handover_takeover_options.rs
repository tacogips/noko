#![cfg(unix)]

#[path = "handover_disk.rs"]
mod fixture;

use async_graphql::Request;
use noko_graphql::handover::{decode_lease_token, encode_lease_token};
use noko_session::model::{SessionId, SessionStatus};
use noko_sqlitex::turso::params;
use noko_work::workstore::{launch, request};
use serde_json::{Value, json};
use std::sync::Arc;

async fn invoke(input: &str) -> Value {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    let (schema, _) = fixture::mount_runtime_authority(&root, store);
    let response = schema.execute(Request::new(format!("mutation {{ takeoverTask(input: {{{input}}}) {{ hostId attemptId errors {{ code }} }} }}")).data(fixture::actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let result = response.data.into_json().unwrap()["takeoverTask"].clone();
    std::fs::remove_dir_all(root).unwrap();
    result
}

#[tokio::test]
async fn takeover_defaults_host_and_traits_from_placement() {
    let result = invoke("taskId: \"task\", handoverId: \"handover\"").await;
    assert_eq!(result["errors"], json!([]));
    assert!(result["attemptId"].is_string());
}
#[tokio::test]
async fn takeover_payload_reports_host_id() {
    assert_eq!(
        invoke("taskId: \"task\", handoverId: \"handover\"").await["hostId"],
        "host"
    );
}
#[tokio::test]
async fn takeover_rejects_mismatched_principal() {
    assert_eq!(
        invoke("taskId: \"task\", principal: \"other\"").await["errors"][0]["code"],
        "unauthorized"
    );
}
#[tokio::test]
async fn takeover_rejects_mismatched_explicit_host() {
    assert_eq!(
        invoke("taskId: \"task\", hostId: \"other\"").await["errors"][0]["code"],
        "unauthorized"
    );
}
#[tokio::test]
async fn takeover_without_handover_id_uses_latest_sealed() {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    store.immediate_transaction(|tx| {
        let original: String = tx.connection().query_row("SELECT payload_json FROM work_handovers WHERE id='handover'", [], |row| row.get(0)).unwrap();
        let mut older: noko_work::handover::model::HandoverPacket = serde_json::from_str(&original).unwrap();
        older.properties.insert("id".into(), json!("z-older"));
        older.properties.insert("createdAt".into(), json!("2026-11-30T04:00:00.000Z"));
        let older = older.sealed().unwrap();
        tx.connection().execute("INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES('z-older','task','source-session',?1,?2,'sealed')", params![serde_json::to_string(&older).unwrap(), older.digest]).unwrap();
        Ok(())
    }).unwrap();
    let (schema, _) = fixture::mount_runtime_authority(&root, store.clone());
    let response = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\"}) { packet { handoverId } errors { code } } }").data(fixture::actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let result = &response.data.into_json().unwrap()["takeoverTask"];
    assert_eq!(result["errors"], json!([]));
    assert_eq!(result["packet"]["handoverId"], "handover");
    let older_status: String = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT status FROM work_handovers WHERE id='z-older'",
                    [],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(older_status, "sealed");
    std::fs::remove_dir_all(root).unwrap();
}
#[test]
fn lease_token_round_trip() {
    let bytes = [42; 32];
    assert_eq!(
        &**decode_lease_token(&encode_lease_token(&bytes)).unwrap(),
        &bytes
    );
    assert!(decode_lease_token("bad").is_err());
}

async fn check_orphan(expired: bool) {
    let root = fixture::test_root();
    let store = Arc::new(fixture::fixture(&root));
    let (schema, _) = fixture::mount_runtime_authority(&root, store.clone());
    let take = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\"}) { sessionId errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
    let session = take["takeoverTask"]["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    store.immediate_transaction(|tx| {
        launch::mark_node_started(tx, &session, fixture::now()).unwrap();
        let mut snapshot = noko_store_sqlite::session::load(tx, &SessionId::new("source-session").unwrap()).unwrap();
        snapshot.session_id = SessionId::new(session.clone()).unwrap();
        snapshot.root_session_id = snapshot.session_id.clone();
        snapshot.status = SessionStatus::Running;
        noko_store_sqlite::session::save(tx, &snapshot).unwrap();
        request::request(tx, request::RequestInput { request_id: "request", task_id: "task", reason: "handover", immediate: true, target: None, sinks: &[], requested_at: fixture::now() }).unwrap();
        if expired { tx.connection().execute("UPDATE work_leases SET expires_at='2026-12-01T03:59:59Z' WHERE session_id=?1", params![&session]).unwrap(); }
        Ok(())
    }).unwrap();
    let response = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", forceOrphan: true}) { errors { code } } }").data(fixture::actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let result = response.data.into_json().unwrap();
    if !expired {
        assert_eq!(result["takeoverTask"]["errors"][0]["code"], "conflict");
    }
    let state: (String, i64) = store.transaction(|tx| Ok(tx.connection().query_row("SELECT l.state,r.consumed FROM work_leases l JOIN work_handover_requests r ON r.session_id=l.session_id WHERE r.id='request'", [], |r| Ok((r.get(0)?,r.get(1)?))).unwrap())).unwrap();
    assert_eq!(
        state,
        if expired {
            ("fenced".into(), 1)
        } else {
            ("active".into(), 0)
        }
    );
    std::fs::remove_dir_all(root).unwrap();
}
#[tokio::test]
async fn force_orphan_rejects_live_lease() {
    check_orphan(false).await;
}
#[tokio::test]
async fn force_orphan_fences_expired_owner() {
    check_orphan(true).await;
}
