#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn test_support_origin_rejects_unsafe_urls() {
    let home = tempfile::tempdir().unwrap();
    for origin in [
        "http://localhost",
        "http://example.invalid",
        "https://user@example.invalid",
        "https://@example.invalid",
        "https://example.invalid?x=1",
        "https://example.invalid#x",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-gmail-message-box"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GMAIL_ACCESS_TOKEN", "synthetic-test-token")
            .env("NOKO_GMAIL_TEST_API_ORIGIN", origin)
            .args(["graphql", "query", "{ message(id: \"abc\") }"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("Invalid test origin"),
            "{origin}: {output:?}"
        );
    }
}
