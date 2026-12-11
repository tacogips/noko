//! Cancellation must not cost a thread per database. This file holds a single
//! test so that no sibling test changes the process thread count.
#![cfg(any(target_os = "linux", target_os = "macos"))]
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use tokio_util::sync::CancellationToken;

#[cfg(target_os = "linux")]
fn thread_count() -> usize {
    std::fs::read_dir("/proc/self/task").unwrap().count()
}

#[cfg(target_os = "macos")]
fn thread_count() -> usize {
    let output = std::process::Command::new("/bin/ps")
        .args(["-M", "-p", &std::process::id().to_string()])
        .output()
        .unwrap();
    assert!(output.status.success());
    // One header line, then one line per thread.
    String::from_utf8_lossy(&output.stdout).lines().count() - 1
}

#[test]
fn open_databases_do_not_add_threads() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let token = CancellationToken::new();
    let before = thread_count();
    let databases: Vec<_> = (0..32)
        .map(|index| {
            Database::open(
                &base.join(format!("db{index}")),
                OpenMode::ReadWriteCreate,
                &SqliteOptions::default(),
                token.clone(),
            )
            .unwrap()
        })
        .collect();
    let during = thread_count();
    assert!(
        during < before + 8,
        "{} databases grew threads from {before} to {during}",
        databases.len()
    );
}
