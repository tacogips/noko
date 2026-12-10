#![allow(dead_code)]
use noko_work::{
    enums::TaskState,
    ids::{IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::schema,
};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

#[path = "../support/isolated_home.rs"]
pub mod isolated_home;

pub fn task(root: &Path, args: &[&str]) -> Output {
    isolated_home::assert_isolated(root);
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .current_dir(root)
        .env("HOME", root.canonicalize().unwrap())
        .env("NOKO_STATE_DIR", root.join("state"))
        .args(args)
        .output()
        .unwrap()
}

pub fn seed_store(root: &Path, ready: bool, handovers: usize) -> PathBuf {
    let store = root.canonicalize().unwrap().join("store");
    std::fs::create_dir(&store).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&store, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let workflow = root.canonicalize().unwrap().join("fixture");
    std::fs::create_dir(&workflow).unwrap();
    let mut nodes = Vec::new();
    let mut steps = Vec::new();
    let mut transitions = Vec::new();
    for i in 0..handovers {
        let id = format!("s{i}");
        let next = if i + 1 == handovers {
            "next".to_owned()
        } else {
            format!("s{}", i + 1)
        };
        nodes.push(serde_json::json!({"id":id,"kind":"plugin","pluginId":"noko/handover-request","version":"1","config":{"reason":"userPresenceRequired","presence":{"traits":["interactive"],"instructions":"Attend"},"resumeStepId":next}}));
        steps.push(serde_json::json!({"id":id,"nodeId":id}));
        transitions
            .push(serde_json::json!({"fromStepId":id,"target":{"kind":"local","toStepId":next}}));
    }
    nodes.push(serde_json::json!({"id":"next","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}));
    steps.push(serde_json::json!({"id":"next","nodeId":"next"}));
    std::fs::write(
        workflow.join("workflow.json"),
        serde_json::json!({"id":"fixture","nodes":nodes,"steps":steps,"transitions":transitions})
            .to_string(),
    )
    .unwrap();
    let mut db = noko_store_sqlite::schema::open(&store).unwrap();
    let txn = db.connection_mut().transaction().unwrap();
    schema::initialize(
        &noko_store_sqlite::Tx::new(&txn),
        &store.join("runtime-message-log.sqlite"),
    )
    .unwrap();
    let mut task = Task::new(
        TaskId::new("task-1").unwrap(),
        IntentId::new("intent-1").unwrap(),
        "fixture".into(),
        "fixture".into(),
    );
    if ready {
        task.state = TaskState::Ready;
        task.plan = Some(TaskPlan::Workflow {
            workflow: WorkflowReference {
                name: "fixture".into(),
                scope: None,
                workflow_definition_dir: Some(workflow.to_string_lossy().into_owned()),
            },
        });
    }
    txn.execute("INSERT INTO work_intents VALUES('intent-1', '{}')", [])
        .unwrap();
    txn.execute(
        "INSERT INTO work_tasks VALUES('task-1', 'intent-1', 1, 0, ?1, ?2)",
        [
            if ready { "ready" } else { "draft" },
            &serde_json::to_string(&task).unwrap(),
        ],
    )
    .unwrap();
    txn.commit().unwrap();
    store
}

pub fn run_handover(root: &Path, store: &Path) -> String {
    let output = task(
        root,
        &[
            "task",
            "run",
            "task-1",
            "--session-store",
            store.to_str().unwrap(),
        ],
    );
    assert_eq!(output.status.code(), Some(5), "{output:?}");
    let text = String::from_utf8(output.stdout).unwrap();
    let value: serde_json::Value = text
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|value| value["handoverId"].is_string())
        .unwrap();
    value["handoverId"].as_str().unwrap().to_owned()
}

pub fn compose(id: &str, from: &str) -> Value {
    json!({"id": id, "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
        "config": {"payload": {"from": from}}})
}

fn private_dirs(root: &Path, relative: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let mut path = root.to_owned();
    for component in relative.components() {
        path.push(component);
        std::fs::create_dir_all(&path).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
}

fn write(directory: &Path, workflow: &Value) {
    std::fs::create_dir_all(directory).unwrap();
    std::fs::write(directory.join("workflow.json"), workflow.to_string()).unwrap();
}

/// The user workflow home; a direct definition's siblings are not callees.
pub const CALLEE: &str = ".noko/nokoapp/workflows/workflows/callee";

/// Replace the seeded definition with a caller of the workflow `callee`.
pub fn caller(root: &Path, first: Value) {
    let command = (first["nodeType"] == "command").then(|| first.clone());
    let first = if command.is_some() {
        json!({"id": "first", "nodeFile": "node-first.json"})
    } else {
        first
    };
    let root = root.canonicalize().unwrap();
    let call = json!({"toStepId": "work", "toWorkflowId": "callee", "resumeStepId": "after"});
    write(
        &root.join("fixture"),
        &json!({
            "id": "fixture",
            "nodes": [first, compose("call", "caller"), compose("after", "resumed")],
            "steps": [
                {"id": "first", "nodeId": "first", "transitions": [{"toStepId": "call"}]},
                {"id": "call", "nodeId": "call", "transitions": [call]},
                {"id": "after", "nodeId": "after"}
            ]
        }),
    );
    if let Some(command) = command {
        std::fs::write(root.join("fixture/node-first.json"), command.to_string()).unwrap();
        std::fs::create_dir_all(root.join("fixture/scripts")).unwrap();
        let script = root.join("fixture/scripts/synthetic.sh");
        std::fs::write(&script, "#!/bin/sh\n").unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    private_dirs(&root, Path::new(CALLEE));
    write(
        &root.join(CALLEE),
        &json!({
            "id": "callee",
            "nodes": [compose("work", "callee")],
            "steps": [{"id": "work", "nodeId": "work"}]
        }),
    );
}

/// The workflow the callee calls in a deep chain.
pub const GRAND: &str = ".noko/nokoapp/workflows/workflows/grand";

/// What is wrong with the workflow two calls below the root.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Grand {
    Sound,
    /// A transition to a step that does not exist.
    Invalid,
    /// The callee names an entry step the grand-callee does not have.
    MissingEntry,
    /// A timed host command node, which no route can cancel.
    Untimed,
}

/// [`caller`], whose callee calls `grand`.
pub fn deep_caller(root: &Path, kind: Grand) {
    caller(root, compose("first", "first"));
    let root = root.canonicalize().unwrap();
    let entry = if kind == Grand::MissingEntry {
        "ghost"
    } else {
        "leaf"
    };
    let call = json!({"toStepId": entry, "toWorkflowId": "grand", "resumeStepId": "done"});
    write(
        &root.join(CALLEE),
        &json!({
            "id": "callee",
            "nodes": [compose("work", "callee"), compose("done", "callee-done")],
            "steps": [
                {"id": "work", "nodeId": "work", "transitions": [call]},
                {"id": "done", "nodeId": "done"}
            ]
        }),
    );
    private_dirs(&root, Path::new(GRAND));
    write_grand(&root, kind);
}

/// Replace only the grand-callee of [`deep_caller`].
pub fn write_grand(root: &Path, kind: Grand) {
    use std::os::unix::fs::PermissionsExt;
    let directory = root.canonicalize().unwrap().join(GRAND);
    let mut leaf = json!({"id": "leaf", "nodeId": "leaf"});
    if kind == Grand::Invalid {
        leaf["transitions"] = json!([{"toStepId": "ghost"}]);
    }
    let mut workflow = json!({"id": "grand", "nodes": [compose("leaf", "grand")], "steps": [leaf]});
    if kind == Grand::Untimed {
        workflow["defaults"] = json!({"nodeTimeoutMs": 60000});
        workflow["nodes"] = json!([{"id": "leaf", "nodeFile": "node-leaf.json"}]);
        std::fs::create_dir_all(directory.join("scripts")).unwrap();
        let script = directory.join("scripts/synthetic.sh");
        std::fs::write(&script, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let node = json!({"id": "leaf", "nodeType": "command", "variables": {},
            "command": {"executable": "scripts/synthetic.sh", "argvTemplate": []}});
        std::fs::write(directory.join("node-leaf.json"), node.to_string()).unwrap();
    }
    write(&directory, &workflow);
}

/// Rows an admitted attempt writes; a refused launch leaves all of them empty.
pub fn admission_rows(store: &Path) -> Vec<(&'static str, i64)> {
    let db = noko_store_sqlite::schema::open(store).unwrap();
    [
        "workflow_runtime_snapshots",
        "workflow_execution_owners",
        "workflow_execution_admissions",
        "workflow_session_claims",
        "work_attempts",
        "work_leases",
    ]
    .into_iter()
    .map(|table| {
        let count = db
            .connection()
            .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                row.get(0)
            })
            .unwrap();
        (table, count)
    })
    .collect()
}
