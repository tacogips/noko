use std::process::Command;

#[test]
fn request_flags_reject_invalid_arguments_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (args, diagnostic) in [
        (
            vec!["projects", "delete", "--unknown", "value"],
            "Unknown flag",
        ),
        (
            vec!["projects", "delete", "--project"],
            "Flag requires a value",
        ),
        (
            vec!["projects", "delete", "--project", "--other"],
            "Flag requires a value",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-service-deleter"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GOOGLE_SERVICE_ACCESS_TOKEN", "synthetic-test-token")
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {output:?}"
        );
    }
}
