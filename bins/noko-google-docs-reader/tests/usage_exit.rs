use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = std::env::temp_dir().join(format!("noko-docs-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    for args in [
        vec!["--invalid-option"],
        vec!["document", "get", "--document-id"],
        vec!["document", "get", "--document-id", "--dry-run"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
            .env_clear()
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
    }
    std::fs::remove_dir_all(home).unwrap();
}
