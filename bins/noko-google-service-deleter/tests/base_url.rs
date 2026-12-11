#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn base_url_override_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-service-deleter"))
        .args([
            "projects",
            "delete",
            "--project",
            "test-project",
            "--base-url",
            "http://127.0.0.1:1234",
        ])
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path())
        .env("NOKO_GOOGLE_SERVICE_ACCESS_TOKEN", "synthetic-token")
        .output()
        .expect("execute binary");
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("Unknown flag"),
        "{output:?}"
    );
}
