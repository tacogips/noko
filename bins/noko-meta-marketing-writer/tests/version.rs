#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn version_flags_print_build_version() {
    for flag in ["--version", "-V"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"))
            .arg(flag)
            .output()
            .expect("execute binary");
        assert!(output.status.success());
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            include_str!("../../../VERSION").trim()
        );
        assert!(output.stderr.is_empty());
    }
}
