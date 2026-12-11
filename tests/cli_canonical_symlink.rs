#[cfg(unix)]
#[test]
fn plugin_workflow_runs_through_symlinked_binary_directory() {
    use std::{os::unix::fs::symlink, path::Path, process::Command};

    let temp = tempfile::Builder::new()
        .prefix("nk-can-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let root = temp.path().canonicalize().unwrap();
    let executable = Path::new(env!("CARGO_BIN_EXE_noko"));
    let linked_dir = root.join("bin");
    symlink(executable.parent().unwrap(), &linked_dir).unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/fixtures/impl11-canonical/custom");
    let run = |args: &[&std::ffi::OsStr]| {
        Command::new(linked_dir.join("noko"))
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .args(args)
            .output()
            .unwrap()
    };
    let plugin = fixture.join("plugin");
    let linked = run(&["plugin".as_ref(), "link".as_ref(), plugin.as_os_str()]);
    assert!(
        linked.status.success(),
        "{}",
        String::from_utf8_lossy(&linked.stderr)
    );

    let workflows = fixture.join("noko/workflow");
    let sessions = root.join("sessions");
    let output = run(&[
        "workflow".as_ref(),
        "run".as_ref(),
        "fixture".as_ref(),
        "--workflow-definition-dir".as_ref(),
        workflows.as_os_str(),
        "--session-store".as_ref(),
        sessions.as_os_str(),
        "--output".as_ref(),
        "json".as_ref(),
    ]);
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed", "{result}");
    assert_eq!(
        result["output"],
        serde_json::json!({"value": 42}),
        "{result}"
    );
}
