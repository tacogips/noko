use serde_json::Value;
use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output},
};
fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &home)
        .current_dir(&home)
        .args(args)
        .output()
        .unwrap()
}
fn success(home: &Path, args: &[&str]) -> Value {
    let result = run(home, args);
    assert!(
        result.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
}
fn create(home: &Path) -> String {
    let value = success(
        home,
        &[
            "routine",
            "create",
            "--name",
            "Example",
            "--task",
            "Do work",
            "--workflow",
            "fixture/workflow",
            "--every",
            "1h",
        ],
    );
    value["data"]["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap()
        .to_owned()
}
#[test]
fn routine_paths_match_catalog() {
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(p, _)| p.starts_with("noko routine "))
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(p, _)| *p).collect();
    assert_eq!(
        paths,
        [
            "noko routine create",
            "noko routine list",
            "noko routine inspect",
            "noko routine enable",
            "noko routine disable",
            "noko routine complete",
            "noko routine set-overlap-policy",
            "noko routine delete"
        ]
        .into_iter()
        .collect()
    );
    let home = tempfile::tempdir().unwrap();
    for (path, options) in entries {
        let action = path.split_whitespace().last().unwrap();
        let output = run(home.path(), &["routine", action, "--help"]);
        assert!(output.status.success());
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option), "{path} help is missing {option}");
        }
    }
}
#[test]
fn routine_create_list_inspect_roundtrip() {
    let home = tempfile::tempdir().unwrap();
    let id = create(home.path());
    let listed = success(home.path(), &["routine", "list"]);
    assert_eq!(listed["data"]["routines"]["routines"][0]["routineId"], id);
    let inspected = success(home.path(), &["routine", "inspect", &id]);
    assert_eq!(inspected["data"]["routine"]["routine"]["name"], "Example");
}
#[test]
fn routine_enable_disable_complete_delete() {
    let home = tempfile::tempdir().unwrap();
    let id = create(home.path());
    for (action, status) in [("disable", "DISABLED"), ("enable", "ACTIVE")] {
        let value = success(home.path(), &["routine", action, &id]);
        assert_eq!(
            value["data"]["setRoutineStatus"]["routine"]["status"],
            status
        );
    }
    let value = success(home.path(), &["routine", "complete", &id, "--note", "done"]);
    assert_eq!(
        value["data"]["completeRoutine"]["routine"]["completionNote"],
        "done"
    );
    let value = success(home.path(), &["routine", "delete", &id]);
    assert_eq!(value["data"]["deleteRoutine"]["accepted"], true);
}
#[test]
fn completing_routine_deactivates_workflow() {
    let home = tempfile::tempdir().unwrap();
    let source = home.path().canonicalize().unwrap().join("fixture-source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let registered = run(
        home.path(),
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    assert!(
        registered.status.success(),
        "{}",
        String::from_utf8_lossy(&registered.stderr)
    );
    let created = success(
        home.path(),
        &[
            "routine",
            "create",
            "--name",
            "Example",
            "--task",
            "Do work",
            "--workflow",
            "fixture",
            "--every",
            "1h",
            "--deactivate-workflow-on-completion",
        ],
    );
    let id = created["data"]["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    let completed = success(home.path(), &["routine", "complete", id]);
    let diagnostics = completed["data"]["completeRoutine"]["diagnostics"]
        .as_array()
        .unwrap();
    assert!(
        diagnostics
            .iter()
            .any(|value| value.as_str() == Some("workflow=fixture deactivated")),
        "{diagnostics:?}"
    );
    assert!(!diagnostics.iter().any(|value| {
        value
            .as_str()
            .unwrap_or_default()
            .contains("no activator configured")
    }));
    let listed = success(
        home.path(),
        &[
            "workflow",
            "list",
            "--activation",
            "deactivated",
            "--output",
            "json",
        ],
    );
    assert!(
        listed
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["id"] == "fixture" && row["active"] == false)
    );
}
#[test]
fn routine_set_overlap_policy_and_clear() {
    let home = tempfile::tempdir().unwrap();
    let id = create(home.path());
    let value = success(
        home.path(),
        &[
            "routine",
            "set-overlap-policy",
            &id,
            "--overlap-policy",
            "queue",
            "--max-queued-runs",
            "2",
        ],
    );
    assert_eq!(
        value["data"]["setRoutineOverlapPolicy"]["routine"]["overlapPolicy"],
        "queue"
    );
    let value = success(
        home.path(),
        &[
            "routine",
            "set-overlap-policy",
            &id,
            "--clear-overlap-policy",
        ],
    );
    assert!(value["data"]["setRoutineOverlapPolicy"]["routine"]["overlapPolicy"].is_null());
}
#[test]
fn routine_schedule_and_every_conflict_exit_2() {
    let home = tempfile::tempdir().unwrap();
    let output = run(
        home.path(),
        &[
            "routine",
            "create",
            "--name",
            "n",
            "--task",
            "t",
            "--workflow",
            "w",
            "--every",
            "1h",
            "--schedule",
            "0 0 * * * *",
        ],
    );
    assert_eq!(output.status.code(), Some(2));
}
#[test]
fn routine_limit_out_of_range_exit_2() {
    let home = tempfile::tempdir().unwrap();
    for limit in ["0", "1001"] {
        assert_eq!(
            run(home.path(), &["routine", "list", "--limit", limit])
                .status
                .code(),
            Some(2)
        );
    }
}

#[test]
fn routine_unknown_id_exits_1() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(
        run(home.path(), &["routine", "inspect", "missing"])
            .status
            .code(),
        Some(1)
    );
}
