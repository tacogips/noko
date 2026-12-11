use std::process::Command;

#[test]
fn invalid_read_arguments_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (args, diagnostic) in [
        (vec!["--unknown"], "unknown or incomplete command"),
        (vec!["videos", "--id"], "invalid read options"),
        (vec!["videos", "--id", "--other"], "invalid read options"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error["kind"], "invalidArgument");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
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
}

#[test]
fn invalid_write_arguments_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec![
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "channel",
            "--unknown",
            "value",
        ],
        vec![
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "channel",
            "--channel-id",
        ],
        vec![
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "--other",
            "--channel-id",
            "channel",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error["kind"], "invalidArgument");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid write options"),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .arg("--help")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&output.stdout).contains("insert --scope"));
}
