use std::process::Command;

#[test]
fn rejects_unsafe_environment_origins_before_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    for origin in [
        "http://localhost",
        "http://example.invalid",
        "https://user@example.invalid",
        "https://@example.invalid",
        "https://example.invalid?x=1",
        "https://example.invalid#x",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("X_GW_TOKEN", "synthetic-token")
            .env("NOKO_X_API_BASE_URL", origin)
            .args([
                "graphql",
                "query",
                "mutation { hideReply(postId: \"42\", hidden: true) { ok payload } }",
                "--json",
            ])
            .output()
            .expect("run writer");
        assert!(!output.status.success(), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("VALIDATION_ERROR")
                || String::from_utf8_lossy(&output.stderr).contains("VALIDATION_ERROR"),
            "{origin}: {output:?}"
        );
    }
}
