use std::process::Command;

#[test]
fn request_options_reject_invalid_arguments_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (invalid, diagnostic) in [
        (vec!["--unknown", "value"], "invalid writer option"),
        (vec!["--profile"], "missing writer option value"),
        (vec!["--profile", "--other"], "invalid writer option"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-tiktok-business-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(["campaigns", "status", "update"])
            .args(&invalid)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{invalid:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{invalid:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-tiktok-business-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["catalog", "show"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
}
