//! Cross-workflow calls through `noko run`, `work task run` and handover.
//!
//! Every node is a built-in add-on, so no agent vendor or host command runs.
//! HOME and the state directory are temporary.
mod work_task_support;

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use work_task_support::{
    CALLEE, Grand, admission_rows, caller, compose, deep_caller, isolated_home, seed_store, task,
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

fn run(root: &Path, store: &Path) -> std::process::Output {
    task(
        root,
        &[
            "task",
            "run",
            "task-1",
            "--session-store",
            store.to_str().unwrap(),
        ],
    )
}

fn state(root: &Path, store: &Path) -> Value {
    let show = task(
        root,
        &[
            "task",
            "show",
            "task-1",
            "--session-store",
            store.to_str().unwrap(),
        ],
    );
    serde_json::from_slice::<Value>(&show.stdout).unwrap()["state"].clone()
}

fn seeded(root: &Path) -> PathBuf {
    seed_store(root, true, 0)
}

#[test]
fn task_run_calls_a_workflow_from_add_on_steps() {
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    caller(root.path(), compose("first", "first"));
    let output = run(root.path(), &store);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(state(root.path(), &store), "succeeded", "{output:?}");
    assert_called_once(&store);
}

#[test]
fn task_run_refuses_a_missing_callee_before_any_attempt() {
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    caller(root.path(), compose("first", "first"));
    std::fs::remove_dir_all(root.path().join(CALLEE)).unwrap();
    let output = run(root.path(), &store);
    assert!(!output.status.success(), "{output:?}");
    assert_eq!(state(root.path(), &store), "ready", "{output:?}");
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM workflow_runtime_snapshots"),
        0
    );
}

fn noko_run(root: &Path) -> std::process::Output {
    let root = root.canonicalize().unwrap();
    task(
        &root,
        &[
            "run",
            root.join("fixture").to_str().unwrap(),
            "--session-store",
            root.join("store").to_str().unwrap(),
        ],
    )
}

#[test]
fn run_calls_a_workflow_from_add_on_steps() {
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    caller(root.path(), compose("first", "first"));
    let output = noko_run(root.path());
    assert!(output.status.success(), "{output:?}");
    assert_called_once(&store);
}

#[test]
fn run_rejects_a_host_command_caller_with_the_ratified_message() {
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    caller(
        root.path(),
        json!({"id": "first", "nodeType": "command", "variables": {},
            "command": {"executable": "scripts/synthetic.sh", "argvTemplate": []}}),
    );
    let output = noko_run(root.path());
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
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    deep_caller(root.path(), Grand::Sound);
    let output = run(root.path(), &store);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(state(root.path(), &store), "succeeded", "{output:?}");
}

fn assert_grand_refused(kind: Grand, reason: &str) {
    let root = isolated_home::socket_root();
    let store = seeded(root.path());
    deep_caller(root.path(), kind);
    let output = run(root.path(), &store);
    assert!(!output.status.success(), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains(reason), "{stderr}");
    for (table, rows) in admission_rows(&store) {
        assert_eq!(rows, 0, "{table}: {stderr}");
    }
    assert_eq!(state(root.path(), &store), "ready", "{output:?}");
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
