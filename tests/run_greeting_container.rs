//! The installed Riela `greeting-container` package, run end to end by the
//! `noko` binary against a mocked Docker client. No engine or network is used.
#![cfg(target_os = "macos")]
#![forbid(unsafe_code)]

mod common;
use common::config_db::IsolatedNokoEnv;

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Output,
};

/// Answers what the real client would; `run` echoes the program arguments, the
/// guest environment and the invocation envelope it read from stdin, as one
/// JSONL record. `@LOG@` and `@BUILT@` are substituted.
const FAKE_DOCKER: &str = r#"#!/bin/sh
printf '%s\0' "$*" >> '@LOG@'
case " $* " in
  *" info --format json "*) echo '{"DockerRootDir":"/var/lib/docker"}' ;;
  *" info --format "*) printf 'linux true true true true\n/var/lib/docker\n' ;;
  *" system df "*) echo '{}' ;;
  *" image inspect --format "*)
    echo "sha256:855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca linux 0" ;;
  *" image inspect "*) [ -f '@BUILT@' ] || exit 1 ;;
  *" build -t "*) : > '@BUILT@' ;;
  *" run --rm "*)
    for last; do :; done
    index=''
    while IFS='=' read -r key value; do
      case "$key" in
        GREETING_INDEX) index="$value" ;;
        GREETING_TIMEZONE) zone="$value" ;;
      esac
    done < /dev/fd/3
    IFS= read -r envelope
    printf '{"runtime":"container-node","name":"%s","index":"%s","zone":"%s","received":%s}\n' \
      "$last" "$index" "$zone" "$envelope" ;;
esac
"#;

struct Harness {
    _temp: tempfile::TempDir,
    root: PathBuf,
    home: IsolatedNokoEnv,
}

impl Harness {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for name in ["bin", "work"] {
            fs::create_dir(root.join(name)).unwrap();
        }
        let home = IsolatedNokoEnv::new();
        let harness = Self {
            _temp: temp,
            root,
            home,
        };
        let docker = harness.root.join("bin/docker");
        let script = FAKE_DOCKER
            .replace("@LOG@", harness.root.join("calls.log").to_str().unwrap())
            .replace("@BUILT@", harness.root.join("built").to_str().unwrap());
        fs::write(&docker, script).unwrap();
        fs::set_permissions(docker, fs::Permissions::from_mode(0o700)).unwrap();
        harness
    }

    /// A copy of the package workflow, optionally with an edited node file.
    fn workflow(&self, edit: impl FnOnce(&mut serde_json::Value)) -> PathBuf {
        let source =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/riela-compat/greeting-container");
        let target = self.root.join("greeting-container");
        copy(&source, &target);
        let node = target.join("nodes/node-greeting-container.json");
        let mut value = serde_json::from_slice(&fs::read(&node).unwrap()).unwrap();
        edit(&mut value);
        fs::write(node, serde_json::to_vec(&value).unwrap()).unwrap();
        target
    }

    fn run(&self, workflow: &Path, environment: &[(&str, &str)]) -> Output {
        let mut config = String::new();
        for (name, value) in environment {
            let key = match *name {
                "NOKO_DEFAULT_CONTAINER_RUNTIME" => Some("runtime"),
                "NOKO_DEFAULT_CONTAINER_IMAGE" => Some("image"),
                _ => None,
            };
            if let Some(key) = key {
                config.push_str(&format!("{key} = {value:?}\n"));
            }
        }
        if !config.is_empty() {
            self.home
                .set_config_with_extra(&format!("[sandbox.default_container]\n{config}"));
        }
        self.home.register_workflow_path(workflow);
        self.home
            .command()
            .env("PATH", self.root.join("bin"))
            .envs(
                environment
                    .iter()
                    .copied()
                    .filter(|(name, _)| !name.starts_with("NOKO_DEFAULT_CONTAINER_")),
            )
            .current_dir(self.root.join("work"))
            .arg("run")
            .arg("greeting-container")
            .args([
                "--variables",
                r#"{"name":"Ada Lovelace","greetingIndex":2,"timezone":"Asia/Tokyo"}"#,
                "--output",
                "json",
            ])
            .output()
            .unwrap()
    }

    fn calls(&self) -> Vec<String> {
        fs::read_to_string(self.root.join("calls.log"))
            .unwrap_or_default()
            .split_terminator('\0')
            .map(str::to_owned)
            .collect()
    }
}

fn copy(source: &Path, target: &Path) {
    fs::create_dir_all(target).unwrap();
    for entry in fs::read_dir(source).unwrap() {
        let entry = entry.unwrap();
        let destination = target.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy(&entry.path(), &destination);
        } else {
            fs::write(destination, fs::read(entry.path()).unwrap()).unwrap();
        }
    }
}

fn text(output: &Output) -> String {
    format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

/// The first object that has `key`, wherever the report nests it.
fn find<'a>(value: &'a serde_json::Value, key: &str) -> Option<&'a serde_json::Value> {
    match value {
        serde_json::Value::Object(map) if map.contains_key(key) => Some(value),
        serde_json::Value::Object(map) => map.values().find_map(|value| find(value, key)),
        serde_json::Value::Array(items) => items.iter().find_map(|value| find(value, key)),
        _ => None,
    }
}

#[test]
fn greeting_container_builds_and_runs_on_the_selected_docker_engine() {
    let harness = Harness::new();
    let workflow = harness.workflow(|_| {});
    let endpoint = "unix:///tmp/nk-greeting-engine.sock";
    let output = harness.run(&workflow, &[("DOCKER_HOST", endpoint)]);
    let calls = harness.calls();
    assert!(output.status.success(), "{}\n{calls:#?}", text(&output));
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("completed"), "{}", text(&output));
    // The one record on stdout is the node output, with its fields on top.
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let published = find(&report, "received").unwrap_or_else(|| panic!("{report:#}"));
    assert_eq!(published["runtime"], "container-node");
    // The rendered argument and environment reached the container program.
    assert_eq!(published["name"], "Ada Lovelace");
    assert_eq!(published["index"], "2");
    assert_eq!(published["zone"], "Asia/Tokyo");
    assert!(published.get("stdout").is_none() && published.get("exitCode").is_none());
    // The invocation envelope arrived on stdin.
    let received = &published["received"];
    assert_eq!(received["workflowId"], "greeting-container");
    assert_eq!(received["stepId"], "greeting-container");
    assert_eq!(received["nodeId"], "greeting-container");
    assert_eq!(received["nodeType"], "container");
    assert_eq!(received["executionIndex"], 1);
    assert_eq!(received["variables"]["name"], "Ada Lovelace");
    assert!(received["input"].is_object(), "{received}");
    assert!(
        received["workflowExecutionId"]
            .as_str()
            .is_some_and(|id| !id.is_empty()),
        "{received}"
    );
    let reports = String::from_utf8_lossy(&output.stderr)
        .matches("container node greeting-container: built image")
        .count()
        + String::from_utf8_lossy(&output.stderr)
            .matches("container node greeting-container: reused image")
            .count();
    assert_eq!(reports, 1, "{}", text(&output));
    // Build, cache probe and launch all used the same engine.
    assert!(
        calls
            .iter()
            .all(|call| call.starts_with(&format!("--host={endpoint} "))),
        "{calls:#?}"
    );
    assert!(
        calls
            .iter()
            .any(|call| call.contains(" build -t noko-build:") && call.contains("--network none")),
        "{calls:#?}"
    );
    let run = calls
        .iter()
        .find(|call| call.contains(" run --rm "))
        .unwrap();
    for flag in [
        "--network=none",
        "--cpus=1",
        "--memory=256m",
        "--pids-limit=64",
        "--workdir=/app",
        "--entrypoint=node",
        "--tmpfs=/workspace:",
        "/app/greeting.js Ada Lovelace",
    ] {
        assert!(run.contains(flag), "{flag}: {run}");
    }
    assert!(!run.contains("--mount") && !run.contains(" -v "), "{run}");
}

#[test]
fn unsupported_values_and_endpoints_fail_at_run_time_with_the_field() {
    for (field, value) in [
        ("networkPolicy", serde_json::json!("egress-allowed")),
        ("workspace", serde_json::json!({"mode":"persistent"})),
        ("resources", serde_json::json!({"memoryMaxMb":1048576})),
    ] {
        let harness = Harness::new();
        let workflow = harness.workflow(|node| node["container"][field] = value);
        let output = harness.run(&workflow, &[]);
        assert!(!output.status.success());
        let text = text(&output);
        assert!(
            text.contains("container node greeting-container")
                && text.contains(&format!("container.{field}")),
            "{field}: {text}"
        );
        assert!(
            !harness
                .calls()
                .iter()
                .any(|call| call.contains(" run --rm ")),
            "{field}"
        );
    }
    let harness = Harness::new();
    let workflow = harness.workflow(|_| {});
    let output = harness.run(&workflow, &[("DOCKER_HOST", "tcp://192.0.2.1:2375")]);
    assert!(!output.status.success());
    assert!(
        text(&output).contains("DOCKER_HOST must name a local socket"),
        "{}",
        text(&output)
    );
    assert!(harness.calls().is_empty(), "{:#?}", harness.calls());
}

/// `runtime: "default"` resolved to Docker must not reach a remote engine.
#[test]
fn a_default_docker_selection_never_contacts_a_remote_engine() {
    let harness = Harness::new();
    let workflow = harness.workflow(|node| {
        node["container"] = serde_json::json!({"runtime":"default", "command":["/bin/echo"]});
    });
    let output = harness.run(
        &workflow,
        &[
            ("NOKO_DEFAULT_CONTAINER_RUNTIME", "docker"),
            ("NOKO_DEFAULT_CONTAINER_IMAGE", "greeting:local"),
            ("DOCKER_HOST", "tcp://192.0.2.1:2375"),
        ],
    );
    assert!(!output.status.success());
    assert!(
        text(&output).contains("DOCKER_HOST must name a local socket"),
        "{}",
        text(&output)
    );
    assert!(harness.calls().is_empty(), "{:#?}", harness.calls());
}

#[test]
fn a_low_disk_stops_the_image_build() {
    let harness = Harness::new();
    let workflow = harness.workflow(|_| {});
    let output = harness.run(
        &workflow,
        &[("NOKO_CONTAINER_MIN_FREE_MIB", "1000000000000")],
    );
    assert!(!output.status.success());
    assert!(
        text(&output).contains("insufficient_disk_space: image build was not started"),
        "{}",
        text(&output)
    );
    assert!(
        !harness
            .calls()
            .iter()
            .any(|call| call.contains(" build -t ")),
        "{:#?}",
        harness.calls()
    );
}

/// An authored image needs no build, but must already be on the engine.
#[test]
fn an_authored_docker_image_is_checked_on_the_engine_and_never_pulled() {
    let harness = Harness::new();
    let workflow = harness.workflow(|node| {
        let container = node["container"].as_object_mut().unwrap();
        container.remove("build");
        container.insert("image".into(), "greeting:local".into());
    });
    let output = harness.run(&workflow, &[]);
    assert!(!output.status.success());
    assert!(
        text(&output).contains("image greeting:local is not available"),
        "{}",
        text(&output)
    );
    fs::write(harness.root.join("built"), "").unwrap();
    let output = harness.run(&workflow, &[]);
    assert!(output.status.success(), "{}", text(&output));
    let calls = harness.calls();
    assert!(
        calls
            .iter()
            .all(|call| call.starts_with("--host=unix:///var/run/docker.sock ")),
        "{calls:#?}"
    );
    assert!(
        !calls
            .iter()
            .any(|call| call.contains(" pull ") || call.contains(" build ")),
        "{calls:#?}"
    );
}

#[test]
fn a_docker_context_selects_the_engine_for_build_and_run() {
    let harness = Harness::new();
    let workflow = harness.workflow(|_| {});
    let endpoint = "unix:///tmp/nk-greeting-context.sock";
    let digest: String = ring::digest::digest(&ring::digest::SHA256, b"fixture")
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let metadata = harness
        .home
        .home_dir()
        .join(".docker/contexts/meta")
        .join(digest);
    fs::create_dir_all(&metadata).unwrap();
    fs::write(
        metadata.join("meta.json"),
        serde_json::json!({"Name":"fixture","Endpoints":{"docker":{"Host":endpoint}}}).to_string(),
    )
    .unwrap();
    let output = harness.run(&workflow, &[("DOCKER_CONTEXT", "fixture")]);
    let calls = harness.calls();
    assert!(output.status.success(), "{}\n{calls:#?}", text(&output));
    assert!(calls.iter().any(|call| call.contains(" run --rm ")));
    assert!(
        calls
            .iter()
            .all(|call| call.starts_with(&format!("--host={endpoint} "))),
        "{calls:#?}"
    );
}
