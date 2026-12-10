#![cfg(unix)]
#![forbid(unsafe_code)]

use std::{fs, os::unix::fs::PermissionsExt, process::Command};

#[test]
fn upstream_configuration_rejects_unsafe_endpoints() {
    let home = tempfile::tempdir().unwrap();
    let config_path = home.path().join("config.json");
    let mut config = serde_json::json!({
        "listener": {"bindAddr":"127.0.0.1:0", "developmentPlaintext":true},
        "limits": {"maxHeaderBytes":8192, "maxObjectBytes":4096, "maxChunkBytes":1024,
                   "maxInFlightBytes":8192, "maxConcurrentRequests":4, "maxXmlBytes":4096},
        "addressingStyles": ["path"],
        "backend": {"kind":"s3", "endpoint":"https://storage.example.test",
                    "region":"us-east-1", "stagingDir":home.path().join("staging")}
    });
    let valid: noko_plugin_s3_config::S3Config = serde_json::from_value(config.clone()).unwrap();
    assert!(valid.validate().is_ok());
    for endpoint in [
        "http://example.invalid",
        "https://user@example.invalid",
        "https://example.invalid?x=1",
        "https://example.invalid#fragment",
    ] {
        config["backend"]["endpoint"] = endpoint.into();
        fs::write(&config_path, config.to_string()).unwrap();
        fs::set_permissions(&config_path, fs::Permissions::from_mode(0o600)).unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko-s3"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(["check", "--config"])
            .arg(&config_path)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1), "{endpoint}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid configuration"),
            "{endpoint}: {output:?}"
        );
    }
}
