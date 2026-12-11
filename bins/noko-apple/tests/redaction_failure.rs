#![forbid(unsafe_code)]

#[test]
fn download_redaction_failure_exits_two_without_output() {
    use std::os::unix::fs::PermissionsExt;

    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.toml");
    std::fs::write(
        &config,
        "[storage]\ndownload_secret = '01234567890123456789012345678901'\n",
    )
    .unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-apple"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_APPLE_CACHE_DIR", home.path().join("cache"))
        .arg("--config")
        .arg(config)
        .args(["file", "download", "null"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("response redaction failed"));
}
