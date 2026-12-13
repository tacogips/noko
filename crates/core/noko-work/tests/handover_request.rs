mod test_db;
use chrono::{DateTime, Utc};
use noko_sqlitex::turso::TransactionBehavior;
use noko_store_sqlite::Tx;
use noko_work::error::WorkStoreError;
use noko_work::task::HandoverSinkKind;
use noko_work::workstore::request::{self, RequestInput};
use test_db::TestDb;

fn input(id: &str, immediate: bool) -> RequestInput<'_> {
    RequestInput {
        request_id: id,
        task_id: "task",
        reason: "move",
        immediate,
        target: None,
        sinks: &[
            HandoverSinkKind::Store,
            HandoverSinkKind::File,
            HandoverSinkKind::Store,
        ],
        requested_at: DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .unwrap()
            .with_timezone(&Utc),
    }
}

fn fixture() -> (tempfile::TempDir, TestDb) {
    let dir = tempfile::tempdir().unwrap();
    let conn = TestDb::open(dir.path().join("runtime-message-log.sqlite")).unwrap();
    conn.execute_batch("CREATE TABLE work_attempts(session_id TEXT PRIMARY KEY,attempt_id TEXT,task_id TEXT,state TEXT,generation INTEGER); CREATE TABLE work_handover_requests(id TEXT PRIMARY KEY,session_id TEXT,consumed INTEGER,payload_json TEXT); CREATE UNIQUE INDEX one_pending ON work_handover_requests(session_id) WHERE consumed=0; CREATE TABLE work_cancellations(session_id TEXT PRIMARY KEY,pending INTEGER NOT NULL,pending_handover INTEGER NOT NULL,cancellation_kind TEXT); INSERT INTO work_attempts VALUES('session','attempt','task','running',1);").unwrap();
    (dir, conn)
}

#[test]
fn deferred_request_is_idempotent_and_does_not_cancel() {
    let (_dir, mut conn) = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    let first = request::request(&tx, input("first", false)).unwrap();
    let replay = request::request(&tx, input("other", true)).unwrap();
    assert_eq!(first, replay);
    assert_eq!(
        first.sinks,
        [HandoverSinkKind::File, HandoverSinkKind::Store]
    );
    let count: i64 = tx
        .connection()
        .query_row("SELECT count(*) FROM work_cancellations", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(count, 0);
    transaction.commit().unwrap();
}

#[test]
fn immediate_conflict_rolls_back_and_replay_is_stable() {
    let (_dir, mut conn) = fixture();
    conn.execute(
        "INSERT INTO work_cancellations VALUES('session',1,0,'stop')",
        [],
    )
    .unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    assert!(matches!(
        request::request(&tx, input("first", true)),
        Err(WorkStoreError::CancellationPending)
    ));
    transaction.commit().unwrap();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM work_handover_requests", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(count, 0);
    conn.execute("DELETE FROM work_cancellations", []).unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    let first = request::request(&tx, input("first", true)).unwrap();
    assert_eq!(
        request::request(&tx, input("second", false)).unwrap(),
        first
    );
    let flags: (bool, bool) = tx
        .connection()
        .query_row(
            "SELECT pending,pending_handover FROM work_cancellations",
            [],
            |row| {
                Ok((
                    row.get::<_, i64>(0).map(|v| v != 0)?,
                    row.get::<_, i64>(1).map(|v| v != 0)?,
                ))
            },
        )
        .unwrap();
    assert_eq!(flags, (true, true));
    transaction.commit().unwrap();
}

#[test]
fn a_failed_root_retires_its_orphaned_pending_request_and_nothing_else() {
    let (_dir, mut conn) = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    request::request(&tx, input("pending", false)).unwrap();
    assert_eq!(
        request::cancel_pending_for_session(&tx, "other-session").unwrap(),
        0
    );
    assert_eq!(
        request::cancel_pending_for_session(&tx, "session").unwrap(),
        1
    );
    // Idempotent: nothing left to retire.
    assert_eq!(
        request::cancel_pending_for_session(&tx, "session").unwrap(),
        0
    );
    let (consumed, payload): (i64, String) = tx
        .connection()
        .query_row(
            "SELECT consumed,payload_json FROM work_handover_requests WHERE id='pending'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(consumed, 1);
    assert!(payload.contains("\"cancelled\":true"), "{payload}");
    transaction.commit().unwrap();
}
