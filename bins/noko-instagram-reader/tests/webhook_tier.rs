#[test]
fn reader_rejects_subscription_mutations() {
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-instagram-reader"))
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "subscriptions",
            "subscribe",
            "--account",
            "123",
            "--field",
            "comments",
            "--yes",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(5));
    let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
    assert_eq!(error["error"]["code"], "UNSUPPORTED");
}
