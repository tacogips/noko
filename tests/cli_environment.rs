#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use std::{
    collections::BTreeSet,
    io::Read,
    process::{Child, Output, Stdio},
    thread,
    time::{Duration, Instant},
};
fn run(home: &IsolatedNokoEnv, args: &[&str]) -> Output {
    home.command().args(args).output().unwrap()
}
fn success(home: &IsolatedNokoEnv, args: &[&str]) -> String {
    let output = run(home, args);
    assert!(
        output.status.success(),
        "{:?}: {}",
        args,
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}
struct Server(Child);
impl Server {
    fn start(home: &IsolatedNokoEnv) -> Self {
        let mut child = home
            .command()
            .args(["serve", "--port", "0"])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(90);
        while !home.home_dir().join(".noko/nokoapp/control.sock").exists() {
            if let Some(status) = child.try_wait().unwrap() {
                let mut error = String::new();
                child
                    .stderr
                    .take()
                    .unwrap()
                    .read_to_string(&mut error)
                    .unwrap();
                panic!("server exited {status} before control socket appeared: {error}");
            }
            assert!(Instant::now() < deadline, "server did not start");
            thread::sleep(Duration::from_millis(25));
        }
        Self(child)
    }
}
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn fixture(home: &IsolatedNokoEnv) {
    home.register_workflow_json("fixture", r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#);
    success(
        home,
        &[
            "instance",
            "create",
            "alpha",
            "--workflow",
            "fixture",
            "--env",
            "TOKEN=synthetic-secret-value",
        ],
    );
}
#[test]
fn environment_paths_match_catalog() {
    let home = IsolatedNokoEnv::new();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(p, _)| p.starts_with("noko environment "))
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(p, _)| *p).collect();
    assert_eq!(
        paths,
        ["noko environment status", "noko environment reload"]
            .into_iter()
            .collect()
    );
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let help = success(&home, &args);
        for option in options {
            assert!(help.contains(option), "{path}: missing {option}");
        }
    }
}
#[test]
fn environment_status_via_control_socket() {
    let home = IsolatedNokoEnv::new();
    fixture(&home);
    let _server = Server::start(&home);
    let output = success(
        &home,
        &[
            "environment",
            "status",
            "--instance",
            "alpha",
            "--output",
            "json",
        ],
    );
    assert!(!output.contains("synthetic-secret-value"));
    let value: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert!(value["generation"].is_u64(), "{value}");
}
#[test]
fn environment_reload_bumps_generation() {
    let home = IsolatedNokoEnv::new();
    fixture(&home);
    let _server = Server::start(&home);
    let status = success(
        &home,
        &[
            "environment",
            "status",
            "--instance",
            "alpha",
            "--output",
            "json",
        ],
    );
    let reload = success(
        &home,
        &[
            "environment",
            "reload",
            "--instance",
            "alpha",
            "--output",
            "json",
        ],
    );
    let before: serde_json::Value = serde_json::from_str(&status).unwrap();
    let after: serde_json::Value = serde_json::from_str(&reload).unwrap();
    assert_eq!(
        after["generation"].as_u64(),
        before["generation"].as_u64().map(|n| n + 1)
    );
    assert!(!reload.contains("synthetic-secret-value"));
}
#[test]
fn environment_without_app_returns_app_not_running() {
    let home = IsolatedNokoEnv::new();
    for op in ["status", "reload"] {
        let output = run(&home, &["environment", op, "--instance", "alpha"]);
        assert_eq!(output.status.code(), Some(1));
        assert!(
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            )
            .contains("app_not_running")
        );
    }
}

#[test]
fn invalid_profiles_are_rejected_with_usage_exit() {
    let home = IsolatedNokoEnv::new();
    for args in [
        ["environment", "status", "--profile", "bad/name"],
        ["environment", "reload", "--profile", "bad/name"],
        ["instance", "list", "--profile", "bad/name"],
    ] {
        let output = run(&home, &args);
        assert_eq!(output.status.code(), Some(2), "{args:?}");
    }
}

#[test]
fn environment_rejects_non_loopback_http_server() {
    let home = IsolatedNokoEnv::new();
    let output = run(
        &home,
        &["environment", "status", "--server", "http://example.test"],
    );
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("invalid server URL"));
}
