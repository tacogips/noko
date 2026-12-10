#![forbid(unsafe_code)]
use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_error() {
    let home = tempfile::tempdir().expect("temporary home");
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko-s3"))
            .args(args)
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path())
            .output()
            .expect("execute binary")
    };
    for args in [
        &["--unknown"][..],
        &["check", "--config"],
        &["check", "--config", "--other"],
    ] {
        let output = invoke(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid command or arguments"),
            "{args:?}: {output:?}"
        );
    }
    let help = invoke(&["--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("Usage:"));
}
