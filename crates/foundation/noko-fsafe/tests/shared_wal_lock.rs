#![cfg(unix)]

use std::fs::OpenOptions;

use noko_fsafe::shared_wal::{file_lock, file_unlock};

#[test]
fn whole_file_lock_conflicts_across_processes() {
    const CHILD_PATH: &str = "NOKO_SHARED_WAL_LOCK_TEST_PATH";
    if let Some(path) = std::env::var_os(CHILD_PATH) {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(path)
            .unwrap();
        let error = file_lock(&file, true).unwrap_err();
        assert!(matches!(
            error.raw_os_error(),
            Some(libc::EACCES) | Some(libc::EAGAIN)
        ));
        return;
    }
    let file = tempfile::NamedTempFile::new().unwrap();
    file_lock(file.as_file(), true).unwrap();
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("whole_file_lock_conflicts_across_processes")
        .env(CHILD_PATH, file.path())
        .status()
        .unwrap();
    assert!(status.success());
    file_unlock(file.as_file()).unwrap();
}
