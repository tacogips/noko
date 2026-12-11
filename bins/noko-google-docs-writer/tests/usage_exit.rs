use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["document", "create", "--invalid-option"],
        vec!["document", "create", "--title"],
        vec!["document", "create", "--title", "--dry-run"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "create", "--title", "fixture", "--dry-run"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
}
