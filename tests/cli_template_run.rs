#[path = "support/short_socket.rs"]
mod short_socket;

use std::{path::Path, process::Command};

#[test]
fn run_renders_json_compose_input_template() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let socket_home = short_socket::home();
    let socket_home = socket_home.path().canonicalize().unwrap();
    let example = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/linear");
    let bundle = root.join("template-bundle");
    std::fs::create_dir(&bundle).unwrap();
    let mut workflow: serde_json::Value =
        serde_json::from_slice(&std::fs::read(example.join("workflow.json")).unwrap()).unwrap();
    workflow["nodes"][2]["config"]["payload"]["value"] = serde_json::json!("{{input.value}}");
    std::fs::write(
        bundle.join("workflow.json"),
        serde_json::to_vec(&workflow).unwrap(),
    )
    .unwrap();
    std::fs::copy(example.join("scenario.json"), bundle.join("scenario.json")).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &socket_home)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .args(["workflow", "validate"])
        .arg(&bundle)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &socket_home)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .arg("run")
        .arg(&bundle)
        .arg("--mock-scenario")
        .arg(bundle.join("scenario.json"))
        .args(["--output", "json"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["output"]["value"], 2);
}
