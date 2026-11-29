use noko_fsafe::Root;
use noko_retention::logplan::{LogEntry, LogPolicy, plan_logs, unlink_if_unchanged};
use std::io::Write;

#[test]
fn append_with_same_inode_preserves_log() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("log");
    std::fs::write(&path, b"first").unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    let entry = LogEntry {
        name: "log".into(),
        stat: root.stat_at("log").unwrap(),
    };
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap();
    file.write_all(b"more").unwrap();
    assert_eq!(
        entry.stat.info.identity,
        root.stat_at("log").unwrap().info.identity
    );
    assert!(!unlink_if_unchanged(&root, &entry).unwrap());
    assert!(path.exists());
}

#[test]
fn hidden_and_grace_entries_are_not_selected() {
    let dir = tempfile::tempdir().unwrap();
    for name in [".hidden", "recent", "old"] {
        std::fs::write(dir.path().join(name), b"123").unwrap();
    }
    let root = Root::open(dir.path(), false, None).unwrap();
    let mut entries: Vec<_> = [".hidden", "recent", "old"]
        .into_iter()
        .map(|name| LogEntry {
            name: name.into(),
            stat: root.stat_at(name).unwrap(),
        })
        .collect();
    entries[1].stat.mtime_ns = 99_999 * 1_000_000_000;
    entries[2].stat.mtime_ns = 0;
    let plan = plan_logs(
        entries,
        LogPolicy {
            max_age_seconds: None,
            max_bytes: Some(1),
            removal_limit: 2,
        },
        100_000,
    )
    .unwrap();
    assert_eq!(plan.before_bytes, 6);
    assert_eq!(plan.selected.len(), 1);
    assert_eq!(plan.selected[0].name, "old");
}
