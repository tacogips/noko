#![cfg(unix)]
#![forbid(unsafe_code)]
#[path = "common/config_db.rs"]
mod config_db;
#[path = "support/short_socket.rs"]
mod short_socket;

use std::{path::Path, process::Command};

#[test]
fn plugin_installed_from_local_source_runs_in_standalone_workflow() {
    let env = config_db::IsolatedNokoEnv::new();
    let root = short_socket::home();
    let home = root.path().canonicalize().unwrap();
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/plugin-action");
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", env.xdg_dir())
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&home)
            .args(args)
            .output()
            .unwrap()
    };
    let install = run(&["plugin", "install", source.to_str().unwrap()]);
    assert!(install.status.success(), "{install:?}");
    let flow = home.join("fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"fixture-action/run","config":{}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let register = run(&["workflow", "register", flow.to_str().unwrap()]);
    assert!(register.status.success(), "{register:?}");
    let output = run(&["run", "fixture", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    // One-shot hosting is silent: callers parse stderr as the error object.
    assert!(!String::from_utf8_lossy(&output.stderr).contains("Plugin API:"));
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["status"], "completed", "{value}");
}

#[test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn plugin_action_receives_help_flags_after_the_terminator() {
    use std::os::unix::fs::PermissionsExt;
    let env = config_db::IsolatedNokoEnv::new();
    let root = short_socket::home();
    let home = root.path().canonicalize().unwrap();
    let source = home.join("source");
    std::fs::create_dir_all(source.join("bin")).unwrap();
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/plugin-action");
    std::fs::copy(
        fixtures.join("noko-plugin.toml"),
        source.join("noko-plugin.toml"),
    )
    .unwrap();
    let executable = source.join("bin/fixture-action");
    std::fs::write(&executable, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n").unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    // Running from HOME would list the same plugin store twice.
    let project = home.join("project");
    std::fs::create_dir(&project).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", env.xdg_dir())
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&project)
            .args(args)
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap()
    };
    let install = run(&["plugin", "install", source.to_str().unwrap()]);
    assert!(install.status.success(), "{install:?}");
    let output = run(&[
        "plugin",
        "action",
        "fixture-action",
        "run",
        "--",
        "--help",
        "-h",
    ]);
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, b"--help\n-h\n", "{output:?}");
    assert!(!String::from_utf8_lossy(&output.stderr).contains("Plugin API:"));
}
