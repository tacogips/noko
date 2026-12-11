#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn help_succeeds_before_argument_parsing() {
    for command in [
        &[][..],
        &["graphql", "query"][..],
        &["sdk-query"][..],
        &["collect"][..],
        &["digest"][..],
        &["stream", "sample"][..],
        &["stream", "filtered"][..],
        &["capabilities", "list"][..],
        &["health"][..],
        &["version"][..],
    ] {
        for flag in ["-h", "--help", "help"] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-x-reader"))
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
