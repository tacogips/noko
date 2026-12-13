mod test_db;
use noko_retention::triggers::ensure_session_retention_triggers;
use noko_sqlitex::turso::params;
use test_db::TestDb;

#[test]
fn live_lineage_is_fenced_permanently() {
    for pending in [0, 1] {
        let c = TestDb::open_in_memory().unwrap();
        c.execute_batch("CREATE TABLE workflow_runtime_snapshots (session_id TEXT, root_session_id TEXT, parent_session_id TEXT); CREATE TABLE workflow_nested_invocations (parent_session_id TEXT, child_session_id TEXT);").unwrap();
        ensure_session_retention_triggers(&c).unwrap();
        c.execute(
            "INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,?1)",
            params![pending],
        )
        .unwrap();
        for (id, root, parent) in [
            ("retired", "live", None),
            ("child", "retired", None),
            ("child", "live", Some("retired")),
        ] {
            assert!(
                c.execute(
                    "INSERT INTO workflow_runtime_snapshots VALUES (?1,?2,?3)",
                    params![id, root, parent]
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_runtime_snapshots VALUES ('live','live',NULL)",
            [],
        )
        .unwrap();
        assert!(
            c.execute(
                "UPDATE workflow_runtime_snapshots SET parent_session_id='retired'",
                []
            )
            .is_err()
        );
        for (parent, child) in [("retired", "live"), ("live", "retired")] {
            assert!(
                c.execute(
                    "INSERT INTO workflow_nested_invocations VALUES (?1,?2)",
                    params![parent, child]
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_nested_invocations VALUES ('live','live')",
            [],
        )
        .unwrap();
        assert!(
            c.execute(
                "UPDATE workflow_nested_invocations SET child_session_id='retired'",
                []
            )
            .is_err()
        );
    }
}

#[test]
fn legacy_columns_and_message_fences_work() {
    let c = TestDb::open_in_memory().unwrap();
    c.execute_batch("CREATE TABLE workflow_runtime_snapshots (workflow_execution_id TEXT); CREATE TABLE workflow_nested_invocations (reservation_json TEXT); CREATE TABLE workflow_messages (workflow_execution_id TEXT); CREATE TABLE workflow_message_payload_index (workflow_execution_id TEXT);").unwrap();
    ensure_session_retention_triggers(&c).unwrap();
    c.execute(
        "INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,0)",
        [],
    )
    .unwrap();
    c.execute(
        "INSERT INTO session_message_retention_tombstones(session_id,pruned_at) VALUES ('messages','t')",
        [],
    )
    .unwrap();
    assert!(
        c.execute(
            "INSERT INTO workflow_runtime_snapshots VALUES ('retired')",
            []
        )
        .is_err()
    );
    assert!(
        c.execute(
            "INSERT INTO workflow_nested_invocations VALUES ('{\"parentSessionId\":\"retired\"}')",
            []
        )
        .is_err()
    );
    assert!(c.execute("INSERT INTO workflow_nested_invocations VALUES ('{\"childSnapshot\":{\"session\":{\"sessionId\":\"retired\"}}}')", []).is_err());
    for table in ["workflow_messages", "workflow_message_payload_index"] {
        assert!(
            c.execute(&format!("INSERT INTO {table} VALUES ('messages')"), [])
                .is_err()
        );
        c.execute(&format!("INSERT INTO {table} VALUES ('live')"), [])
            .unwrap();
        assert!(
            c.execute(
                &format!("UPDATE {table} SET workflow_execution_id='messages'"),
                []
            )
            .is_err()
        );
    }
}

#[test]
fn legacy_update_fences_both_lineage_ids() {
    for pending in [0, 1] {
        let c = TestDb::open_in_memory().unwrap();
        c.execute_batch("CREATE TABLE workflow_runtime_snapshots (workflow_execution_id TEXT); CREATE TABLE workflow_nested_invocations (reservation_json TEXT);").unwrap();
        ensure_session_retention_triggers(&c).unwrap();
        c.execute(
            "INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,?1)",
            params![pending],
        )
        .unwrap();
        c.execute("INSERT INTO workflow_runtime_snapshots VALUES ('live')", [])
            .unwrap();
        assert!(
            c.execute(
                "UPDATE workflow_runtime_snapshots SET workflow_execution_id='retired'",
                []
            )
            .is_err()
        );
        c.execute("INSERT INTO workflow_nested_invocations VALUES ('{\"parentSessionId\":\"live\",\"childSnapshot\":{\"session\":{\"sessionId\":\"live\"}}}')", []).unwrap();
        for json in [
            r#"{"parentSessionId":"retired"}"#,
            r#"{"childSnapshot":{"session":{"sessionId":"retired"}}}"#,
        ] {
            assert!(
                c.execute(
                    "UPDATE workflow_nested_invocations SET reservation_json=?1",
                    params![json]
                )
                .is_err()
            );
        }
    }
}

#[test]
fn live_gen13_snapshot_identity_matrix() {
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = temp.path().canonicalize().unwrap();
    let db = noko_store_sqlite::schema::open(&root).unwrap();
    let c = db.connection();
    ensure_session_retention_triggers(c).unwrap();
    for pending in [0, 1] {
        c.execute("DELETE FROM session_retention_tombstones", [])
            .unwrap();
        c.execute("DELETE FROM workflow_runtime_snapshots", [])
            .unwrap();
        c.execute(
            "INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,?1)",
            params![pending],
        )
        .unwrap();
        for (session, root, parent) in [
            ("retired", "live", None),
            ("child", "retired", None),
            ("child", "live", Some("retired")),
        ] {
            assert!(
                c.execute(
                    "INSERT INTO workflow_runtime_snapshots VALUES (?1,?2,?3,'{}')",
                    params![session, root, parent]
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_runtime_snapshots VALUES ('live','live',NULL,'{}')",
            [],
        )
        .unwrap();
        for col in ["session_id", "root_session_id", "parent_session_id"] {
            assert!(
                c.execute(
                    &format!("UPDATE workflow_runtime_snapshots SET {col}='retired'"),
                    []
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_runtime_snapshots VALUES ('child','live','live','{}')",
            [],
        )
        .unwrap();
    }
}

#[test]
fn live_gen13_execution_and_nested_identity_matrix() {
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::schema::open(&temp.path().canonicalize().unwrap()).unwrap();
    let c = db.connection();
    ensure_session_retention_triggers(c).unwrap();
    for pending in [0, 1] {
        c.execute("DELETE FROM session_retention_tombstones", [])
            .unwrap();
        c.execute("DELETE FROM workflow_runtime_executions", [])
            .unwrap();
        c.execute("DELETE FROM workflow_nested_invocations", [])
            .unwrap();
        c.execute(
            "INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,?1)",
            params![pending],
        )
        .unwrap();
        for (id, root) in [("retired", "live"), ("live", "retired")] {
            assert!(
                c.execute(
                    "INSERT INTO workflow_runtime_executions VALUES (?1,0,?2,'hash')",
                    params![id, root]
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_runtime_executions VALUES ('live',0,'live','hash')",
            [],
        )
        .unwrap();
        for col in ["session_id", "root_session_id"] {
            assert!(
                c.execute(
                    &format!("UPDATE workflow_runtime_executions SET {col}='retired'"),
                    []
                )
                .is_err()
            );
        }
        for (parent, child) in [("retired", "live"), ("live", "retired")] {
            assert!(
                c.execute(
                    "INSERT INTO workflow_nested_invocations VALUES ('key',?1,?2,'{}')",
                    params![parent, child]
                )
                .is_err()
            );
        }
        c.execute(
            "INSERT INTO workflow_nested_invocations VALUES ('key','live','live','{}')",
            [],
        )
        .unwrap();
        for col in ["parent_session_id", "child_session_id"] {
            assert!(
                c.execute(
                    &format!("UPDATE workflow_nested_invocations SET {col}='retired'"),
                    []
                )
                .is_err()
            );
        }
    }
}

#[test]
fn session_save_without_executions_fences_retired_lineage() {
    use chrono::{TimeZone, Utc};
    use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore};
    use noko_workflow::model::WorkflowId;
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::schema::open(&temp.path().canonicalize().unwrap()).unwrap();
    ensure_session_retention_triggers(db.connection()).unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(db);
    for pending in [0, 1] {
        store.transaction(|tx| {
            tx.connection().execute("DELETE FROM session_retention_tombstones", []).unwrap();
            tx.connection().execute("INSERT INTO session_retention_tombstones VALUES ('retired','w','r','t','a','m',0,?1)", params![pending]).unwrap();
            Ok(())
        }).unwrap();
        let time = Utc.timestamp_opt(1, 0).unwrap();
        let mut snapshot = SessionSnapshot {
            session_id: SessionId::new(format!("child{pending}")).unwrap(),
            root_session_id: SessionId::new("retired").unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: serde_json::json!({}),
            recovery_lineage: None,
            metadata: serde_json::json!({}),
        };
        assert!(store.save(&snapshot).is_err());
        snapshot.root_session_id = SessionId::new("live").unwrap();
        snapshot.parent_session_id = Some(SessionId::new("retired").unwrap());
        assert!(store.save(&snapshot).is_err());
        snapshot.parent_session_id = None;
        store.save(&snapshot).unwrap();
    }
}
