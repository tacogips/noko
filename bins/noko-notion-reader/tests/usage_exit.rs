#![forbid(unsafe_code)]
use std::process::Command;

#[test]
fn usage_errors_exit_two_before_server_start() {
    let home = tempfile::tempdir().expect("temporary home");
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"))
            .args(args)
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path())
            .output()
            .expect("execute binary")
    };
    let unknown = invoke(&["--unknown"]);
    assert_eq!(unknown.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&unknown.stderr).contains("unknown option: --unknown"),
        "{unknown:?}"
    );
    for (args, diagnostic) in [
        (&["serve", "--port"][..], "missing or invalid port value"),
        (&["serve", "--port", "--other"][..], "invalid port value"),
    ] {
        let output = invoke(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {output:?}"
        );
    }
    let help = invoke(&["--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("Usage:"));
}
