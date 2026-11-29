#![cfg(unix)]
use noko_fsafe::Root;
use noko_retention::gc_handover::collect_handovers;
use rusqlite::Connection;
use std::os::unix::fs::symlink;

#[test]
fn missing_database_and_live_legacy_task_protect_handovers() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap();
    let base = path.join("sessions/handovers");
    for task in ["live", "terminal", "orphan"] {
        std::fs::create_dir_all(base.join(task)).unwrap();
        std::fs::write(base.join(task).join("packet"), "x").unwrap();
    }
    std::fs::create_dir_all(path.join("sessions/payloads")).unwrap();
    symlink(path.join("sessions/payloads"), base.join("link")).unwrap();
    let root = Root::open(&path, false, None).unwrap();
    let missing = path.join("missing.sqlite");
    assert!(collect_handovers(&root, &[missing]).database_unavailable);
    assert!(base.join("orphan").exists());
    let first = path.join("first.sqlite");
    let second = path.join("second.sqlite");
    for db in [&first, &second] {
        let conn = Connection::open(db).unwrap();
        conn.execute_batch("CREATE TABLE work_tasks (id TEXT PRIMARY KEY, state TEXT NOT NULL)")
            .unwrap();
    }
    let conn = Connection::open(&first).unwrap();
    conn.execute(
        "INSERT INTO work_tasks VALUES ('terminal','succeeded'), ('live','failed')",
        [],
    )
    .unwrap();
    drop(conn);
    let conn = Connection::open(&second).unwrap();
    conn.execute("INSERT INTO work_tasks VALUES ('live','running')", [])
        .unwrap();
    drop(conn);
    let report = collect_handovers(&root, &[first, second]);
    assert!(!report.database_unavailable);
    assert_eq!(report.removed.len(), 2);
    assert!(base.join("live").exists());
    assert!(base.join("link").is_symlink());
    assert!(path.join("sessions/payloads").exists());
}

#[test]
fn corrupt_database_preserves_all_handovers() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap();
    std::fs::create_dir_all(path.join("sessions/handovers/orphan")).unwrap();
    let bad = path.join("broken.sqlite");
    std::fs::write(&bad, b"not a sqlite database").unwrap();
    let root = Root::open(&path, false, None).unwrap();
    let report = collect_handovers(&root, &[bad]);
    assert!(report.database_unavailable);
    assert!(report.removed.is_empty());
    assert!(path.join("sessions/handovers/orphan").exists());
}
