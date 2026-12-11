#[test]
fn auth_and_upload_commands_are_dispatched() {
    let temp = tempfile::tempdir().unwrap();
    for args in [
        vec!["auth", "login", "--no-open"],
        vec!["auth", "status"],
        vec!["auth", "refresh"],
        vec!["auth", "logout"],
        vec!["video-upload"],
    ] {
        let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
            .args(args)
            .env_clear()
            .env("HOME", temp.path())
            .env("NOKO_YOUTUBE_AUTH_DIR", temp.path().join("auth"))
            .output()
            .unwrap();
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(!text.contains("not implemented"), "{text}");
    }
}

#[test]
fn write_reports_credential_resolution_failure_before_dispatch() {
    let temp = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
        .args([
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "synthetic",
            "--channel-id",
            "synthetic",
        ])
        .env_clear()
        .env("HOME", temp.path())
        .env("NOKO_YOUTUBE_AUTH_DIR", temp.path().join("missing"))
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(4));
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(error.contains("authentication"));
    assert!(error.contains("unable to read saved credentials"));
}
