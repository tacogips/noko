use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["spreadsheet", "get", "--invalid-option"],
        vec!["spreadsheet", "get", "--spreadsheet-id"],
        vec!["spreadsheet", "get", "--spreadsheet-id", "--dry-run"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "spreadsheet",
            "get",
            "--spreadsheet-id",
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
