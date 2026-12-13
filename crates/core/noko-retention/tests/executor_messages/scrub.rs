//! Physical scrubbing of deleted message payloads (`D41-RETENTION-SCRUB`).
use super::{Adapter, Cleanup, TestDb};
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::SessionExecutionLockRegistry,
    executor::{RetentionReport, RetentionRun, run_retention},
    executor_family::{FamilyAdapters, FamilyContext},
    family::{ByteKind, FamilyPolicy, Scope},
    report::{CategoryReport, CategoryState, PHYSICAL_SCRUB_PENDING_WARNING, ReclamationReport},
    scrub::read_pending,
};
use std::{collections::BTreeSet, path::Path};

const INLINE: &str = "INLINE-SENTINEL-7f3a";
const OVERFLOW: &str = "OVERFLOW-SENTINEL-9c1b";

fn overflow_payload() -> String {
    OVERFLOW.repeat(12_000 / OVERFLOW.len())
}

/// A store with payloads on all three message routes: an ordinary family
/// (`s1`), a results-retired orphan (`orphan`), and an interrupted cleanup
/// behind a message tombstone (`rec`).
fn fixture(path: &Path) -> TestDb {
    let c = TestDb::open(path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s1'),('rec'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); CREATE TABLE session_message_retention_tombstones(session_id TEXT PRIMARY KEY, pruned_at TEXT NOT NULL); INSERT INTO session_message_retention_tombstones VALUES('rec','now');").unwrap();
    noko_retention::triggers::ensure_session_retention_tables(&c).unwrap();
    c.execute(
        "INSERT INTO session_retention_tombstones VALUES('orphan','w','orphan','now','','',0,0)",
        (),
    )
    .unwrap();
    let big = overflow_payload();
    for id in ["s1", "orphan", "rec"] {
        c.execute(
            "INSERT INTO workflow_messages VALUES(?1,?2,'[]','1970-01-01 00:00:01'),(?1,?3,'[]','1970-01-01 00:00:01')",
            noko_sqlitex::turso::params![id, format!("{INLINE}-{id}"), big],
        )
        .unwrap();
    }
    c
}

fn file_bytes(path: &Path) -> Vec<u8> {
    let mut bytes = std::fs::read(path).unwrap_or_default();
    bytes.extend(std::fs::read(wal(path)).unwrap_or_default());
    bytes
}

fn wal(path: &Path) -> std::path::PathBuf {
    noko_store_sqlite::compact::wal_path(path)
}

fn contains(haystack: &[u8], needle: &str) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle.as_bytes())
}

fn has_sentinels(path: &Path) -> bool {
    let bytes = file_bytes(path);
    contains(&bytes, INLINE) || contains(&bytes, OVERFLOW)
}

fn retain(path: &Path, root: &Path, kind: ByteKind, dry_run: bool) -> RetentionReport {
    let registry = SessionExecutionLockRegistry::new(Root::open(root, false, None).unwrap(), path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 10,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: kind,
    };
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "",
        memory_root: "",
        pruned_at: "now",
    };
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run,
    };
    run_retention(&run, &Cleanup).unwrap()
}

fn message_count(path: &Path) -> i64 {
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(path).unwrap();
    db.connection()
        .query_row("SELECT count(*) FROM workflow_messages", (), |r| {
            r.get::<_, i64>(0)
        })
        .unwrap()
}

fn staging_entries() -> BTreeSet<String> {
    std::fs::read_dir(std::env::temp_dir())
        .map(|entries| {
            entries
                .filter_map(Result::ok)
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .filter(|name| name.contains("runtime.db"))
                .collect()
        })
        .unwrap_or_default()
}

#[test]
fn quiescent_scrub_erases_sentinels_on_all_message_routes() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    drop(fixture(&path));
    assert!(has_sentinels(&path));
    let staging_before = staging_entries();
    // A snapshot reader holds no descriptor, so it never blocks the scrub.
    let reader = noko_store_sqlite::schema::open_db_file_strict_read_only(&path).unwrap();
    let report = retain(&path, &root, ByteKind::Messages, false);
    drop(reader);
    assert_eq!(report.deleted_families, 2, "{report:?}");
    assert_eq!(report.orphan_sessions, 1);
    assert!(!report.physical_scrub_pending);
    assert_eq!(message_count(&path), 0);
    assert!(!read_pending(&path).unwrap());
    assert!(!has_sentinels(&path));
    assert_eq!(std::fs::metadata(wal(&path)).map_or(0, |m| m.len()), 0);
    let reclamation = ReclamationReport::observe_with_scrub_pending(
        &path,
        0,
        false,
        report.physical_scrub_pending,
    );
    assert!(reclamation.warning.is_none());
    assert_eq!(staging_entries(), staging_before);
}

#[test]
fn contended_scrub_stays_pending_until_quiescent_zero_deletion_run() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let peer = fixture(&path);
    let report = retain(&path, &root, ByteKind::Messages, false);
    assert_eq!(report.deleted_families, 2, "{report:?}");
    assert!(report.physical_scrub_pending);
    let pending: i64 = peer
        .query_row(
            "SELECT pending FROM session_retention_scrub_state WHERE id = 1",
            (),
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(pending, 1);
    let mut category = CategoryReport::inactive(CategoryState::Active);
    category.physical_scrub_pending = report.physical_scrub_pending;
    let json = serde_json::to_value(&category).unwrap();
    assert_eq!(json["physicalScrubPending"], serde_json::Value::Bool(true));
    let reclamation = ReclamationReport::observe_with_scrub_pending(&path, 0, false, true);
    assert_eq!(
        reclamation.warning.as_deref(),
        Some(PHYSICAL_SCRUB_PENDING_WARNING)
    );
    drop(peer);
    assert!(has_sentinels(&path));

    let retry = retain(&path, &root, ByteKind::Messages, false);
    assert_eq!(retry.deleted_families, 0, "{retry:?}");
    assert!(!retry.physical_scrub_pending);
    assert!(!read_pending(&path).unwrap());
    assert!(!has_sentinels(&path));
    let mut category = CategoryReport::inactive(CategoryState::Active);
    category.physical_scrub_pending = retry.physical_scrub_pending;
    let json = serde_json::to_value(&category).unwrap();
    assert!(json.get("physicalScrubPending").is_none());
}

#[test]
fn ordinary_wal_traffic_after_completed_scrub_is_not_pending() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    drop(fixture(&path));
    assert!(!retain(&path, &root, ByteKind::Messages, false).physical_scrub_pending);
    assert!(!read_pending(&path).unwrap());

    let peer = TestDb::open(&path).unwrap();
    peer.execute_batch("CREATE TABLE side(value TEXT); INSERT INTO side VALUES('ordinary');")
        .unwrap();
    assert!(std::fs::metadata(wal(&path)).unwrap().len() > 0);
    let report = retain(&path, &root, ByteKind::Messages, false);
    assert_eq!(report.deleted_families, 0, "{report:?}");
    assert!(!report.physical_scrub_pending);
    let mut category = CategoryReport::inactive(CategoryState::Active);
    category.physical_scrub_pending = report.physical_scrub_pending;
    assert!(!category.physical_scrub_pending);
    let reclamation = ReclamationReport::observe_with_scrub_pending(
        &path,
        0,
        false,
        report.physical_scrub_pending,
    );
    assert!(reclamation.warning.is_none());
    drop(peer);
}

#[test]
fn dry_run_never_writes_main_or_wal() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    drop(fixture(&path));
    let main_before = std::fs::read(&path).unwrap();
    let wal_before = std::fs::read(wal(&path)).ok();
    for kind in [ByteKind::Messages, ByteKind::Results] {
        let report = retain(&path, &root, kind, true);
        assert!(!report.physical_scrub_pending);
        assert_eq!(report.deleted_families, 0);
        assert_eq!(std::fs::read(&path).unwrap(), main_before);
        assert_eq!(std::fs::read(wal(&path)).ok(), wal_before);
    }
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(&path).unwrap();
    let scrub_table: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM sqlite_schema WHERE name='session_retention_scrub_state'",
            (),
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(scrub_table, 0);
    assert!(has_sentinels(&path));
}
