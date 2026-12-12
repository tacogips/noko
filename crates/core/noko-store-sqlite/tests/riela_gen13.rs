use noko_store_sqlite::schema::riela::read_gen13_executions;
use rusqlite::Connection;
use serde_json::Value;

#[test]
fn captured_riela_gen13_execution_graphs_are_verified_and_expanded() {
    let captures = [
        (
            include_str!("../../../../testdata/golden/interop/a-session/gen13.sql"),
            include_str!("../../../../testdata/golden/interop/a-session/gen13.json"),
        ),
        (
            include_str!("../../../../testdata/golden/interop/b-resume/suspended.sql"),
            include_str!("../../../../testdata/golden/interop/b-resume/suspended.json"),
        ),
        (
            include_str!("../../../../testdata/golden/interop/b-resume/killed.sql"),
            include_str!("../../../../testdata/golden/interop/b-resume/killed.json"),
        ),
    ];
    for (sql, expected) in captures {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(sql).unwrap();
        let expected: Value = serde_json::from_str(expected).unwrap();
        let session = expected["session_id"].as_str().unwrap();
        let actual = read_gen13_executions(&conn, session, session).unwrap();
        let expected_executions = expected["status"]["executions"].as_array().unwrap();
        assert_eq!(actual.len(), expected_executions.len());
        for (actual, expected) in actual.iter().zip(expected_executions) {
            assert_eq!(actual.execution_id.as_str(), expected["executionId"]);
            assert_eq!(actual.input_snapshot, expected["inputSnapshot"]);
        }
        conn.execute("UPDATE workflow_runtime_payloads SET digest='invalid' WHERE id=(SELECT min(id) FROM workflow_runtime_payloads)", []).unwrap();
        assert!(read_gen13_executions(&conn, session, session).is_err());
    }
}

#[test]
fn captured_riela_gen13_rejects_corrupt_execution_graphs() {
    let sql = include_str!("../../../../testdata/golden/interop/a-session/gen13.sql");
    let expected: Value = serde_json::from_str(include_str!(
        "../../../../testdata/golden/interop/a-session/gen13.json"
    ))
    .unwrap();
    let session = expected["session_id"].as_str().unwrap();
    for mutation in [
        "UPDATE workflow_runtime_payloads SET byte_count=byte_count+1 WHERE id=(SELECT min(id) FROM workflow_runtime_payloads)",
        "UPDATE workflow_runtime_executions SET ordinal=ordinal+10 WHERE ordinal=0",
        "UPDATE workflow_runtime_executions SET root_session_id='other' WHERE ordinal=0",
        "UPDATE workflow_runtime_executions SET execution_id='other' WHERE ordinal=0",
        "UPDATE workflow_runtime_payloads SET root_session_id='other' WHERE digest=(SELECT payload_digest FROM workflow_runtime_executions WHERE ordinal=0)",
    ] {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(sql).unwrap();
        conn.execute(mutation, []).unwrap();
        assert!(
            read_gen13_executions(&conn, session, session).is_err(),
            "mutation accepted: {mutation}"
        );
    }
}

fn file_backed_migration(sql: &str, expected: &str) {
    use noko_session::{
        model::{ExecutionStatus, SessionId},
        store::SessionStore,
    };
    use std::os::unix::fs::PermissionsExt;
    let base = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target")
        .canonicalize()
        .unwrap();
    let dir = tempfile::tempdir_in(base).unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().join("runtime-message-log.sqlite");
    let writer = Connection::open(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    writer
        .execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        .unwrap();
    writer.execute_batch(sql).unwrap();
    assert!(
        std::fs::metadata(path.with_extension("sqlite-wal"))
            .unwrap()
            .len()
            > 0
    );
    let before: i64 = writer
        .query_row("SELECT count(*) FROM workflow_runtime_payloads", [], |r| {
            r.get(0)
        })
        .unwrap();
    writer
        .execute_batch("CREATE INDEX workflow_one_live_claim ON workflow_runtime_payloads(digest)")
        .unwrap();
    let tables: Vec<(String, i64)> = {
        let mut stmt = writer
            .prepare(
                "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            )
            .unwrap();
        let names: Vec<String> = stmt
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        names
            .into_iter()
            .map(|name| {
                let count = writer
                    .query_row(
                        &format!("SELECT count(*) FROM \"{}\"", name.replace('"', "\"\"")),
                        [],
                        |r| r.get(0),
                    )
                    .unwrap();
                (name, count)
            })
            .collect()
    };
    let source: Value = serde_json::from_str(
        &writer
            .query_row::<String, _, _>(
                "SELECT json(session_json) FROM workflow_runtime_snapshots",
                [],
                |r| r.get(0),
            )
            .unwrap(),
    )
    .unwrap();
    let cli: Value = serde_json::from_str(
        &writer
            .query_row::<String, _, _>(
                "SELECT json(record_json) FROM cli_workflow_sessions",
                [],
                |r| r.get(0),
            )
            .unwrap(),
    )
    .unwrap();
    let original_messages: Vec<Value> = {
        let mut stmt = writer
            // A null patch member drops the key, as an absent condition does.
            .prepare("SELECT json_patch(json_object('communicationId',communication_id,'fromStepId',from_step_id,'toStepId',to_step_id,'sourceStepExecutionId',source_step_execution_id,'lifecycleStatus',lifecycle_status,'deliveryKind',delivery_kind,'payload',json(payload_json),'createdOrder',created_order),json_object('transitionCondition',transition_condition)) FROM workflow_messages ORDER BY created_order")
            .unwrap();
        stmt.query_map([], |r| r.get::<_, String>(0))
            .unwrap()
            .map(|r| serde_json::from_str(&r.unwrap()).unwrap())
            .collect()
    };
    let opened = noko_store_sqlite::schema::open(dir.path());
    let db = opened.unwrap();
    let indexed_table: String = db
        .connection()
        .query_row(
            "SELECT tbl_name FROM sqlite_schema WHERE name='workflow_one_live_claim'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(indexed_table, "workflow_session_claims");
    let archived: bool = db.connection().query_row("SELECT EXISTS(SELECT 1 FROM riela_gen13_schema_objects WHERE name='workflow_one_live_claim' AND kind='index')", [], |r| r.get(0)).unwrap();
    assert!(archived);
    assert_eq!(
        db.connection()
            .pragma_query_value(None, "user_version", |r| r.get::<_, u32>(0))
            .unwrap(),
        15
    );
    let after: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM riela_gen13_workflow_runtime_payloads",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(before, after);
    for (name, count) in tables {
        let archived_count: i64 = db
            .connection()
            .query_row(
                &format!(
                    "SELECT count(*) FROM \"riela_gen13_{}\"",
                    name.replace('"', "\"\"")
                ),
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, archived_count, "archived table {name}");
    }
    let expected: Value = serde_json::from_str(expected).unwrap();
    let id = SessionId::new(expected["session_id"].as_str().unwrap()).unwrap();
    let snapshot = noko_store_sqlite::SqliteStore::from_database(db)
        .load(&id)
        .unwrap();
    assert_eq!(
        serde_json::to_value(snapshot.status).unwrap(),
        expected["status"]["status"]
    );
    assert_eq!(
        serde_json::to_value(&snapshot.current_step_id).unwrap(),
        expected["status"]["currentStepId"]
    );
    assert_eq!(
        serde_json::to_value(&snapshot.parent_session_id).unwrap(),
        source["parentSessionId"]
    );
    assert_eq!(
        snapshot.variables,
        cli.get("runtimeVariables")
            .filter(|v| !v.is_null())
            .cloned()
            .unwrap_or_else(|| serde_json::json!({}))
    );
    assert_eq!(
        snapshot
            .messages
            .iter()
            .map(|message| {
                let mut value = serde_json::to_value(message).unwrap();
                value.as_object_mut().unwrap().remove("createdAt");
                value
            })
            .collect::<Vec<_>>(),
        original_messages
    );
    let executions = expected["status"]["executions"].as_array().unwrap();
    assert_eq!(snapshot.executions.len(), executions.len());
    for (actual, expected) in snapshot.executions.iter().zip(executions) {
        assert_eq!(actual.execution_id.as_str(), expected["executionId"]);
        assert_eq!(actual.input_snapshot, expected["inputSnapshot"]);
        let status = match expected["status"].as_str().unwrap() {
            "running" => ExecutionStatus::Running,
            "completed" => ExecutionStatus::Completed,
            other => panic!("unexpected status {other}"),
        };
        assert_eq!(actual.status, status);
    }
}
#[test]
fn migrate_file_backed_completed_capture_with_wal() {
    file_backed_migration(
        include_str!("../../../../testdata/golden/interop/a-session/gen13.sql"),
        include_str!("../../../../testdata/golden/interop/a-session/gen13.json"),
    );
}
#[test]
fn migrate_file_backed_suspended_capture_with_wal() {
    file_backed_migration(
        include_str!("../../../../testdata/golden/interop/b-resume/suspended.sql"),
        include_str!("../../../../testdata/golden/interop/b-resume/suspended.json"),
    );
}
#[test]
fn migrate_file_backed_killed_capture_with_wal() {
    file_backed_migration(
        include_str!("../../../../testdata/golden/interop/b-resume/killed.sql"),
        include_str!("../../../../testdata/golden/interop/b-resume/killed.json"),
    );
}

#[test]
fn migration_rejects_unsupported_routing_and_artifacts_without_losing_source() {
    use std::os::unix::fs::PermissionsExt;
    let sql = include_str!("../../../../testdata/golden/interop/a-session/gen13.sql");
    for mutation in [
        "UPDATE workflow_messages SET routing_scope='external' WHERE rowid=(SELECT min(rowid) FROM workflow_messages)",
        "UPDATE workflow_messages SET artifact_refs_json=jsonb('[{\"id\":\"a\"}]') WHERE rowid=(SELECT min(rowid) FROM workflow_messages)",
    ] {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.path().join("runtime-message-log.sqlite");
        let conn = Connection::open(&path).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        conn.execute_batch(sql).unwrap();
        assert_eq!(conn.execute(mutation, []).unwrap(), 1);
        drop(conn);
        assert!(
            noko_store_sqlite::schema::open(dir.path()).is_err(),
            "{mutation}"
        );
        let conn = Connection::open(&path).unwrap();
        assert_eq!(
            conn.pragma_query_value(None, "user_version", |r| r.get::<_, u32>(0))
                .unwrap(),
            13
        );
        let count: i64 = conn
            .query_row("SELECT count(*) FROM workflow_messages", [], |r| r.get(0))
            .unwrap();
        assert!(count > 0);
    }
}
