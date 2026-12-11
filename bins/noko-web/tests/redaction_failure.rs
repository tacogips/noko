#![forbid(unsafe_code)]

use std::io::Write;

#[test]
fn collect_redaction_failure_exits_two_without_output() {
    let home = tempfile::tempdir().unwrap();
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_noko-web"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("FIXTURE_SECRET", "R")
        .arg("collect")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(br#"{"action":"compact-state","options":{"kind":"index","url":"https://example.com/","start":"2025-01-01T00:00:00Z","end":"2025-01-02T00:00:00Z","index":{"linkPattern":"^/articles/.*$"},"previous":{"custom":"R"}}}"#).unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("REDACTION_FAILURE"));
}

#[test]
fn strategy_show_scrubs_stored_secrets_in_subprocess_output() {
    let home = tempfile::tempdir().unwrap();
    let db = home.path().canonicalize().unwrap().join("strategy.sqlite3");
    let mut store = noko_plugin_web_store::StrategyStore::open(&db).unwrap();
    store
        .save("fixture", r#"{"credential":"synthetic-secret-value"}"#)
        .unwrap();
    drop(store);
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-web"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("WEB_GATEWAY_DB", &db)
        .env("FIXTURE_SECRET", "synthetic-secret-value")
        .args(["strategy", "show", "fixture"])
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(!String::from_utf8_lossy(&output.stdout).contains("synthetic-secret-value"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("synthetic-secret-value"));
    assert!(String::from_utf8_lossy(&output.stdout).contains("[REDACTED]"));
}
