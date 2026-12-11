#![cfg(feature = "mock-provider")]
#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn mock_origin_rejects_untrusted_urls_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    for origin in [
        "http://example.invalid:1234/",
        "http://@127.0.0.1:1234/",
        "http://127.0.0.1:1234/?x=1",
        "http://127.0.0.1:1234/#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_META_MOCK_ORIGIN", origin)
            .env("META_ACCESS_TOKEN", "synthetic-token")
            .args(["graph", "get", "--api-version", "v25.0", "--path", "123"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid mock origin"),
            "{origin}: {output:?}"
        );
    }
}
