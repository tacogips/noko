//! Cross-workflow calls through `noko run`, `work task run` and handover.
//!
//! Every node is a built-in add-on, so no agent vendor or host command runs.
//! HOME and the state directory are temporary.
#![forbid(unsafe_code)]

mod common;
mod work_task_support;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use work_task_support::{
    CALLEE, GRAND, Grand, admission_rows, caller, compose, deep_caller, seed_store, write_grand,
};

fn count(store: &Path, query: &str) -> i64 {
    noko_store_sqlite::schema::open(store)
        .unwrap()
        .connection()
        .query_row(query, [], |row| row.get(0))
        .unwrap()
}

fn assert_called_once(store: &Path) {
    assert_eq!(
        count(
            store,
            "SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE parent_session_id IS NOT NULL"
        ),
        1
    );
}

fn run(env: &IsolatedNokoEnv) -> std::process::Output {
    env.command()
        .args(["task", "run", "task-1"])
        .output()
        .unwrap()
}

fn state(env: &IsolatedNokoEnv) -> Value {
    let show = env
        .command()
        .args(["task", "show", "task-1"])
        .output()
        .unwrap();
    serde_json::from_slice::<Value>(&show.stdout).unwrap()["state"].clone()
}

fn seeded(env: &IsolatedNokoEnv) -> PathBuf {
    let store = seed_store(env.root(), true, 0);
    let database = store.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    let db = noko_store_sqlite::schema::open(&store).unwrap();
    let payload: String = db
        .connection()
        .query_row(
            "SELECT payload_json FROM work_tasks WHERE id='task-1'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    let mut task: noko_work::task::Task = serde_json::from_str(&payload).unwrap();
    if let Some(noko_work::model::TaskPlan::Workflow { workflow }) = &mut task.plan {
        workflow.workflow_definition_dir = None;
    }
    db.connection()
        .execute(
            "UPDATE work_tasks SET payload_json=?1 WHERE id='task-1'",
            [serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
    store
}

fn register(env: &IsolatedNokoEnv, relative: &str) {
    env.register_workflow_path(&env.root().join(relative));
}

fn register_caller(env: &IsolatedNokoEnv) {
    register(env, CALLEE);
    register(env, "fixture");
}

#[test]
fn task_run_calls_a_workflow_from_add_on_steps() {
    let env = IsolatedNokoEnv::new();
    let store = seeded(&env);
    caller(env.root(), compose("first", "first"));
    register_caller(&env);
    let output = run(&env);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(state(&env), "succeeded", "{output:?}");
    assert_called_once(&store);
}

#[test]
fn task_run_refuses_a_missing_callee_before_any_attempt() {
    let env = IsolatedNokoEnv::new();
    let store = seeded(&env);
    caller(env.root(), compose("first", "first"));
    std::fs::remove_dir_all(env.root().join(CALLEE)).unwrap();
    register(&env, "fixture");
    let output = run(&env);
    assert!(!output.status.success(), "{output:?}");
    assert_eq!(state(&env), "ready", "{output:?}");
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM workflow_runtime_snapshots"),
        0
    );
}

fn noko_run(env: &IsolatedNokoEnv) -> std::process::Output {
    env.command().args(["run", "fixture"]).output().unwrap()
}

#[test]
fn run_calls_a_workflow_from_add_on_steps() {
    let env = IsolatedNokoEnv::new();
    let store = seeded(&env);
    caller(env.root(), compose("first", "first"));
    register_caller(&env);
    let output = noko_run(&env);
    assert!(output.status.success(), "{output:?}");
    assert_called_once(&store);
}

#[test]
fn run_rejects_a_host_command_caller_with_the_ratified_message() {
    let env = IsolatedNokoEnv::new();
    let store = seeded(&env);
    caller(
        env.root(),
        json!({"id": "first", "nodeType": "command", "variables": {},
            "command": {"executable": "scripts/synthetic.sh", "argvTemplate": []}}),
    );
    register_caller(&env);
    let output = noko_run(&env);
    assert!(!output.status.success(), "{output:?}");
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(text.contains("ratified rule P7-11"), "{text}");
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM workflow_runtime_snapshots"),
        0
    );
}

#[test]
fn task_run_calls_a_chain_of_two_workflows() {
    let env = IsolatedNokoEnv::new();
    let _store = seeded(&env);
    deep_caller(env.root(), Grand::Sound);
    register(&env, GRAND);
    register_caller(&env);
    let output = run(&env);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(state(&env), "succeeded", "{output:?}");
}

fn assert_grand_refused(kind: Grand, reason: &str) {
    let env = IsolatedNokoEnv::new();
    let store = seeded(&env);
    if kind == Grand::Invalid {
        deep_caller(env.root(), Grand::Sound);
        register(&env, GRAND);
        write_grand(env.root(), kind);
        // Emulate a corrupted catalog row: normal registration rejects this invalid definition.
        let definition =
            std::fs::read_to_string(env.root().join(GRAND).join("workflow.json")).unwrap();
        let db = noko_store_sqlite::schema::open(&store).unwrap();
        let payloads: String = db
            .connection()
            .query_row(
                "SELECT payloads_json FROM workflows WHERE id='grand'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let digest = noko_store_sqlite::workflows::admission::compute_workflow_digest(
            &definition,
            &payloads,
            &[],
        );
        db.connection()
            .execute(
                "UPDATE workflows SET definition_json=?1, digest=?2 WHERE id='grand'",
                [&definition, &digest],
            )
            .unwrap();
    } else {
        deep_caller(env.root(), kind);
        register(&env, GRAND);
    }
    register_caller(&env);
    let output = run(&env);
    assert!(!output.status.success(), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains(reason), "{stderr}");
    for (table, rows) in admission_rows(&store) {
        assert_eq!(rows, 0, "{table}: {stderr}");
    }
    assert_eq!(state(&env), "ready", "{output:?}");
}

#[test]
fn task_run_refuses_an_invalid_grand_callee_before_any_row() {
    assert_grand_refused(Grand::Invalid, "external callee admission failed");
}

#[test]
fn task_run_refuses_a_missing_grand_callee_entry_before_any_row() {
    assert_grand_refused(Grand::MissingEntry, "external_callee_missing_entry");
}

#[test]
fn task_run_refuses_an_untimed_grand_callee_before_any_row() {
    assert_grand_refused(
        Grand::Untimed,
        "step timeout requires a verified cancellation contract",
    );
}
