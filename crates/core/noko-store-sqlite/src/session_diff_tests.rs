//! Regression coverage for per-ordinal execution writes and snapshot child cleanup.
use crate::{
    session,
    session_tests::{execution, setup, snapshot},
    tx::Tx,
};
use noko_session::{
    model::{ExecutionStatus, SessionId, SessionSnapshot, SessionStatus},
    store::RuntimeTx,
};
use noko_sqlitex::turso::Connection;
use noko_sqlitex::turso::params;

const WRITE_LOG: &str = "
CREATE TEMP TABLE execution_writes (operation TEXT NOT NULL, ordinal INTEGER NOT NULL);
CREATE TEMP TRIGGER log_execution_insert AFTER INSERT ON workflow_runtime_executions BEGIN INSERT INTO execution_writes VALUES('insert', NEW.ordinal); END;
CREATE TEMP TRIGGER log_execution_update AFTER UPDATE ON workflow_runtime_executions BEGIN INSERT INTO execution_writes VALUES('update', NEW.ordinal); END;
CREATE TEMP TRIGGER log_execution_delete AFTER DELETE ON workflow_runtime_executions BEGIN INSERT INTO execution_writes VALUES('delete', OLD.ordinal); END;
";

fn three_executions() -> SessionSnapshot {
    let mut snap = snapshot();
    snap.status = SessionStatus::Running;
    snap.executions = vec![execution("a"), execution("b"), execution("c")];
    snap
}

/// Save, verify the round trip and payload sweep, and return the row writes.
fn save_and_log(tx: &Tx<'_>, snap: &SessionSnapshot) -> Vec<(String, i64)> {
    let conn = tx.connection();
    conn.execute("DELETE FROM execution_writes", []).unwrap();
    session::save(tx, snap).unwrap();
    assert_eq!(&session::load(tx, &snap.session_id).unwrap(), snap);
    assert_eq!(
        count(conn, "SELECT count(*) FROM workflow_runtime_payloads"),
        snap.executions.len() as i64,
        "replaced payloads must be swept"
    );
    let mut statement = conn
        .prepare("SELECT operation, ordinal FROM execution_writes ORDER BY ordinal, operation")
        .unwrap();
    statement
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap()
}

fn count(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |row| row.get(0)).unwrap()
}

fn writes(expected: &[(&str, i64)]) -> Vec<(String, i64)> {
    expected
        .iter()
        .map(|(operation, ordinal)| ((*operation).to_owned(), *ordinal))
        .collect()
}

#[test]
fn only_changed_ordinals_are_written() {
    let mut conn = setup();
    conn.execute_batch(WRITE_LOG).unwrap();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let mut snap = three_executions();
    assert_eq!(
        save_and_log(&tx, &snap),
        writes(&[("insert", 0), ("insert", 1), ("insert", 2)])
    );
    assert_eq!(save_and_log(&tx, &snap), writes(&[]));

    snap.executions[2].status = ExecutionStatus::Failed;
    assert_eq!(save_and_log(&tx, &snap), writes(&[("update", 2)]));

    snap.executions[1].metadata = serde_json::json!({"changed": true});
    assert_eq!(save_and_log(&tx, &snap), writes(&[("update", 1)]));

    snap.executions.push(execution("d"));
    assert_eq!(save_and_log(&tx, &snap), writes(&[("insert", 3)]));

    snap.executions.truncate(2);
    assert_eq!(
        save_and_log(&tx, &snap),
        writes(&[("delete", 2), ("delete", 3)])
    );

    // Shrinking and changing a survivor in one save touches just those rows.
    snap.executions.truncate(1);
    snap.executions[0].attempt = 2;
    assert_eq!(
        save_and_log(&tx, &snap),
        writes(&[("update", 0), ("delete", 1)])
    );
}

#[test]
fn changed_root_rewrites_every_ordinal() {
    let mut conn = setup();
    conn.execute_batch(WRITE_LOG).unwrap();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let mut snap = three_executions();
    session::save(&tx, &snap).unwrap();
    snap.root_session_id = SessionId::new("other-root").unwrap();
    tx.connection()
        .execute("DELETE FROM execution_writes", [])
        .unwrap();
    session::save(&tx, &snap).unwrap();
    assert_eq!(session::load(&tx, &snap.session_id).unwrap(), snap);
    assert_eq!(
        count(
            tx.connection(),
            "SELECT count(*) FROM execution_writes WHERE operation='update'"
        ),
        3
    );
    assert_eq!(
        count(
            tx.connection(),
            "SELECT count(*) FROM workflow_runtime_executions WHERE root_session_id='other-root'"
        ),
        3
    );
}

#[test]
fn save_without_stored_snapshot_clears_orphan_rows() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let mut snap = three_executions();
    session::save(&tx, &snap).unwrap();
    tx.connection()
        .execute("DELETE FROM workflow_runtime_snapshots", [])
        .unwrap();
    snap.executions.truncate(1);
    session::save(&tx, &snap).unwrap();
    assert_eq!(session::load(&tx, &snap.session_id).unwrap(), snap);
    assert_eq!(
        count(
            tx.connection(),
            "SELECT count(*) FROM workflow_runtime_executions"
        ),
        1
    );
}

/// Save two sessions, `s1` and `s2`, each owning one row in both work tables.
fn two_sessions_with_work_rows(tx: &Tx<'_>) -> (SessionId, SessionId) {
    let first = snapshot();
    let mut second = snapshot();
    second.session_id = SessionId::new("s2").unwrap();
    second.root_session_id = second.session_id.clone();
    for snap in [&first, &second] {
        session::save(tx, snap).unwrap();
        for sql in [
            "INSERT INTO work_attempts VALUES(?1)",
            "INSERT INTO work_cancellations VALUES(?1,1,0)",
        ] {
            tx.connection()
                .execute(sql, params![snap.session_id.as_str()])
                .unwrap();
        }
    }
    (first.session_id, second.session_id)
}

fn session_ids(conn: &Connection, table: &str) -> Vec<String> {
    let mut statement = conn
        .prepare(&format!(
            "SELECT session_id FROM {table} ORDER BY session_id"
        ))
        .unwrap();
    statement
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap()
}

#[test]
fn deleting_a_snapshot_removes_only_its_work_rows() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let (doomed, _) = two_sessions_with_work_rows(&tx);
    tx.connection()
        .execute(
            "DELETE FROM workflow_runtime_snapshots WHERE session_id=?1",
            params![doomed.as_str()],
        )
        .unwrap();
    assert_eq!(session_ids(tx.connection(), "work_cancellations"), ["s2"]);
    // Attempt rows are budget evidence and outlive a bare snapshot delete.
    assert_eq!(session_ids(tx.connection(), "work_attempts"), ["s1", "s2"]);
}

#[test]
fn family_deletion_removes_both_work_tables_for_its_session_only() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let mut tx = Tx::new(&dbtx);
    let (doomed, _) = two_sessions_with_work_rows(&tx);
    assert_eq!(tx.delete_family_tx(&[doomed]).unwrap(), 1);
    for table in ["work_attempts", "work_cancellations"] {
        assert_eq!(session_ids(tx.connection(), table), ["s2"], "{table}");
    }
}
