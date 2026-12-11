#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn version_flags_print_build_version() {
    for flag in ["--version", "-V"] {
        let output = Command::new(env!(
            "CARGO_BIN_EXE_noko-meta-marketing-trusted-head-broker"
        ))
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

#[test]
fn version_with_extra_arguments_is_denied_uniformly() {
    let output = Command::new(env!(
        "CARGO_BIN_EXE_noko-meta-marketing-trusted-head-broker"
    ))
    .args(["--version", "extra"])
    .output()
    .expect("execute binary");
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        r#"{"ok":false,"error":"broker configuration or request denied"}"#
    );
}
