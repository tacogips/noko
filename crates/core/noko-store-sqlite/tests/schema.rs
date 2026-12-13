#![cfg(unix)]
use noko_session::store::StoreError;
use noko_sqlitex::turso::params;
use noko_store_sqlite::schema;
mod support;
use std::os::unix::fs::PermissionsExt;
use support::TestDb;
use tempfile::TempDir;

fn temp_root() -> TempDir {
    let temp = tempfile::tempdir().expect("temporary root");
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700))
        .expect("private root");
    temp
}
fn fixture(root: &TempDir, generation: u32) -> std::path::PathBuf {
    let path = root.path().join("runtime-message-log.sqlite");
    let connection = TestDb::open(&path).expect("fixture");
    connection
        .execute_batch(&format!(
            "PRAGMA journal_mode=DELETE; PRAGMA user_version={generation};"
        ))
        .expect("stamp");
    drop(connection);
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
        .expect("private database");
    path
}
#[test]
fn ordinary_delete_migrations_enter_wal_in_autocommit() {
    for generation in 9..=14 {
        let root = temp_root();
        fixture(&root, generation);
        let db = schema::open(&root.path().canonicalize().expect("resolved root"))
            .expect("open and migrate");
        assert_eq!(db.user_version().expect("version"), 15);
        assert_eq!(db.journal_mode().expect("mode").to_ascii_lowercase(), "wal");
    }
}
#[test]
fn new_store_initializes_generation_fifteen() {
    let root = temp_root();
    let db = schema::open(&root.path().canonicalize().expect("resolved root")).expect("create");
    assert_eq!(db.user_version().expect("version"), 15);
}
#[test]
fn newer_store_and_orphan_journal_remain_untouched() {
    let root = temp_root();
    let path = fixture(&root, 16);
    let before = std::fs::read(&path).expect("before");
    assert!(matches!(
        schema::open(&root.path().canonicalize().expect("resolved root")),
        Err(StoreError::FutureSchemaVersion { found: 16, .. })
    ));
    assert_eq!(std::fs::read(&path).expect("after"), before);
    let root = temp_root();
    let journal = root.path().join("runtime-message-log.sqlite-journal");
    std::fs::write(&journal, b"retained").expect("journal");
    assert!(matches!(
        schema::open(&root.path().canonicalize().expect("resolved root")),
        Err(StoreError::OrphanSidecarsPresent { .. })
    ));
    assert_eq!(std::fs::read(journal).expect("after"), b"retained");
}
#[test]
fn populated_unknown_legacy_layout_is_not_stamped() {
    let root = temp_root();
    let path = fixture(&root, 9);
    let connection = TestDb::open(&path).expect("open fixture");
    connection
        .execute_batch(
            "CREATE TABLE old_data (value TEXT); INSERT INTO old_data VALUES ('preserve');",
        )
        .expect("fixture data");
    drop(connection);
    let before = std::fs::read(&path).expect("before");
    assert!(schema::open(&root.path().canonicalize().expect("resolved root")).is_err());
    assert_eq!(std::fs::read(&path).expect("after"), before);
}
#[test]
fn populated_generation_thirteen_migrates_and_reopens() {
    let root = temp_root();
    let path = root.path().canonicalize().expect("resolved root");
    drop(schema::open(&path).expect("create"));
    let conn = TestDb::open(path.join("runtime-message-log.sqlite")).expect("open");
    conn.execute_batch("CREATE TABLE preserved_data(value TEXT); INSERT INTO preserved_data VALUES('retained'); DROP TABLE workflow_git_attempts; PRAGMA user_version=13;").expect("older fixture");
    drop(conn);
    let db = schema::open(&path).expect("migrate");
    assert_eq!(db.user_version().expect("version"), 15);
    drop(db);
    let db = schema::open(&path).expect("reopen");
    let value: String = db
        .connection()
        .query_row("SELECT value FROM preserved_data", [], |row| row.get(0))
        .expect("preserved");
    assert_eq!(value, "retained");
    let present: bool = db.connection().query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflow_git_attempts')", [], |row| row.get::<_, i64>(0).map(|v| v != 0)).expect("lineage schema");
    assert!(present);
}

#[test]
fn secondary_indexes_exist_and_are_used() {
    let root = temp_root();
    let path = root.path().canonicalize().expect("resolved root");
    let db = schema::open(&path).expect("create");
    let conn = db.connection();
    for name in [
        "workflow_runtime_snapshots_by_parent",
        "workflow_runtime_snapshots_by_root",
        "workflow_runtime_executions_by_payload",
        "workflow_runtime_payload_refs_by_child",
        "workflow_local_fanout_children_by_parent",
        "workflow_local_fanout_child_claims_by_parent",
        "workflow_local_fanout_branches_by_parent",
        "workflow_fanout_joins_by_parent",
        "workflow_nested_invocations_by_parent",
        "workflow_nested_invocations_by_child",
        "workflow_nested_invocation_refs_by_payload",
    ] {
        let exists: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='index' AND name=?1)",
                params![name],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            )
            .expect("index lookup");
        assert!(exists, "missing index {name}");
    }
    for (sql, parameters, index) in [
        (
            "EXPLAIN QUERY PLAN SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id=?1",
            vec!["parent"],
            "workflow_runtime_snapshots_by_parent",
        ),
        (
            "EXPLAIN QUERY PLAN SELECT 1 FROM workflow_runtime_executions WHERE root_session_id=?1 AND payload_sha256=?2",
            vec!["root", "digest"],
            "workflow_runtime_executions_by_payload",
        ),
    ] {
        let mut statement = conn.prepare(sql).expect("prepare query plan");
        let details = statement
            .query_map(noko_sqlitex::turso::params_from_iter(parameters), |row| {
                row.get::<_, String>(3)
            })
            .expect("query plan")
            .collect::<Result<Vec<_>, _>>()
            .expect("plan rows");
        assert!(
            details.iter().any(|detail| detail.contains(index)),
            "{details:?}"
        );
    }
    drop(db);
    drop(schema::open(&path).expect("reopen"));
}
