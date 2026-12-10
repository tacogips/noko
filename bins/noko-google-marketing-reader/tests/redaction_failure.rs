#![forbid(unsafe_code)]

#[test]
fn redaction_failure_exits_two_without_output() {
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-google-marketing-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN", "A")
        .args([
            "admob",
            "network-report",
            "--account",
            "fixture",
            "--version",
            "invalid",
            "--request-json",
            "{}",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("Response redaction failed"));
}
