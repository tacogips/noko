use std::process::Command;

#[test]
fn invalid_option_values_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (args, diagnostic) in [
        (vec!["--unknown"], "unknown option"),
        (vec!["--config"], "missing option value"),
        (vec!["--config", "--yes"], "missing option value"),
        (vec!["--config", "--help"], "missing option value"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-instagram-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-instagram-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .arg("--help")
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
    let output = Command::new(env!("CARGO_BIN_EXE_noko-instagram-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["--yes", "--help"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "help after boolean: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
}
