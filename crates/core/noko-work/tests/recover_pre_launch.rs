#![cfg(unix)]

mod test_db;
use chrono::{DateTime, Utc};
use noko_sqlitex::turso::TransactionBehavior;
use noko_sqlitex::turso::params;
use noko_store_sqlite::Tx;
use noko_work::{
    error::WorkStoreError,
    workstore::{
        cancel,
        launch::{self, RecoverPreLaunch},
        lease, schema,
    },
};
use test_db::TestDb;

fn at() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .unwrap()
        .to_utc()
}

fn input<'a>(digest: &'a str) -> RecoverPreLaunch<'a> {
    RecoverPreLaunch {
        host_id: "host",
        task_id: "task",
        attempt_id: "attempt",
        session_id: "session",
        expected_version: 3,
        expected_fence: 2,
        expected_token_digest: digest,
        replacement_token: b"replacement-token-at-least-32-bytes",
        now: at(),
    }
}

#[test]
fn durable_reserved_takeover_recovers_once_and_preserves_lifecycle() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("work.sqlite");
    let old = b"old-token-at-least-thirty-two-bytes";
    let digest = lease::credential_digest(old);
    let mut conn = TestDb::open(&path).unwrap();
    conn.execute_batch("PRAGMA user_version=13; CREATE TABLE work_attempts(session_id TEXT PRIMARY KEY); CREATE TABLE work_cancellations(session_id TEXT PRIMARY KEY,pending INTEGER NOT NULL DEFAULT 0,pending_handover INTEGER NOT NULL DEFAULT 0);").unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    schema::initialize(&Tx::new(&transaction), &path).unwrap();
    transaction.execute_batch("INSERT INTO work_intents VALUES('intent','{}'); INSERT INTO work_tasks VALUES('task','intent',3,2,'running','{}');").unwrap();
    transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,launch_token_digest,payload_json) VALUES('session','attempt','task','prepared',2,'reserved',?1,'{\"id\":\"stale\",\"taskId\":\"stale\",\"sessionId\":\"stale\",\"generation\":99,\"state\":\"running\",\"entry\":{\"kind\":\"takeover\",\"fromAttemptId\":\"predecessor\",\"handoverId\":\"handover\"},\"launch\":{\"phase\":\"authorized\",\"tokenDigest\":\"stale\",\"reservedAt\":\"2026-01-01T00:00:00Z\",\"updatedAt\":\"2026-01-01T00:00:00Z\",\"authorizedAt\":\"2026-01-01T00:00:00Z\"}}')", params![&digest]).unwrap();
    transaction.execute_batch("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES('session',2,'active','2026-01-01T00:05:00Z'); INSERT INTO work_evidence VALUES('evidence-placement-attempt','task','session','{\"kind\":\"placement\",\"hostId\":\"host\"}');").unwrap();
    transaction.commit().unwrap();
    drop(conn);
    let mut conn = TestDb::open(&path).unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    for wrong in [
        RecoverPreLaunch {
            host_id: "other",
            ..input(&digest)
        },
        RecoverPreLaunch {
            task_id: "other",
            ..input(&digest)
        },
        RecoverPreLaunch {
            attempt_id: "other",
            ..input(&digest)
        },
        RecoverPreLaunch {
            session_id: "other",
            ..input(&digest)
        },
        RecoverPreLaunch {
            expected_version: 4,
            ..input(&digest)
        },
        RecoverPreLaunch {
            expected_fence: 3,
            ..input(&digest)
        },
        RecoverPreLaunch {
            now: at() + chrono::Duration::minutes(5),
            ..input(&digest)
        },
    ] {
        assert!(matches!(
            launch::recover_pre_launch(&tx, wrong),
            Err(WorkStoreError::LaunchTokenInvalid)
        ));
    }
    cancel::request(&tx, "session", cancel::CancellationKind::Cancel).unwrap();
    assert!(matches!(
        launch::recover_pre_launch(&tx, input(&digest)),
        Err(WorkStoreError::CancellationPending)
    ));
    cancel::acknowledge(&tx, "session").unwrap();
    launch::recover_pre_launch(&tx, input(&digest)).unwrap();
    assert!(matches!(
        launch::recover_pre_launch(&tx, input(&digest)),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    let (version, fence, state, phase, payload): (i64,i64,String,String,String) = transaction.query_row("SELECT t.version,t.fence,a.state,a.launch_phase,a.payload_json FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).unwrap();
    assert_eq!(
        (version, fence, state.as_str(), phase.as_str()),
        (3, 2, "prepared", "reserved")
    );
    let _: noko_work::attempt::Attempt = serde_json::from_str(&payload).unwrap();
    let value: serde_json::Value = serde_json::from_str(&payload).unwrap();
    assert_eq!(value["id"], "attempt");
    assert_eq!(value["taskId"], "task");
    assert_eq!(value["sessionId"], "session");
    assert_eq!(value["generation"], 2);
    assert_eq!(value["state"], "prepared");
    assert_eq!(value["launch"]["phase"], "reserved");
    assert!(value["launch"].get("authorizedAt").is_none());
    let lease_state: (i64, String, Option<String>, String) = transaction.query_row("SELECT fence,state,credential_digest,expires_at FROM work_leases WHERE session_id='session'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).unwrap();
    assert_eq!(
        lease_state,
        (2, "active".into(), None, "2026-01-01T00:05:00Z".into())
    );
    assert_eq!(
        value["launch"]["tokenDigest"],
        lease::credential_digest(input(&digest).replacement_token)
    );
    transaction.commit().unwrap();
    drop(conn);
    let mut conn = TestDb::open(&path).unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    assert!(matches!(
        launch::recover_pre_launch(&tx, input(&digest)),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    assert!(matches!(
        launch::authorize_launch_issuing_lease_credential(&tx, "session", old, b"report", at()),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    launch::authorize_launch_issuing_lease_credential(
        &tx,
        "session",
        input(&digest).replacement_token,
        b"report",
        at(),
    )
    .unwrap();
    let current_digest = lease::credential_digest(input(&digest).replacement_token);
    assert!(matches!(
        launch::recover_pre_launch(
            &tx,
            RecoverPreLaunch {
                replacement_token: b"another-fresh-token-at-least-32-bytes",
                ..input(&current_digest)
            }
        ),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    transaction.commit().unwrap();
}
