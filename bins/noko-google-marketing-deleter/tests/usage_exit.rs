use std::process::Command;

#[test]
fn auth_rejects_invalid_options_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (args, diagnostic) in [
        (vec!["auth", "login", "--unknown", "value"], "Unknown flag"),
        (vec!["auth", "login", "--product"], "Flag requires a value"),
        (
            vec!["auth", "login", "--product", "--other"],
            "Flag requires a value",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-marketing-deleter"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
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
