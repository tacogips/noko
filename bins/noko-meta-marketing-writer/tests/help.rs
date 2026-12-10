#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn help_succeeds_before_argument_parsing() {
    for command in [
        &[][..],
        &["graph", "post"][..],
        &["plan", "apply"][..],
        &["plan", "reconcile"][..],
    ] {
        for flag in ["-h", "--help", "help"] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"))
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
    let plan = home
        .path()
        .canonicalize()
        .expect("canonical home")
        .join("plan.json");
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"));
    command
        .args([
            "graph",
            "post",
            "--account",
            "act_1",
            "--path",
            "act_1/campaigns",
            "--body",
            "{}",
            "--plan-out",
        ])
        .arg(&plan)
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path());
    assert!(command.output().expect("execute baseline").status.success());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"))
        .args([
            "graph",
            "post",
            "--account",
            "act_1",
            "--path",
            "act_1/campaigns",
            "--body",
            "{}",
            "--plan-out",
        ])
        .arg(&plan)
        .args(["--base-url", "http://127.0.0.1:1234"])
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path())
        .output()
        .expect("execute writer");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("invalidArgument"));
}
