#![forbid(unsafe_code)]

#[test]
fn redaction_failure_exits_two_without_provider_output() {
    let home = tempfile::tempdir().unwrap();
    let payload = home.path().join("payload.json");
    std::fs::write(&payload, r#"{"message":"R"}"#).unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-thread-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("THREADS_APP_SECRET", "R")
        .arg("webhook-parse")
        .arg("--file")
        .arg(payload)
        .args(["--unverified", "true"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
}
