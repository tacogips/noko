#![forbid(unsafe_code)]

mod common;
use common::config_db::IsolatedNokoEnv;

use serde_json::Value;
use std::{fs, path::Path, process::Command};

fn workflow_id(bundle: &Path) -> String {
    let definition: Value =
        serde_json::from_slice(&fs::read(bundle.join("workflow.json")).unwrap()).unwrap();
    definition
        .get("id")
        .or_else(|| definition.get("workflowId"))
        .and_then(Value::as_str)
        .expect("workflow ID")
        .to_owned()
}

fn subset(expected: &Value, actual: &Value, path: &str) {
    match expected {
        Value::Object(fields) => {
            let object = actual
                .as_object()
                .unwrap_or_else(|| panic!("{path}: expected object, got {actual}"));
            for (key, value) in fields {
                subset(
                    value,
                    object
                        .get(key)
                        .unwrap_or_else(|| panic!("{path}: missing {key}")),
                    &format!("{path}.{key}"),
                );
            }
        }
        Value::Array(items) => {
            let actual = actual
                .as_array()
                .unwrap_or_else(|| panic!("{path}: expected array"));
            assert_eq!(items.len(), actual.len(), "{path}: array length");
            for (index, (expected, actual)) in items.iter().zip(actual).enumerate() {
                subset(expected, actual, &format!("{path}[{index}]"));
            }
        }
        _ => assert_eq!(expected, actual, "{path}"),
    }
}

fn command(env: &IsolatedNokoEnv, work: &Path) -> Command {
    let home = env.home_dir();
    #[cfg(target_os = "macos")]
    let mut command =
        if std::env::var_os("NOKO_EXAMPLES_OUTER_SANDBOX").is_some_and(|value| value == "1") {
            Command::new(env!("CARGO_BIN_EXE_noko"))
        } else {
            let mut sandbox = Command::new("/usr/bin/sandbox-exec");
            sandbox.args([
                "-D",
                &format!("NOKO_TEST_TMP={}", env.root().display()),
                "-p",
                r#"
(version 1)
(allow default)
(deny network*)
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))
(allow network-bind network-inbound network-outbound (subpath (param "NOKO_TEST_TMP")))
"#,
            ]);
            sandbox.arg(env!("CARGO_BIN_EXE_noko"));
            sandbox
        };
    #[cfg(target_os = "linux")]
    let mut command =
        if std::env::var_os("NOKO_EXAMPLES_OUTER_SANDBOX").is_some_and(|value| value == "1") {
            Command::new(env!("CARGO_BIN_EXE_noko"))
        } else {
            let mut sandbox = Command::new("unshare");
            sandbox.args([
                "--user",
                "--map-root-user",
                "--net",
                "sh",
                "-c",
                "ip link set lo up || exit; exec \"$@\"",
                "noko-example",
            ]);
            sandbox.arg(env!("CARGO_BIN_EXE_noko"));
            sandbox
        };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    compile_error!("example conformance requires macOS or Linux network isolation");
    command
        .env_clear()
        .env("HOME", home)
        .env("XDG_CONFIG_HOME", env.xdg_dir())
        .env("TMPDIR", std::env::var_os("TMPDIR").unwrap())
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("HTTP_PROXY", "http://127.0.0.1:9")
        .env("HTTPS_PROXY", "http://127.0.0.1:9")
        .env("ALL_PROXY", "http://127.0.0.1:9")
        .env("NO_PROXY", "127.0.0.1,localhost,::1")
        .current_dir(work);
    command
}

#[test]
fn every_example_conforms() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples");
    let mut bundles: Vec<_> = fs::read_dir(&root)
        .expect("examples directory")
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.is_dir())
        .collect();
    bundles.sort();
    assert!(!bundles.is_empty(), "no example bundles");
    for bundle in bundles {
        assert!(
            bundle.join("README.md").is_file(),
            "{}: missing README",
            bundle.display()
        );
        assert!(
            bundle.join("workflow.json").is_file(),
            "{}: missing workflow",
            bundle.display()
        );
        let config: toml::Value = fs::read_to_string(bundle.join("conformance.toml"))
            .expect("conformance.toml")
            .parse()
            .expect("valid conformance.toml");
        let scope = config
            .get("scope")
            .and_then(toml::Value::as_str)
            .expect("scope");
        let home = IsolatedNokoEnv::new();
        let home_path = home.home_dir();
        let work = tempfile::tempdir().unwrap();
        let work_path = work.path().canonicalize().unwrap();
        let validation = command(&home, &work_path)
            .args(["workflow", "validate", "--file"])
            .arg(&bundle)
            .output()
            .unwrap();
        assert!(
            validation.status.success(),
            "{}: validation failed: {}",
            bundle.display(),
            String::from_utf8_lossy(&validation.stderr)
        );
        if scope == "excluded" {
            assert!(
                config
                    .get("reason")
                    .and_then(toml::Value::as_str)
                    .is_some_and(|reason| !reason.trim().is_empty()),
                "{}: exclusion reason missing",
                bundle.display()
            );
            continue;
        }
        assert_eq!(scope, "in-scope", "{}: unknown scope", bundle.display());
        assert!(
            config
                .get("mocks")
                .and_then(toml::Value::as_array)
                .is_some(),
            "{}: mocks must be declared",
            bundle.display()
        );
        for mock in config["mocks"].as_array().unwrap() {
            match mock.as_str().expect("mock name") {
                "scenario.json" => {
                    assert!(
                        bundle.join("scenario.json").is_file(),
                        "{}: missing mock scenario",
                        bundle.display()
                    );
                    let args = config["argv"].as_array().expect("argv");
                    assert!(
                        args.windows(2)
                            .any(|pair| pair[0].as_str() == Some("--mock-scenario")
                                && pair[1].as_str() == Some("{bundle}/scenario.json")),
                        "{}: mock scenario must be passed to the CLI",
                        bundle.display()
                    );
                }
                "event-source" => {
                    let events = fs::read_to_string(bundle.join("events.json"))
                        .expect("event source fixture");
                    fs::write(
                        home.event_root().join("events.json"),
                        events.replace("{bundle}", workflow_id(&bundle).as_str()),
                    )
                    .expect("write event fixture");
                }
                "local-plugin" => {
                    let setup = command(&home, &work_path)
                        .args([
                            "node",
                            "install",
                            "fixture-action",
                            "--scope",
                            "project",
                            "--source",
                        ])
                        .arg(&bundle)
                        .output()
                        .unwrap();
                    assert!(
                        setup.status.success(),
                        "{}: plugin setup failed: {}",
                        bundle.display(),
                        String::from_utf8_lossy(&setup.stderr)
                    );
                }
                other => panic!("{}: unsupported mock {other}", bundle.display()),
            }
        }
        let registration = command(&home, &work_path)
            .args(["workflow", "register"])
            .arg(&bundle)
            .output()
            .unwrap();
        assert!(
            registration.status.success(),
            "{}: registration failed: {}",
            bundle.display(),
            String::from_utf8_lossy(&registration.stderr)
        );
        let id = workflow_id(&bundle);
        let argv = config
            .get("argv")
            .and_then(toml::Value::as_array)
            .expect("argv");
        let expanded: Vec<String> = argv
            .iter()
            .map(|arg| {
                arg.as_str()
                    .expect("string argv")
                    .replace("{bundle}", bundle.to_str().unwrap())
                    .replace("{home}", home_path.to_str().unwrap())
                    .replace("{state}", home_path.join("state").to_str().unwrap())
            })
            .collect();
        let mut args = Vec::new();
        let mut index = 0;
        while index < expanded.len() {
            if matches!(expanded[index].as_str(), "--event-root" | "--session-store") {
                index += 2;
                continue;
            }
            if index == 1
                && expanded.first().is_some_and(|arg| arg == "run")
                && expanded[index] == bundle.to_string_lossy()
            {
                args.push(id.clone());
            } else {
                args.push(expanded[index].clone());
            }
            index += 1;
        }
        let output = command(&home, &work_path).args(&args).output().unwrap();
        let expected_exit = config
            .get("expected_exit")
            .and_then(toml::Value::as_integer)
            .expect("expected_exit");
        assert_eq!(
            output.status.code().map(i64::from),
            Some(expected_exit),
            "{}: {args:?}\nstdout: {}\nstderr: {}",
            bundle.display(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let expected_dir = bundle.join("expected");
        assert!(
            expected_dir.is_dir(),
            "{}: missing expected/",
            bundle.display()
        );
        let expected_json = expected_dir.join("stdout.json");
        let expected_stderr = expected_dir.join("stderr.txt");
        assert!(
            expected_json.is_file() || expected_stderr.is_file(),
            "{}: expected output missing",
            bundle.display()
        );
        let configured = config
            .get("expected_stdout_json_subset")
            .expect("expected_stdout_json_subset");
        let configured: Value = serde_json::to_value(configured).unwrap();
        if expected_json.is_file() || configured.as_object().is_none_or(|map| !map.is_empty()) {
            let actual: Value = serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
                panic!(
                    "{}: stdout is not JSON: {error}: {}",
                    bundle.display(),
                    String::from_utf8_lossy(&output.stdout)
                )
            });
            subset(&configured, &actual, "$config");
            if let Some(expected) = config.get("expected_session_variables") {
                let session_id = actual[0]["outcome"]["session_id"]
                    .as_str()
                    .expect("event session ID");
                let session = command(&home, &work_path)
                    .args(["session", "export", session_id])
                    .args(["--output", "json"])
                    .output()
                    .unwrap();
                assert!(
                    session.status.success(),
                    "{}",
                    String::from_utf8_lossy(&session.stderr)
                );
                let snapshot: Value = serde_json::from_slice(&session.stdout).unwrap();
                subset(
                    &serde_json::to_value(expected).unwrap(),
                    &snapshot["variables"],
                    "$session.variables",
                );
                if let Some(expected) = config.get("expected_session_output") {
                    let snapshot: noko_session::SessionSnapshot =
                        serde_json::from_value(snapshot).unwrap();
                    let actual = snapshot
                        .executions
                        .iter()
                        .rev()
                        .find_map(|execution| execution.accepted_output.as_ref())
                        .expect("event workflow output");
                    subset(
                        &serde_json::to_value(expected).unwrap(),
                        actual,
                        "$session.output",
                    );
                }
            }
            if expected_json.is_file() {
                let expected: Value =
                    serde_json::from_slice(&fs::read(expected_json).unwrap()).unwrap();
                subset(&expected, &actual, "$expected");
            }
        }
        if expected_stderr.is_file() {
            let expected = fs::read_to_string(expected_stderr).unwrap();
            assert!(
                String::from_utf8_lossy(&output.stderr).contains(expected.trim_end()),
                "{}: stderr did not contain {expected:?}: {}",
                bundle.display(),
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }
}
