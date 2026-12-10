#![forbid(unsafe_code)]

#[test]
fn redaction_failure_exits_two() {
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-google-service-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_GOOGLE_SERVICE_FAKE_ACCESS_TOKEN", "A")
        .args(["services", "list"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("Response redaction failed"));
}
