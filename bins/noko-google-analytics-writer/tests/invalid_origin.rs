#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn base_url_flag_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-analytics-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["graphql", "schema", "--base-url", "http://127.0.0.1:1234"])
        .output()
        .expect("run binary");
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("--base-url option is not supported"),
        "{output:?}"
    );
}
