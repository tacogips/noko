#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use std::path::Path;

#[test]
fn linked_custom_id_runs_in_workflow() {
    let env = IsolatedNokoEnv::new();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/fixtures/impl11-canonical/custom");
    let run = |args: &[&str]| env.command().args(args).output().unwrap();
    let plugin = fixture.join("plugin");
    let linked = run(&["plugin", "link", plugin.to_str().unwrap()]);
    assert!(
        linked.status.success(),
        "{}",
        String::from_utf8_lossy(&linked.stderr)
    );
    env.register_workflow_path(&fixture.join("noko/workflow/fixture"));
    let output = run(&["workflow", "run", "fixture", "--output", "json"]);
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
        !env.home_dir()
            .join(".noko/nokoapp/plugin/plugin-api.sock")
            .exists()
    );
}

#[test]
fn non_plugin_workflow_runs_with_plugin_socket_in_use() {
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"));
    let link = env
        .command()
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
    env.register_workflow_path(
        &fixture.join("testdata/parity/fixtures/impl11-canonical/custom/noko/workflow/fixture"),
    );
    let blocked = env
        .command()
        .args(["workflow", "run", "fixture"])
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
    env.register_workflow_path(&workflow);
    let output = env
        .command()
        .arg("run")
        .arg("overrides")
        .arg("--mock-scenario")
        .arg(workflow.join("scenario.json"))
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
