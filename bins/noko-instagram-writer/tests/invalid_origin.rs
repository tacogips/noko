#![cfg(feature = "mock-provider")]
#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn mock_origin_rejects_unsafe_urls() {
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.toml");
    std::fs::write(&config, "default_credential = \"one\"\n[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"write\"\naccess_token_ref = \"env:TEST_TOKEN\"\n").unwrap();
    for origin in [
        "http://example.invalid",
        "http://user@127.0.0.1:1",
        "http://127.0.0.1:1?x=1",
        "http://127.0.0.1:1#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-instagram-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("TEST_TOKEN", "synthetic-token")
            .env("NOKO_INSTAGRAM_MOCK_ORIGIN", origin)
            .arg("--config")
            .arg(&config)
            .args(["moderate", "delete", "123", "--yes"])
            .output()
            .unwrap();
        assert!(!output.status.success(), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("CONFIG_INVALID"),
            "{origin}: {output:?}"
        );
    }
}
