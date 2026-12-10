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
        .env("NOKO_STATE_DIR", home.join("state"))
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
    let enveloped = success(home.path(), &["routine", "list", "--output", "json"]);
    assert_eq!(enveloped["records"][0]["routineId"], id);
    assert!(enveloped.get("data").is_none());
    let attached = run(
        home.path(),
        &["routine", "list", "--extra-test-flag=synthetic-value"],
    );
    let actual: Value = serde_json::from_slice(&attached.stdout).unwrap();
    assert_eq!(actual["error"], "Unknown option '--extra-test-flag'");
    assert!(!String::from_utf8_lossy(&attached.stdout).contains("synthetic-value"));
    assert_eq!(
        run(home.path(), &["routine", "list", "--output", "yaml"])
            .status
            .code(),
        Some(2)
    );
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
        listed["workflows"]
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

#[test]
fn routine_unknown_options_use_compatible_error_envelope() {
    let home = tempfile::tempdir().unwrap();
    for action in [
        "create",
        "list",
        "inspect",
        "disable",
        "enable",
        "complete",
        "delete",
        "set-overlap-policy",
    ] {
        let output = run(home.path(), &["routine", action, "--unknown-option"]);
        assert_eq!(output.status.code(), Some(1), "{action}");
        assert!(output.stderr.is_empty(), "{action}");
        let actual: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(
            actual,
            serde_json::json!({
                "command": action,
                "error": "Unknown option '--unknown-option'",
                "exitCode": 1,
                "scope": "routine"
            })
        );
    }
    assert_eq!(
        run(home.path(), &["routine", "list", "--output", "yaml"])
            .status
            .code(),
        Some(2)
    );
}

#[test]
fn routine_event_root_actions_preserve_target_and_results() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    // An explicit routine store does not initialize the application's private root.
    // The full event-backed schema still requires that host configuration root.
    let app_root = root.join(".noko/nokoapp");
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let events = root.join("events");
    std::fs::create_dir(&events).unwrap();
    let working = root.to_str().unwrap();
    let created = success(
        &root,
        &[
            "routine",
            "create",
            "--name",
            "Event fixture",
            "--task",
            "Synthetic task",
            "--workflow",
            "example",
            "--every",
            "30m",
            "--routine-store",
            "routines",
            "--event-root",
            "events",
            "--working-dir",
            working,
        ],
    );
    let id = created["target"].as_str().unwrap();
    assert!(!id.is_empty());
    assert_eq!(created["data"]["createRoutine"]["routine"]["routineId"], id);
    let routine = &created["data"]["createRoutine"]["routine"];
    for (dir, field) in [("sources", "sourceId"), ("bindings", "bindingId")] {
        let name = routine[field].as_str().unwrap();
        assert!(events.join(dir).join(format!("{name}.json")).is_file());
    }
    for (action, expected) in [("disable", "DISABLED"), ("enable", "ACTIVE")] {
        let result = success(
            &root,
            &[
                "routine",
                action,
                id,
                "--routine-store",
                "routines",
                "--event-root",
                "events",
                "--working-dir",
                working,
            ],
        );
        assert_eq!(result["target"], id);
        assert_eq!(
            result["data"]["setRoutineStatus"]["routine"]["status"],
            expected
        );
        for (dir, field) in [("sources", "sourceId"), ("bindings", "bindingId")] {
            let name = routine[field].as_str().unwrap();
            let value: Value = serde_json::from_slice(
                &std::fs::read(events.join(dir).join(format!("{name}.json"))).unwrap(),
            )
            .unwrap();
            assert_eq!(value["enabled"], expected == "ACTIVE");
            if dir == "bindings" {
                assert_eq!(value["routineId"], id);
                assert_eq!(value["workflowName"], "example");
                assert_eq!(value["inputMapping"]["template"]["task"], "Synthetic task");
            }
        }
    }
    let inspected = success(
        &root,
        &[
            "routine",
            "inspect",
            id,
            "--routine-store",
            "routines",
            "--event-root",
            "events",
            "--working-dir",
            working,
        ],
    );
    assert_eq!(inspected["target"], id);
    assert_eq!(
        inspected["data"]["routine"]["routine"]["task"],
        "Synthetic task"
    );
    let overlap = success(
        &root,
        &[
            "routine",
            "set-overlap-policy",
            id,
            "--overlap-policy",
            "queue",
            "--max-queued-runs",
            "2",
            "--routine-store",
            "routines",
            "--event-root",
            "events",
            "--working-dir",
            working,
        ],
    );
    assert_eq!(overlap["target"], id);
    assert_eq!(
        overlap["data"]["setRoutineOverlapPolicy"]["routine"]["overlapPolicy"],
        "queue"
    );
    let completed = success(
        &root,
        &[
            "routine",
            "complete",
            id,
            "--note",
            "done",
            "--routine-store",
            "routines",
            "--event-root",
            "events",
            "--working-dir",
            working,
        ],
    );
    assert_eq!(completed["target"], id);
    assert_eq!(
        completed["data"]["completeRoutine"]["routine"]["completionNote"],
        "done"
    );
    let deleted = success(
        &root,
        &[
            "routine",
            "delete",
            id,
            "--routine-store",
            "routines",
            "--event-root",
            "events",
            "--working-dir",
            working,
        ],
    );
    assert_eq!(deleted["target"], id);
    assert_eq!(deleted["data"]["deleteRoutine"]["accepted"], true);
}
