#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn help_succeeds_before_argument_parsing() {
    for command in [&[] as &[&str]] {
        for flag in ["-h", "--help", "help"] {
            let output = Command::new(env!(
                "CARGO_BIN_EXE_noko-meta-marketing-trusted-head-broker"
            ))
            .args(command)
            .arg(flag)
            .env("HOME", std::env::temp_dir())
            .env("NOKO_STATE_DIR", std::env::temp_dir())
            .output()
            .expect("execute help");
            assert!(output.status.success(), "{command:?} {flag}: {output:?}");
            assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
        }
    }
}

#[test]
fn base_url_override_is_rejected() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!(
        "CARGO_BIN_EXE_noko-meta-marketing-trusted-head-broker"
    ))
    .args(["--base-url", "http://127.0.0.1:1234"])
    .env("HOME", home.path())
    .env("NOKO_STATE_DIR", home.path())
    .output()
    .expect("execute broker");
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("broker configuration or request denied")
    );
}
