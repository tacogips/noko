//! Characterization of Riela's captured generation-13 session layout.
//!
//! Riela 0.3.13 captures rely on `GENERATED ALWAYS AS (...) STORED` columns and
//! indexed `WITHOUT ROWID` tables. The Turso engine refuses both (D41 §3 rows
//! 12-13), so these stores are outside the greenfield contract: the capture can
//! no longer be materialized, and schema replay (SD-2) must fail closed instead
//! of migrating or mutating anything.
use std::path::Path;

fn private_root() -> (tempfile::TempDir, std::path::PathBuf) {
    let root = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = root.path().canonicalize().unwrap();
    (root, path)
}

#[test]
fn captured_riela_stores_are_refused_and_never_migrated() {
    let base = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/golden/interop");
    for file in [
        "a-session/gen13.sql",
        "b-resume/suspended.sql",
        "b-resume/killed.sql",
    ] {
        let sql = std::fs::read_to_string(base.join(file)).unwrap();
        let metadata: serde_json::Value =
            serde_json::from_slice(&std::fs::read(base.join(file).with_extension("json")).unwrap())
                .unwrap();
        assert!(metadata["session_id"].as_str().is_some(), "{file}");

        let (_root, path) = private_root();
        let db = noko_store_sqlite::schema::open(&path).unwrap();
        let conn = db.connection();
        conn.execute_batch("PRAGMA foreign_keys=OFF;").unwrap();
        let tables = {
            let mut stmt = conn
                .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '__turso_internal_%'")
                .unwrap();
            let rows = stmt.query_map((), |row| row.get::<_, String>(0)).unwrap();
            rows.collect::<Result<Vec<_>, _>>().unwrap()
        };
        for table in tables {
            conn.execute_batch(&format!("DROP TABLE \"{}\";", table.replace('"', "\"\"")))
                .unwrap();
        }
        let error = conn
            .execute_batch(&sql)
            .expect_err("a Riela generation-13 capture must not be materialized");
        let message = error.to_string();
        assert!(
            message.contains("enerated columns") || message.contains("WITHOUT ROWID"),
            "{file}: {message}"
        );
        drop(db);

        let sd2 = noko_formal_harness::storediff::migration::replay_observed(&sql);
        assert!(
            sd2.is_err(),
            "{file}: SD-2 unexpectedly accepted the Riela layout"
        );
    }
}
