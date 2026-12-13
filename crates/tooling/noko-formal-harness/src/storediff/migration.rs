//! Replay historical SQL fixtures through public schema admission.
use serde_json::{Value, json};

/// Pre- and post-admission projections for a historical SQL capture.
#[derive(Debug)]
pub struct ReplayObservation {
    /// Rows present before schema admission.
    pub before: Value,
    /// Migrated projection, or a stable admission error class.
    pub outcome: Result<Value, String>,
}

/// Replay a historical SQL capture, preserving both projections for row-mapping checks.
pub fn replay_observed(sql: &str) -> Result<ReplayObservation, String> {
    macro_rules! projection {
        ($db:expr) => {{
            let conn = $db.connection();
            let query = |sql: &str, columns: usize| -> Result<Vec<Vec<String>>, String> {
                let mut stmt = conn.prepare(sql).map_err(|e| e.to_string())?;
                let rows = stmt.query_map([], |row| {
                    (0..columns).map(|i| row.get::<_, String>(i)).collect::<Result<Vec<_>, _>>()
                }).map_err(|e| e.to_string())?;
                rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
            };
            json!({"user_version":$db.user_version().map_err(|e| e.to_string())?,
                "sessions":query("SELECT session_id,root_session_id,COALESCE(parent_session_id,'') FROM workflow_runtime_snapshots ORDER BY session_id",3)?,
                "payloads":query("SELECT root_session_id,sha256,hex(payload) FROM workflow_runtime_payloads ORDER BY root_session_id,sha256",3)?,
                "executions":query("SELECT session_id,CAST(ordinal AS TEXT),root_session_id,payload_sha256 FROM workflow_runtime_executions ORDER BY session_id,ordinal",4)?,
                "refs":query("SELECT root_session_id,parent_sha256,child_sha256 FROM workflow_runtime_payload_refs ORDER BY root_session_id,parent_sha256,child_sha256",3)?
            })
        }};
    }
    let root = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let path = root.path().canonicalize().map_err(|e| e.to_string())?;
    let before = {
        let db = noko_store_sqlite::schema::open(&path).map_err(|e| e.to_string())?;
        let conn = db.connection();
        conn.execute_batch("PRAGMA foreign_keys=OFF;")
            .map_err(|e| e.to_string())?;
        let tables = {
            let mut stmt = conn.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '__turso_internal_%'").map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(0))
                .map_err(|e| e.to_string())?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        };
        for table in tables {
            let quoted = table.replace('"', "\"\"");
            conn.execute_batch(&format!("DROP TABLE \"{quoted}\";"))
                .map_err(|e| e.to_string())?;
        }
        conn.execute_batch(sql).map_err(|e| e.to_string())?;
        projection!(db)
    };
    let outcome = match noko_store_sqlite::schema::open(&path) {
        Ok(db) => Ok(projection!(db)),
        Err(noko_session::store::StoreError::IncompatibleSchemaRequiresManualDiscard {
            ..
        }) => Err("manual_discard_required".into()),
        Err(noko_session::store::StoreError::Backend(message))
            if message.contains("requires a verified historical layout") =>
        {
            Err("populated_layout_unverified".into())
        }
        Err(error) => return Err(error.to_string()),
    };
    Ok(ReplayObservation { before, outcome })
}

/// Construct an isolated historical database and return its migrated projection.
pub fn replay(sql: &str) -> Result<Value, String> {
    replay_observed(sql)?.outcome
}

/// Verify immutable historical SQL fixture digests before manifest verification.
pub fn verify_immutable_fixtures(root: &std::path::Path) -> Result<(), String> {
    let dir = root.join("testdata/formal/storediff/session/migrations");
    if !dir.exists() {
        return Ok(());
    }
    let provenance = dir.join("provenance.json");
    let data = std::fs::read(&provenance).map_err(|e| format!("{}: {e}", provenance.display()))?;
    let value: Value = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
    let fixtures = value
        .get("fixtures")
        .and_then(Value::as_object)
        .ok_or("invalid migration fixture provenance")?;
    for entry in std::fs::read_dir(&dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.ends_with(".sql") && !fixtures.contains_key(&name) {
            return Err(format!("migration fixture missing provenance: {name}"));
        }
    }
    for (name, meta) in fixtures {
        if std::path::Path::new(name).components().count() != 1 || !name.ends_with(".sql") {
            return Err(format!("invalid migration fixture name: {name}"));
        }
        if meta.get("immutable").and_then(Value::as_bool) != Some(true) {
            return Err(format!("migration fixture is not immutable: {name}"));
        }
        let expected = meta
            .get("sha256")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("missing migration fixture digest: {name}"))?;
        let bytes = std::fs::read(dir.join(name)).map_err(|e| format!("{name}: {e}"))?;
        if crate::manifest::sha256(&bytes) != expected {
            return Err(format!("immutable migration fixture changed: {name}"));
        }
    }
    Ok(())
}
