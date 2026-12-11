#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn base_url_override_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-service-writer"))
        .args([
            "services",
            "enable",
            "--project",
            "test-project",
            "--service",
            "example.googleapis.com",
            "--base-url",
            "http://127.0.0.1:1234",
        ])
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path())
        .output()
        .expect("execute writer");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("Unknown flag"));
}
