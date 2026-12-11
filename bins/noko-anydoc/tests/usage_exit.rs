use std::{
    fs,
    io::Write,
    process::{Command, Stdio},
};

#[test]
fn convert_rejects_invalid_options_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    fs::write(home.path().join("fixture.csv"), "name,value\nalpha,42\n").unwrap();
    for invalid in [
        vec!["--unknown"],
        vec!["--allowed-root"],
        vec!["--allowed-root", "--json"],
        vec!["--anydoc-bin", "--json"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-anydoc"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .current_dir(home.path())
            .args(["convert", "fixture.csv"])
            .args(&invalid)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{invalid:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalidArgument"),
            "{invalid:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-anydoc"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .current_dir(home.path())
        .args(["convert", "fixture.csv", "--allowed-root", "."])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("alpha"));
}

#[test]
fn workflow_convert_rejects_malformed_options() {
    let home = tempfile::tempdir().unwrap();
    fs::write(home.path().join("fixture.csv"), "name,value\nalpha,42\n").unwrap();
    for invalid in [
        vec!["--unknown"],
        vec!["--allowed-root"],
        vec!["--allowed-root", "--json"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-anydoc"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .current_dir(home.path())
            .arg("workflow-convert")
            .args(&invalid)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{invalid:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalidArgument"),
            "{invalid:?}: {output:?}"
        );
    }
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko-anydoc"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .current_dir(home.path())
        .arg("workflow-convert")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(br#"{"addon":{"inputs":{"paths":["fixture.csv"]}}}"#)
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "positive control: {output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("alpha"));
}
