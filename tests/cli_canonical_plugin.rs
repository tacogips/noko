use std::{path::Path, process::Command};

#[test]
fn linked_custom_id_runs_in_workflow() {
    let home = tempfile::tempdir_in("/tmp").unwrap();
    let home_path = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/fixtures/impl11-canonical/custom");
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env("HOME", &home_path)
            .current_dir(&home_path)
            .args(args)
            .output()
            .unwrap()
    };
    let plugin = fixture.join("plugin");
    let linked = run(&["plugin", "link", plugin.to_str().unwrap()]);
    assert!(
        linked.status.success(),
        "{}",
        String::from_utf8_lossy(&linked.stderr)
    );
    let workflows = fixture.join("noko/workflow");
    let sessions = home_path.join("sessions");
    let output = run(&[
        "workflow",
        "run",
        "fixture",
        "--workflow-definition-dir",
        workflows.to_str().unwrap(),
        "--session-store",
        sessions.to_str().unwrap(),
        "--output",
        "json",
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
    assert!(
        !home_path
            .join(".noko/nokoapp/plugin/plugin-api.sock")
            .exists()
    );
}

#[test]
fn non_plugin_workflow_runs_with_plugin_socket_in_use() {
    let home = tempfile::tempdir_in("/tmp").unwrap();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"));
    let link = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .current_dir(&root)
        .args(["plugin", "link"])
        .arg(fixture.join("testdata/parity/fixtures/impl11-canonical/custom/plugin"))
        .output()
        .unwrap();
    assert!(
        link.status.success(),
        "{}",
        String::from_utf8_lossy(&link.stderr)
    );
    let socket = root.join(".noko/nokoapp/plugin/plugin-api.sock");
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(
        root.join(".noko/nokoapp"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::set_permissions(
        socket.parent().unwrap(),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let plugin_workflows =
        fixture.join("testdata/parity/fixtures/impl11-canonical/custom/noko/workflow");
    let blocked = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .current_dir(&root)
        .args(["workflow", "run", "fixture", "--workflow-definition-dir"])
        .arg(&plugin_workflows)
        .arg("--session-store")
        .arg(root.join("plugin-sessions"))
        .output()
        .unwrap();
    assert!(!blocked.status.success());
    let diagnostic = format!(
        "{} {}",
        String::from_utf8_lossy(&blocked.stdout),
        String::from_utf8_lossy(&blocked.stderr)
    );
    assert!(diagnostic.contains("plugin socket in use"), "{diagnostic}");
    assert!(diagnostic.contains("--endpoint"), "{diagnostic}");
    let workflow = fixture.join("tests/fixtures/run/overrides");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .current_dir(&root)
        .arg("run")
        .arg(&workflow)
        .arg("--mock-scenario")
        .arg(workflow.join("scenario.json"))
        .arg("--session-store")
        .arg(root.join("sessions"))
        .args(["--output", "json"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed", "{result}");
}
