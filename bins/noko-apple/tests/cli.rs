use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko-apple"))
        .env_remove("APPLE_GATEWAY_CONFIG")
        .env_remove("APPLE_GATEWAY_CACHE_DIR")
        .args(args)
        .output()
        .unwrap()
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8(bytes.to_vec()).unwrap()
}

#[test]
fn help_version_and_errors_have_public_names() {
    let help = run(&["--help"]);
    assert!(help.status.success());
    let help = text(&help.stdout);
    assert!(help.contains("Usage: noko-apple"), "{help}");
    for command in [
        "config validate",
        "permissions status",
        "file download",
        "cache prune",
    ] {
        assert!(help.contains(command), "missing {command}: {help}");
    }
    assert!(help.contains("permissions request"));
    assert!(help.contains("graphql"));
    assert!(help.contains("schema"));
    let version = run(&["version"]);
    assert!(version.status.success());
    let envelope: serde_json::Value = serde_json::from_slice(&version.stdout).unwrap();
    assert!(envelope["data"]["version"].is_string());
    assert_eq!(envelope["errors"], serde_json::json!([]));
    let error = run(&["invalid"]);
    assert_eq!(error.status.code(), Some(2));
    assert!(text(&error.stderr).contains("INVALID_ARGUMENT"));
    for output in [help, text(&version.stdout), text(&error.stderr)] {
        assert!(!output.to_ascii_lowercase().contains("gateway"));
    }
}

#[test]
fn config_validate_uses_owned_fixture() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("config.toml");
    std::fs::write(&path, "").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = run(&["--config", path.to_str().unwrap(), "config", "validate"]);
    assert!(output.status.success(), "{output:?}");
    let envelope: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["data"]["valid"], true);
}

#[test]
fn missing_config_fails() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("missing.toml");
    let output = run(&["--config", path.to_str().unwrap(), "config", "validate"]);
    assert_eq!(output.status.code(), Some(3));
    assert!(text(&output.stderr).contains("INVALID_CONFIG"));
}

#[cfg(target_os = "macos")]
#[test]
fn cache_prune_removes_owned_files() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("cached");
    std::fs::write(&file, b"fixture").unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-apple"))
        .env_remove("APPLE_GATEWAY_CACHE_DIR")
        .env("NOKO_APPLE_CACHE_DIR", dir.path())
        .args(["cache", "prune"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let envelope: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(envelope["data"].is_object());
    assert_eq!(envelope["errors"], serde_json::json!([]));
    assert!(!file.exists());
}

#[cfg(target_os = "macos")]
#[test]
fn file_download_reads_signed_fixture() {
    use noko_plugin_apple_filestore::{CacheStore, DownloadKey, HmacKeyCodec, KeyCodec};
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let cache = dir.path().join("cache");
    std::fs::create_dir(&cache).unwrap();
    CacheStore::open(&cache)
        .unwrap()
        .write("fixture.txt", b"fixture content")
        .unwrap();
    let config = dir.path().join("config.toml");
    let secret = "01234567890123456789012345678901";
    std::fs::write(
        &config,
        format!("[storage]\ndownload_secret = '{secret}'\n"),
    )
    .unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let codec = HmacKeyCodec::new(secret.as_bytes()).unwrap();
    let token = codec
        .sign(&DownloadKey {
            domain: "test".into(),
            item_id: "fixture".into(),
            filename: "fixture.txt".into(),
            expires_at: i64::MAX,
        })
        .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-apple"))
        .env_remove("APPLE_GATEWAY_CONFIG")
        .env_remove("APPLE_GATEWAY_CACHE_DIR")
        .env("NOKO_APPLE_CACHE_DIR", &cache)
        .args([
            "--config",
            config.to_str().unwrap(),
            "file",
            "download",
            &token,
        ])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let envelope: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["data"]["filename"], "fixture.txt");
    assert_eq!(envelope["data"]["content_base64"], "Zml4dHVyZSBjb250ZW50");
    assert_eq!(envelope["errors"], serde_json::json!([]));
}

#[cfg(target_os = "macos")]
#[test]
fn file_download_rejects_invalid_key() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.toml");
    std::fs::write(
        &config,
        "[storage]\ndownload_secret = '01234567890123456789012345678901'\n",
    )
    .unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = run(&[
        "--config",
        config.to_str().unwrap(),
        "file",
        "download",
        "invalid",
    ]);
    assert_eq!(output.status.code(), Some(2));
    assert!(text(&output.stderr).contains("INVALID_DOWNLOAD_KEY"));
}

#[test]
fn bundle_plist_has_expected_identifier() {
    assert!(
        noko_plugin_apple_notifier_helper::APPLE_INFO_PLIST.contains("com.tacogips.noko-apple")
    );
}
