#[test]
fn subscription_mutations_require_confirmation_before_configuration() {
    let home = tempfile::tempdir().unwrap();
    for action in ["subscribe", "delete"] {
        let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-instagram-writer"))
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args([
                "--config",
                "/nonexistent/noko-test-config",
                "subscriptions",
                action,
                "--account",
                "123",
            ])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(4));
        let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error["error"]["code"], "CONFIRMATION_REQUIRED");
    }
}
