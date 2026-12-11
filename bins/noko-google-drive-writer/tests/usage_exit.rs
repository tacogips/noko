use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["folders", "create", "--invalid-option"],
        vec!["folders", "create", "--name"],
        vec!["folders", "create", "--name", "--dry-run"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-drive-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-drive-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "folders",
            "create",
            "--name",
            "fixture",
            "--parent-id",
            "fixture",
            "--dry-run",
        ])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
}
