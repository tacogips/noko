#![forbid(unsafe_code)]
use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_error() {
    let home = tempfile::tempdir().expect("temporary home");
    for args in [
        &["--unknown"][..],
        &["info", "--output"],
        &["info", "--output", "--other"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
            .args(args)
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path())
            .output()
            .expect("execute binary");
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid command or arguments"),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .arg("--help")
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path())
        .output()
        .expect("execute help");
    assert!(output.status.success());
    assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
}
