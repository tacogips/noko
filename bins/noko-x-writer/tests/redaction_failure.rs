#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn marker_collision_suppresses_response_and_exits_two() {
    let home = tempfile::tempdir().expect("temporary home");
    let secret = "R";
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("X_GW_TOKEN", secret)
        .args(["graphql", "query"])
        .output()
        .expect("run writer");

    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8(output.stderr).expect("UTF-8 stderr");
    assert_eq!(stderr, "response redaction failed\n");
    assert!(!stderr.contains(secret));
}
