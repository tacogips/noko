#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn help_as_option_value_is_a_usage_error() {
    let output = Command::new(env!("CARGO_BIN_EXE_noko-tiktok-business-reader"))
        .args(["config", "validate", "--config", "--help"])
        .env_clear()
        .env("HOME", std::env::temp_dir())
        .env("NOKO_STATE_DIR", std::env::temp_dir())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn help_succeeds_before_argument_parsing() {
    for command in [
        &[][..],
        &["catalog", "show"][..],
        &["config", "validate"][..],
        &["advertisers", "list"][..],
        &["advertisers", "get"][..],
        &["campaigns", "list"][..],
        &["adgroups", "list"][..],
        &["ads", "list"][..],
        &["reports", "integrated"][..],
    ] {
        for flag in ["-h", "--help", "help"] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-tiktok-business-reader"))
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
