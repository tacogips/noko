//! `package run` resolves cross-workflow callees and parent `nodeRef`s through
//! the user's installed packages. Every node is a built-in add-on.
#[path = "support/isolated_home.rs"]
mod isolated_home;

use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

struct Host {
    _temp: tempfile::TempDir,
    home: PathBuf,
    cwd: PathBuf,
}

impl Host {
    fn new() -> Self {
        let temp = isolated_home::socket_root();
        let root = temp.path().canonicalize().unwrap();
        let (home, cwd) = (root.join("home"), root.join("work"));
        std::fs::create_dir(&home).unwrap();
        std::fs::create_dir(&cwd).unwrap();
        isolated_home::assert_isolated(&home);
        Self {
            _temp: temp,
            home,
            cwd,
        }
    }

    fn noko(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .current_dir(&self.cwd)
            .env("HOME", &self.home)
            .env("NOKO_STATE_DIR", self.home.join("state"))
            .args(args)
            .output()
            .unwrap()
    }

    /// Write a one-workflow package and install it in the user scope.
    fn install(&self, id: &str, workflow: &Value) {
        self.install_with(id, workflow, &[]);
    }

    fn install_with(&self, id: &str, workflow: &Value, files: &[(&str, Value)]) {
        let name = format!("{id}-package");
        let package = self.cwd.join(&name);
        write(
            &package.join("flows").join(id).join("workflow.json"),
            workflow,
        );
        for (relative, value) in files {
            write(&package.join("flows").join(id).join(relative), value);
        }
        let manifest = |digest: &str| {
            json!({
                "name": name, "version": "1.0.0", "workflowDirectory": "flows",
                "workflows": [id],
                "integrity": {"algorithm": "sha256",
                    "format": noko_pkg::manifest::INTEGRITY_FORMAT, "digest": digest}
            })
        };
        let path = package.join("noko-package.json");
        write(&path, &manifest(&format!("sha256:{}", "0".repeat(64))));
        let digest = noko_pkg::integrity::inspect_package(&package)
            .unwrap()
            .digest()
            .to_owned();
        write(&path, &manifest(&digest));
        let output = self.noko(&[
            "package",
            "install",
            &format!("./{name}"),
            "--scope",
            "user",
        ]);
        assert!(output.status.success(), "{output:?}");
    }

    fn run(&self, id: &str) -> Output {
        self.noko(&[
            "package",
            "run",
            &format!("{id}-package"),
            "--scope",
            "user",
            "--session-store",
            "sessions",
        ])
    }

    fn sessions_of_callees(&self) -> i64 {
        noko_store_sqlite::schema::open(&self.cwd.join("sessions"))
            .unwrap()
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE parent_session_id IS NOT NULL",
                [],
                |row| row.get(0),
            )
            .unwrap()
    }
}

fn write(path: &Path, value: &Value) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn compose(id: &str) -> Value {
    json!({"id": id, "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
        "config": {"payload": {"from": id}}})
}

fn caller() -> Value {
    json!({
        "workflowId": "pkg-caller",
        "entryStepId": "start",
        "nodes": [compose("start"), compose("after")],
        "steps": [
            {"id": "start", "nodeId": "start", "transitions": [
                {"toStepId": "work", "toWorkflowId": "pkg-callee", "resumeStepId": "after"}]},
            {"id": "after", "nodeId": "after"}
        ]
    })
}

#[test]
fn package_run_resolves_a_callee_from_another_installed_package() {
    let host = Host::new();
    host.install("pkg-caller", &caller());
    let missing = host.run("pkg-caller");
    assert!(!missing.status.success(), "{missing:?}");

    host.install(
        "pkg-callee",
        &json!({
            "workflowId": "pkg-callee",
            "entryStepId": "work",
            "nodes": [compose("work")],
            "steps": [{"id": "work", "nodeId": "work"}]
        }),
    );
    let output = host.run("pkg-caller");
    assert!(output.status.success(), "{output:?}");
    assert_eq!(host.sessions_of_callees(), 1);
}

/// Without a plugin node in the caller, the launch scan has to read the callee.
#[test]
fn package_run_of_an_agent_caller_reads_its_installed_callee() {
    let host = Host::new();
    let agent = |id: &str| {
        json!({"id": id, "executionBackend": "codex-agent", "model": "synthetic-model",
            "promptTemplate": "synthetic",
            "output": {"description": "Synthetic.", "jsonSchema": {"type": "object"}}})
    };
    let file = |id: &str| json!({"id": id, "nodeFile": format!("nodes/{id}.json")});
    host.install_with(
        "pkg-caller",
        &json!({
            "workflowId": "pkg-caller",
            "entryStepId": "start",
            "nodes": [file("start"), file("after")],
            "steps": [
                {"id": "start", "nodeId": "start", "transitions": [
                    {"toStepId": "work", "toWorkflowId": "pkg-callee", "resumeStepId": "after"}]},
                {"id": "after", "nodeId": "after"}
            ]
        }),
        &[
            ("nodes/start.json", agent("start")),
            ("nodes/after.json", agent("after")),
        ],
    );
    host.install_with(
        "pkg-callee",
        &json!({
            "workflowId": "pkg-callee",
            "entryStepId": "work",
            "nodes": [file("work")],
            "steps": [{"id": "work", "nodeId": "work"}]
        }),
        &[("nodes/work.json", agent("work"))],
    );
    let reply = json!([{"output": {"value": 1}}]);
    write(
        &host.cwd.join("scenario.json"),
        &json!({"mode": "strict", "nodes": {"start": reply, "work": reply, "after": reply}}),
    );
    let output = host.noko(&[
        "package",
        "run",
        "pkg-caller-package",
        "--scope",
        "user",
        "--mock-scenario",
        "scenario.json",
        "--session-store",
        "sessions",
    ]);
    assert!(output.status.success(), "{output:?}");
    assert_eq!(host.sessions_of_callees(), 1);
}

#[test]
fn package_run_resolves_a_node_ref_inside_a_parent() {
    let host = Host::new();
    host.install(
        "pkg-base",
        &json!({
            "workflowId": "pkg-base",
            "entryStepId": "work",
            "nodes": [{"id": "work", "nodeRef": {"workflowId": "pkg-lender", "nodeId": "work"}}],
            "steps": [{"id": "work", "nodeId": "work"}]
        }),
    );
    host.install(
        "pkg-derived",
        &json!({"workflowId": "pkg-derived", "extends": {"workflowId": "pkg-base"}}),
    );
    write(
        &host.cwd.join("scenario.json"),
        &json!({"mode": "strict", "nodes": {"work": [{"output": {"value": 1}}]}}),
    );
    let run = || {
        host.noko(&[
            "package",
            "run",
            "pkg-derived-package",
            "--scope",
            "user",
            "--mock-scenario",
            "scenario.json",
            "--session-store",
            "sessions",
        ])
    };
    let missing = run();
    assert!(!missing.status.success(), "{missing:?}");

    // The lender's node keeps its payload file inside the lender's package.
    host.install_with(
        "pkg-lender",
        &json!({
            "workflowId": "pkg-lender",
            "entryStepId": "work",
            "nodes": [{"id": "work", "nodeFile": "nodes/work.json"}],
            "steps": [{"id": "work", "nodeId": "work"}]
        }),
        &[(
            "nodes/work.json",
            json!({"id": "work", "executionBackend": "codex-agent", "model": "synthetic-model",
                "promptTemplate": "synthetic"}),
        )],
    );
    let output = run();
    assert!(output.status.success(), "{output:?}");
}
