//! Characterization of Riela's captured generation-13 session layout.
//!
//! These tests check migration and preservation of the captured stores.
use std::path::Path;

fn restored(sql: &str) -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = root.path().canonicalize().unwrap();
    {
        let db = noko_store_sqlite::schema::open(&path).unwrap();
        let conn = db.connection();
        conn.execute_batch("PRAGMA foreign_keys=OFF;").unwrap();
        let tables = {
            let mut stmt = conn.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").unwrap();
            let rows = stmt.query_map([], |row| row.get::<_, String>(0)).unwrap();
            rows.collect::<Result<Vec<_>, _>>().unwrap()
        };
        for table in tables {
            conn.execute_batch(&format!("DROP TABLE \"{}\";", table.replace('"', "\"\"")))
                .unwrap();
        }
        conn.execute_batch(sql).unwrap();
    }
    root
}

fn snapshots(path: &Path, archived: bool) -> Vec<(String, String, String, i64, i64)> {
    let db = noko_store_sqlite::schema::open_strict_read_only(path).unwrap();
    let prefix = if archived { "riela_gen13_" } else { "" };
    let query = format!(
        "SELECT workflow_execution_id, session_status, json(session_json), json_valid(session_json, 8), (SELECT count(*) FROM {prefix}workflow_runtime_executions e WHERE e.workflow_execution_id=s.workflow_execution_id) FROM {prefix}workflow_runtime_snapshots s ORDER BY workflow_execution_id"
    );
    let mut stmt = db.connection().prepare(&query).unwrap();
    let rows = stmt
        .query_map([], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
            ))
        })
        .unwrap();
    rows.collect::<Result<Vec<_>, _>>().unwrap()
}

fn executions(path: &Path, id: &str, archived: bool) -> Vec<serde_json::Value> {
    let db = noko_store_sqlite::schema::open_strict_read_only(path).unwrap();
    let prefix = if archived { "riela_gen13_" } else { "" };
    let query = format!(
        "SELECT json(p.bytes) FROM {prefix}workflow_runtime_executions e JOIN {prefix}workflow_runtime_payloads p ON e.root_session_id=p.root_session_id AND e.payload_digest=p.digest WHERE e.workflow_execution_id=?1 ORDER BY e.ordinal"
    );
    let mut statement = db.connection().prepare(&query).unwrap();
    let rows = statement
        .query_map([id], |row| row.get::<_, String>(0))
        .unwrap();
    rows.map(|row| serde_json::from_str(&row.unwrap()).unwrap())
        .collect()
}

#[test]
fn captured_riela_stores_migrate_and_preserve_generation_13_rows() {
    let base = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/golden/interop");
    for file in [
        "a-session/gen13.sql",
        "b-resume/suspended.sql",
        "b-resume/killed.sql",
    ] {
        let sql = std::fs::read_to_string(base.join(file)).unwrap();
        let root = restored(&sql);
        let path = root.path().canonicalize().unwrap();
        let before = snapshots(&path, false);
        assert!(!before.is_empty(), "{file}: empty capture");
        let metadata_path = base.join(file).with_extension("json");
        let metadata: serde_json::Value =
            serde_json::from_slice(&std::fs::read(metadata_path).unwrap()).unwrap();
        let row = before
            .iter()
            .find(|row| row.0 == metadata["session_id"].as_str().unwrap())
            .unwrap();
        assert_eq!(row.1, metadata["status"]["status"].as_str().unwrap());
        assert_eq!(
            row.4,
            metadata["status"]["executionCount"].as_i64().unwrap()
        );
        let snapshot: serde_json::Value = serde_json::from_str(&row.2).unwrap();
        assert_eq!(
            snapshot["currentStepId"],
            metadata["progress"]["currentStepId"]
        );
        let captured_executions = executions(&path, &row.0, false);
        let expected_executions = metadata["status"]["executions"].as_array().unwrap();
        assert_eq!(captured_executions.len(), expected_executions.len());
        for (captured, expected) in captured_executions.iter().zip(expected_executions) {
            for field in ["executionId", "stepId", "status"] {
                assert_eq!(captured[field], expected[field], "{file}: {field}");
            }
        }
        if file == "b-resume/killed.sql" {
            assert!(metadata["presence"]["wal_bytes"].as_u64().unwrap() > 0);
            assert_eq!(captured_executions.last().unwrap()["status"], "running");
        }
        assert!(
            before.iter().all(|row| row.3 == 1),
            "{file}: session_json is not JSONB"
        );
        let sd2 = noko_formal_harness::storediff::migration::replay_observed(&sql);
        assert!(
            sd2.is_err(),
            "{file}: SD-2 unexpectedly accepted the Riela layout"
        );
        let db = noko_store_sqlite::schema::open(&path).unwrap();
        let generation: i64 = db
            .connection()
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .unwrap();
        assert_eq!(
            generation,
            i64::from(noko_store_sqlite::policy::CURRENT_GENERATION),
            "{file}: migration generation"
        );
        drop(db);
        assert_eq!(
            snapshots(&path, true),
            before,
            "{file}: archived snapshots changed"
        );
        assert_eq!(executions(&path, &row.0, true), captured_executions);
    }
}
