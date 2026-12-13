#![cfg(unix)]

mod test_db;
use chrono::{DateTime, Utc};
use noko_sqlitex::turso::TransactionBehavior;
use noko_sqlitex::turso::params;
use noko_store_sqlite::Tx;
use noko_work::error::WorkStoreError;
use noko_work::workstore::{cancel, launch, lease, schema};
use std::os::unix::fs::PermissionsExt;
use test_db::TestDb;

fn now() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .unwrap()
        .to_utc()
}

fn fixture() -> TestDb {
    let mut conn = TestDb::open_in_memory().unwrap();
    conn.execute_batch("PRAGMA user_version=13; CREATE TABLE work_attempts(session_id TEXT PRIMARY KEY); CREATE TABLE work_cancellations(session_id TEXT PRIMARY KEY,pending INTEGER NOT NULL DEFAULT 0,pending_handover INTEGER NOT NULL DEFAULT 0);").unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    schema::initialize(
        &Tx::new(&transaction),
        std::path::Path::new("runtime-message-log.sqlite"),
    )
    .unwrap();
    transaction
        .execute(
            "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",
            [],
        )
        .unwrap();
    transaction.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,1,'running','{}')", []).unwrap();
    transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,launch_token_digest) VALUES ('session','attempt','task','prepared','reserved',?1)", params![lease::credential_digest(b"launch")]).unwrap();
    transaction.execute("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('session',1,'active','2026-01-01T00:05:00.000Z')", []).unwrap();
    transaction.commit().unwrap();
    conn
}

#[test]
fn launch_credential_is_single_use_and_fenced() {
    let mut conn = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    assert!(matches!(
        launch::authorize_launch_issuing_lease_credential(
            &tx,
            "session",
            b"wrong",
            b"report",
            now()
        ),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    launch::authorize_launch_issuing_lease_credential(&tx, "session", b"launch", b"report", now())
        .unwrap();
    assert!(matches!(
        launch::authorize_launch_issuing_lease_credential(
            &tx,
            "session",
            b"launch",
            b"report",
            now()
        ),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    assert!(!lease::claim_lease_for_report(&tx, "session", 2, b"report").unwrap());
    assert!(!lease::claim_lease_for_report(&tx, "session", 1, b"wrong").unwrap());
    assert!(lease::claim_lease_for_report(&tx, "session", 1, b"report").unwrap());
    assert!(!lease::claim_lease_for_report(&tx, "session", 1, b"report").unwrap());
    launch::mark_node_started(&tx, "session", now()).unwrap();
    assert!(matches!(
        launch::mark_node_started(&tx, "session", now()),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    transaction.commit().unwrap();
}

#[test]
fn cancellation_and_fence_block_launch_and_heartbeat() {
    let mut conn = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    cancel::request(&tx, "session", cancel::CancellationKind::Cancel).unwrap();
    assert!(matches!(
        launch::authorize_launch_issuing_lease_credential(
            &tx,
            "session",
            b"launch",
            b"report",
            now()
        ),
        Err(WorkStoreError::CancellationPending)
    ));
    cancel::acknowledge(&tx, "session").unwrap();
    transaction
        .execute("UPDATE work_tasks SET fence=2 WHERE id='task'", [])
        .unwrap();
    assert!(matches!(
        launch::authorize_launch_issuing_lease_credential(
            &tx,
            "session",
            b"launch",
            b"report",
            now()
        ),
        Err(WorkStoreError::LaunchTokenInvalid)
    ));
    assert!(
        !lease::heartbeat(
            &tx,
            "session",
            1,
            now(),
            now() + chrono::Duration::minutes(10)
        )
        .unwrap()
    );
    transaction
        .execute("UPDATE work_tasks SET fence=1 WHERE id='task'", [])
        .unwrap();
    assert!(
        lease::heartbeat(
            &tx,
            "session",
            1,
            now(),
            now() + chrono::Duration::minutes(10)
        )
        .unwrap()
    );
    launch::authorize_launch_issuing_lease_credential(&tx, "session", b"launch", b"report", now())
        .unwrap();
    cancel::request(&tx, "session", cancel::CancellationKind::Handover).unwrap();
    assert!(matches!(
        launch::mark_node_started(&tx, "session", now()),
        Err(WorkStoreError::CancellationPending)
    ));
    transaction.commit().unwrap();
}

#[test]
fn missing_cancellation_read_creates_no_database_or_sidecars() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root_path = root.path().canonicalize().unwrap();
    assert_eq!(
        cancel::attempt_cancellation(&root_path, "missing").unwrap(),
        None
    );
    assert_eq!(std::fs::read_dir(&root_path).unwrap().count(), 0);
}

#[test]
fn legacy_pending_handover_cannot_be_overwritten() {
    let mut conn = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    transaction.execute("INSERT INTO work_cancellations(session_id,pending,pending_handover) VALUES ('session',0,1)", []).unwrap();
    let tx = Tx::new(&transaction);
    assert!(matches!(
        cancel::request(&tx, "session", cancel::CancellationKind::Cancel),
        Err(WorkStoreError::CancellationPending)
    ));
    let flags: (i64, i64) = transaction
        .query_row(
            "SELECT pending,pending_handover FROM work_cancellations WHERE session_id='session'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(flags, (0, 1));
}
