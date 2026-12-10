use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["--unknown", "value"],
        vec!["--state-dir"],
        vec!["--state-dir", "--other"],
    ] {
        let output = Command::new(env!(
            "CARGO_BIN_EXE_noko-meta-marketing-trusted-head-broker"
        ))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(&args)
        .output()
        .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains("denied"));
    }
}
