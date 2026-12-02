#![allow(dead_code)]
use noko_work::{
    enums::TaskState,
    ids::{IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::schema,
};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

pub fn task(root: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .current_dir(root)
        .env("HOME", root.canonicalize().unwrap())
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
