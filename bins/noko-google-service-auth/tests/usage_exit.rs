#![forbid(unsafe_code)]
use std::process::Command;

#[test]
fn unknown_command_exits_with_usage_error() {
    let home = tempfile::tempdir().expect("temporary home");
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko-google-service-auth"))
            .args(args)
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path())
            .output()
            .expect("execute binary")
    };
    let error = invoke(&["--invalid-option"]);
    assert_eq!(error.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&error.stderr).contains("Unknown command"));
    let help = invoke(&["--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("Google Service commands"));
}
