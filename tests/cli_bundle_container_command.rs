//! D-P11-BUNDLE-CMD: container command nodes of on-disk bundles and installed
//! packages, run by the `noko` binary.
#![cfg(any(target_os = "linux", target_os = "macos"))]
#![forbid(unsafe_code)]

mod bundle_command_support;
mod common;

use bundle_command_support::{
    CALLEE_SESSIONS, Engine, Host as ContainerHost, bundle, script, scripts, text, write,
};
use common::config_db::IsolatedNokoEnv;
use noko_sqlitex::turso::params;
use noko_work::{
    enums::TaskState,
    ids::{IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::schema,
};
use serde_json::{Value, json};
use std::{ops::Deref, os::unix::fs::PermissionsExt, path::Path, process::Output};

struct Host {
    container: ContainerHost,
    env: IsolatedNokoEnv,
}

impl Deref for Host {
    type Target = ContainerHost;
    fn deref(&self) -> &Self::Target {
        &self.container
    }
}

impl Host {
    fn new(engine: Engine) -> Self {
        Self {
            container: ContainerHost::new(engine),
            env: IsolatedNokoEnv::new(),
        }
    }

    fn noko(&self, args: &[&str]) -> Output {
        let isolated = self.env.command();
        let mut command = self.container.command();
        for (key, value) in isolated.get_envs() {
            if let Some(value) = value {
                command.env(key, value);
            } else {
                command.env_remove(key);
            }
        }
        command
            .env_remove("NOKO_STATE_DIR")
            .args(args)
            .output()
            .unwrap()
    }

    fn outputs(&self, _store: &str) -> String {
        let database = noko_store_sqlite::schema::open_db_file(self.env.database_path()).unwrap();
        let mut statement = database
            .connection()
            .prepare("SELECT payload FROM workflow_runtime_payloads ORDER BY rowid")
            .unwrap();
        let rows = statement
            .query_map([], |row| row.get::<_, Vec<u8>>(0))
            .unwrap();
        rows.map(|row| String::from_utf8_lossy(&row.unwrap()).into_owned())
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn count(&self, _store: &str, query: &str) -> i64 {
        noko_store_sqlite::schema::open_db_file(self.env.database_path())
            .unwrap()
            .connection()
            .query_row(query, [], |row| row.get(0))
            .unwrap()
    }
}

fn assert_greeted(host: &Host, store: &str, nodes: &[&str]) {
    let outputs = host.outputs(store);
    for node in nodes {
        assert!(
            outputs.contains(&format!("\"node\":\"{node}\"")),
            "{node}: {outputs}"
        );
    }
    assert!(outputs.contains("bundle-marker"), "{outputs}");
    assert!(outputs.contains("\"name\":\"Ada\""), "{outputs}");
    if host.fake() {
        assert!(
            !host
                .calls()
                .iter()
                .any(|call| call.contains("--mount") || call.contains("--volume=/")),
            "{:#?}",
            host.calls()
        );
    } else {
        assert!(
            outputs.contains("\"directory\":\"/noko/bundle/scripts\""),
            "{outputs}"
        );
        assert!(!outputs.contains("\"writable\":\"yes\""), "{outputs}");
    }
}

const VARIABLES: &str = r#"{"name":"Ada"}"#;
const CALLEE: &str = ".noko/nokoapp/workflows/workflows/callee";

fn run_directory(host: &Host, directory: &str) -> std::process::Output {
    let registered = host.noko(&[
        "workflow",
        "register",
        "--overwrite",
        host.root.join(directory).to_str().unwrap(),
    ]);
    if !registered.status.success() {
        return registered;
    }
    let id = String::from_utf8_lossy(&registered.stdout)
        .trim()
        .to_owned();
    host.noko(&["run", &id, "--variables", VARIABLES, "--output", "json"])
}

fn captured_bundle(host: &Host, directory: &Path, id: &str) {
    bundle(host, directory, id);
    let mut node = host.greet("file");
    node["command"]["workingDirectory"] = json!("scripts");
    write(&directory.join("nodes/file.json"), &node);
}

fn bundle_directory(engine: Engine) {
    let host = Host::new(engine);
    captured_bundle(&host, &host.root.join("flow"), "flow");
    let output = run_directory(&host, "flow");
    assert!(
        output.status.success(),
        "{}\n{:#?}",
        text(&output),
        host.calls()
    );
    assert_greeted(&host, "sessions", &["file", "inline"]);
}

fn installed_package(engine: Engine) {
    let host = Host::new(engine);
    let package = host.root.join("demo-package");
    captured_bundle(&host, &package.join("flows/demo"), "demo");
    let manifest = |digest: &str| {
        json!({
            "name": "demo-package", "version": "1.0.0", "workflowDirectory": "flows",
            "workflows": ["demo"],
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
    let installed = host.noko(&["package", "install", "./demo-package", "--scope", "user"]);
    assert!(installed.status.success(), "{}", text(&installed));
    // The package run reads the installed copy, not the source directory.
    std::fs::remove_dir_all(&package).unwrap();
    let output = host.noko(&[
        "package",
        "run",
        "demo-package",
        "--scope",
        "user",
        "--variables",
        VARIABLES,
    ]);
    assert!(
        output.status.success(),
        "{}\n{:#?}\n{}",
        text(&output),
        host.calls(),
        host.outputs("sessions")
    );
    assert_greeted(&host, "sessions", &["file", "inline"]);
}

/// A `nodeFile` command with a relative working directory reads a file there.
fn relative_working_directory(engine: Engine) {
    let host = Host::new(engine);
    let directory = host.root.join("flow");
    write(
        &directory.join("workflow.json"),
        &json!({
            "id": "flow",
            "nodes": [{"id": "where", "nodeFile": "nodes/where.json"}],
            "steps": [{"id": "where", "nodeId": "where"}]
        }),
    );
    write(
        &directory.join("nodes/where.json"),
        &json!({"id": "where", "nodeType": "command", "variables": {},
            "sandbox": host.sandbox(),
            "command": {"scriptPath": "scripts/where.sh", "workingDirectory": "./data/"}}),
    );
    script(
        &directory.join("scripts/where.sh"),
        "#!/bin/sh\nIFS= read -r envelope\nIFS= read -r line < note.txt\n\
         printf '{\"node\":\"where\",\"note\":\"%s\",\"pwd\":\"%s\"}\\n' \"$line\" \"$PWD\"\n",
    );
    std::fs::create_dir(directory.join("data")).unwrap();
    std::fs::write(directory.join("data/note.txt"), "relative-note\n").unwrap();
    let output = run_directory(&host, "flow");
    assert!(
        output.status.success(),
        "{}\n{:#?}",
        text(&output),
        host.calls()
    );
    let outputs = host.outputs("sessions");
    assert!(outputs.contains("\"note\":\"relative-note\""), "{outputs}");
    if host.fake() {
        assert!(
            host.calls()
                .iter()
                .any(|call| call.contains("--workdir=/noko/bundle/data ")),
            "{:#?}",
            host.calls()
        );
    } else {
        assert!(
            outputs.contains("\"pwd\":\"/noko/bundle/data\""),
            "{outputs}"
        );
    }
}

/// `fixture` runs a container command, calls `callee`, which runs a container
/// command and then a container node, and resumes with another command.
fn caller(host: &Host) {
    let fixture = host.root.join("fixture");
    write(
        &fixture.join("workflow.json"),
        &json!({
            "id": "fixture",
            "nodes": [
                {"id": "first", "nodeFile": "nodes/first.json"},
                {"id": "after", "nodeFile": "nodes/after.json"}
            ],
            "steps": [
                {"id": "first", "nodeId": "first", "transitions": [
                    {"toStepId": "work", "toWorkflowId": "callee", "resumeStepId": "after"}]},
                {"id": "after", "nodeId": "after"}
            ]
        }),
    );
    for node in ["first", "after"] {
        let mut command = host.greet(node);
        command["command"]["workingDirectory"] = json!("scripts");
        write(&fixture.join(format!("nodes/{node}.json")), &command);
    }
    scripts(&fixture);
    // The callee catalog requires private directories.
    let mut path = host.root.clone();
    for component in Path::new(CALLEE).components() {
        path.push(component);
        std::fs::create_dir_all(&path).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    write(
        &path.join("workflow.json"),
        &json!({
            "id": "callee",
            "nodes": [
                {"id": "work", "nodeFile": "nodes/work.json"},
                {"id": "image", "nodeFile": "nodes/image.json"}
            ],
            "steps": [
                {"id": "work", "nodeId": "work", "transitions": [{"toStepId": "image"}]},
                {"id": "image", "nodeId": "image"}
            ]
        }),
    );
    let mut command = host.greet("work");
    command["command"]["workingDirectory"] = json!("scripts");
    write(&path.join("nodes/work.json"), &command);
    write(&path.join("nodes/image.json"), &host.image_node("image"));
    scripts(&path);
    host.env.register_workflow_path(&path);
}

fn call_and_rerun(engine: Engine) {
    let host = Host::new(engine);
    caller(&host);
    let output = run_directory(&host, "fixture");
    assert!(
        output.status.success(),
        "{}\n{:#?}",
        text(&output),
        host.calls()
    );
    assert_greeted(&host, "sessions", &["first", "work", "image", "after"]);
    assert_eq!(host.count("sessions", CALLEE_SESSIONS), 1);
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    let session = report["sessionId"]
        .as_str()
        .unwrap_or_else(|| panic!("{report:#}"));
    let rerun = host.noko(&["session", "rerun", session, "first"]);
    assert!(
        rerun.status.success(),
        "{}\n{:#?}",
        text(&rerun),
        host.calls()
    );
    assert_eq!(host.count("sessions", CALLEE_SESSIONS), 2);
}

/// A claimed work task whose caller and callee run container commands.
fn claimed_task(engine: Engine) {
    let host = Host::new(engine);
    caller(&host);
    host.env.register_workflow_path(&host.root.join("fixture"));
    let store = host.env.database_path().parent().unwrap();
    let mut database = noko_store_sqlite::schema::open_db_file(host.env.database_path()).unwrap();
    let transaction = database.connection_mut().transaction().unwrap();
    schema::initialize(
        &noko_store_sqlite::Tx::new(&transaction),
        &store.join("runtime-message-log.sqlite"),
    )
    .unwrap();
    let mut task = Task::new(
        TaskId::new("task-1").unwrap(),
        IntentId::new("intent-1").unwrap(),
        "fixture".into(),
        "fixture".into(),
    );
    task.state = TaskState::Ready;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "fixture".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    transaction
        .execute("INSERT INTO work_intents VALUES('intent-1', '{}')", [])
        .unwrap();
    transaction
        .execute(
            "INSERT INTO work_tasks VALUES('task-1', 'intent-1', 1, 0, 'ready', ?1)",
            params![serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
    transaction.commit().unwrap();
    drop(database);
    // Task runs take no variables, so the argument renders empty.
    let output = host.noko(&["task", "run", "task-1"]);
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}\n{:#?}",
        text(&output),
        host.calls()
    );
    assert_eq!(host.count("store", CALLEE_SESSIONS), 1);
    let outputs = host.outputs("store");
    for node in ["first", "work", "image", "after"] {
        assert!(
            outputs.contains(&format!("\"node\":\"{node}\"")),
            "{node}: {outputs}"
        );
    }
}

#[test]
fn run_delivers_inline_and_node_file_commands_into_the_container() {
    bundle_directory(Engine::Fake);
}

#[test]
fn package_run_delivers_the_installed_bundle() {
    installed_package(Engine::Fake);
}

#[test]
fn a_relative_working_directory_is_delivered_and_entered() {
    relative_working_directory(Engine::Fake);
}

#[test]
fn a_caller_and_its_callee_run_container_commands_and_rerun() {
    call_and_rerun(Engine::Fake);
}

#[test]
fn a_claimed_task_runs_container_commands_in_caller_and_callee() {
    claimed_task(Engine::Fake);
}

#[test]
fn content_that_differs_from_the_admitted_digest_never_runs() {
    let host = Host::new(Engine::Fake);
    captured_bundle(&host, &host.root.join("flow"), "flow");
    std::fs::write(host.state().join("tamper"), "").unwrap();
    let output = run_directory(&host, "flow");
    assert!(!output.status.success(), "{}", text(&output));
    let calls = host.calls();
    assert!(
        calls.iter().any(|call| call.contains(" cp - ")),
        "{calls:#?}\n{}",
        text(&output)
    );
    assert!(
        !calls.iter().any(|call| call.contains(" run --rm ")),
        "{calls:#?}"
    );
    assert!(
        calls.iter().any(|call| call.contains(" volume rm ")),
        "{calls:#?}"
    );
}

#[test]
fn a_host_command_node_is_still_refused() {
    let host = Host::new(Engine::Fake);
    let directory = host.root.join("flow");
    bundle(&host, &directory, "flow");
    let mut node = host.greet("file");
    node.as_object_mut().unwrap().remove("sandbox");
    write(&directory.join("nodes/file.json"), &node);
    let output = run_directory(&host, "flow");
    assert!(!output.status.success(), "{}", text(&output));
    assert!(
        text(&output)
            .contains("authored host command nodes are not executed (ratified rule P7-11)"),
        "{}",
        text(&output)
    );
    assert!(
        !host.calls().iter().any(|call| call.contains(" run --rm ")),
        "{:#?}",
        host.calls()
    );
}

#[test]
fn paths_that_leave_the_bundle_are_refused_before_any_engine_call() {
    for (field, path, expected) in [
        ("scriptPath", "../outside.sh", "not inside the bundle root"),
        (
            "scriptPath",
            "scripts/link.sh",
            "symbolic links are refused",
        ),
        (
            "scriptPath",
            "scripts/missing.sh",
            "cannot be read inside the bundle root",
        ),
        ("workingDirectory", ".", "names the bundle root itself"),
        ("workingDirectory", "./", "names the bundle root itself"),
    ] {
        let host = Host::new(Engine::Fake);
        let directory = host.root.join("flow");
        bundle(&host, &directory, "flow");
        script(&host.root.join("outside.sh"), "#!/bin/sh\n");
        if path == "scripts/link.sh" {
            std::os::unix::fs::symlink(
                host.root.join("outside.sh"),
                directory.join("scripts/link.sh"),
            )
            .unwrap();
        }
        let mut node = host.greet("file");
        node["command"][field] = json!(path);
        write(&directory.join("nodes/file.json"), &node);
        let output = run_directory(&host, "flow");
        assert!(!output.status.success(), "{path}: {}", text(&output));
        assert!(
            text(&output).contains(expected),
            "{path}: {}",
            text(&output)
        );
        assert!(host.calls().is_empty(), "{path}: {:#?}", host.calls());
    }
}

#[test]
#[ignore = "needs a local container engine"]
fn real_engine_runs_a_bundle_directory() {
    bundle_directory(Engine::real());
}

#[test]
#[ignore = "needs a local container engine"]
fn real_engine_runs_an_installed_package() {
    installed_package(Engine::real());
}

#[test]
#[ignore = "needs a local container engine"]
fn real_engine_runs_a_relative_working_directory() {
    relative_working_directory(Engine::real());
}

#[test]
#[ignore = "needs a local container engine"]
fn real_engine_runs_a_caller_its_callee_and_a_rerun() {
    call_and_rerun(Engine::real());
}

#[test]
#[ignore = "needs a local container engine"]
fn real_engine_runs_a_claimed_task() {
    claimed_task(Engine::real());
}
