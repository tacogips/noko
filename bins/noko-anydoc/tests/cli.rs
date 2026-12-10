#![forbid(unsafe_code)]
use std::{
    fs,
    io::Write,
    process::{Command, Stdio},
};

fn command() -> Command {
    thread_local! {
        static TEST_HOME: tempfile::TempDir = tempfile::tempdir().expect("temporary HOME");
    }
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_noko-anydoc"));
    TEST_HOME.with(|home| {
        cmd.env_remove("NOKO_ANYDOC_BIN")
            .env_remove("NOKO_PLUGIN_ID")
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"));
    });
    cmd
}
#[test]
fn help_formats_and_invalid_arguments() {
    let help = command().arg("--help").output().unwrap();
    assert!(help.status.success());
    assert!(String::from_utf8(help.stdout).unwrap().contains("convert"));
    let formats = command().arg("formats").output().unwrap();
    let value: serde_json::Value = serde_json::from_slice(&formats.stdout).unwrap();
    assert_eq!(value["formats"].as_array().unwrap().len(), 12);
    assert_eq!(command().arg("bogus").status().unwrap().code(), Some(2));
}
#[test]
fn csv_conversion_and_detect_use_fixture() {
    let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
    let path = dir.path().join("fixture.csv");
    fs::write(&path, "name,value\nalpha,42\n").unwrap();
    let output = command().arg("convert").arg(&path).output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(value["markdown"].as_str().unwrap().contains("alpha"));
    let output = command().arg("detect").arg(&path).output().unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()["format"],
        "csv"
    );
}
#[test]
fn workflow_converts_and_rejects_override() {
    let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
    fs::write(dir.path().join("one.csv"), "a,b\n1,2\n").unwrap();
    let request = serde_json::json!({"addon":{"inputs":{"paths":["one.csv","missing.csv"]},"config":{"continueOnError":true}},"stepId":"s"});
    let mut child = command()
        .current_dir(dir.path())
        .arg("workflow-convert")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(request.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["fileMarkdown"]["convertedCount"], 1);
    assert_eq!(value["fileMarkdown"]["failedCount"], 1);
    assert_eq!(value["when"]["has_failures"], true);
    assert_eq!(
        command()
            .arg("workflow-convert")
            .arg("--anydoc-bin")
            .arg("/bad")
            .status()
            .unwrap()
            .code(),
        Some(1)
    );
}

fn assert_policy_blocked(output: &std::process::Output) {
    assert_eq!(output.status.code(), Some(1));
    let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
    assert_eq!(error["error"]["kind"], "policyBlocked");
}

#[test]
fn plugin_mode_rejects_standalone_convert_and_binary_override() {
    let output = command()
        .env("NOKO_PLUGIN_ID", "test-plugin")
        .args(["convert", "missing.csv"])
        .output()
        .unwrap();
    assert_policy_blocked(&output);
    let output = command()
        .env("NOKO_PLUGIN_ID", "test-plugin")
        .args(["workflow-convert", "--anydoc-bin", "/synthetic/converter"])
        .output()
        .unwrap();
    assert_policy_blocked(&output);
}

#[test]
fn allowed_root_blocks_escape_and_sibling_paths() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("allowed");
    fs::create_dir(&root).unwrap();
    let outside = dir.path().join("outside.csv");
    fs::write(&outside, "synthetic,value\nalpha,42\n").unwrap();
    let output = command()
        .arg("convert")
        .arg(&outside)
        .arg("--allowed-root")
        .arg(&root)
        .output()
        .unwrap();
    assert_policy_blocked(&output);
    let output = command()
        .current_dir(&root)
        .args(["convert", "../outside.csv"])
        .output()
        .unwrap();
    assert_policy_blocked(&output);
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&outside, root.join("link.csv")).unwrap();
        let output = command()
            .arg("convert")
            .arg(root.join("link.csv"))
            .arg("--allowed-root")
            .arg(&root)
            .output()
            .unwrap();
        assert_policy_blocked(&output);
    }
}

#[cfg(unix)]
#[test]
fn operator_converter_is_executed_for_workflow() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let converter = dir.path().join("fake-converter");
    fs::write(&converter, "#!/bin/sh\nif [ \"$1\" = --version ]; then\n  printf '1.0 (anydoc 1.0)\\n'\nelse\n  printf '{\"markdown\":\"synthetic external output\"}'\nfi\n").unwrap();
    fs::set_permissions(&converter, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(dir.path().join("input.csv"), "synthetic,value\nalpha,42\n").unwrap();
    let request = serde_json::json!({"addon":{"inputs":{"paths":["input.csv"]}},"stepId":"test"});
    let mut child = command()
        .current_dir(dir.path())
        .env("NOKO_PLUGIN_ID", "test-plugin")
        .env("NOKO_ANYDOC_BIN", &converter)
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
        .write_all(request.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        value["markdown"]
            .as_str()
            .unwrap()
            .contains("synthetic external output")
    );
}
