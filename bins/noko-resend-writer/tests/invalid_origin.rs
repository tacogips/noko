use std::process::Command;

#[test]
fn rejects_unsafe_environment_origins_before_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    for origin in [
        "http://localhost",
        "http://example.invalid",
        "https://user@example.invalid",
        "https://example.invalid?x=1",
        "https://example.invalid#x",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-resend-writer"))
            .env_clear().env("HOME", home.path()).env("NOKO_STATE_DIR", home.path().join("state"))
            .env("RESEND_API_KEY", "synthetic-key").env("RESEND_BASE_URL", origin)
            .args(["emails", "send", "--json", r#"{"from":"sender@example.invalid","to":["recipient@example.invalid"],"subject":"test","text":"test"}"#]).output().expect("run writer");
        assert!(!output.status.success(), "{origin}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("RESEND_BASE_URL"),
            "{origin}: {output:?}"
        );
    }
}
