#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use noko_surface::{Availability, Binding, SurfaceKind, catalog};
fn boolean_option(option: &str) -> bool {
    matches!(
        option,
        "--executable"
            | "--compact"
            | "--structure"
            | "--strict-host"
            | "--exclude-mutable"
            | "--mutable"
            | "--overwrite"
            | "--force"
            | "--yes"
            | "--all-workflows"
            | "--authored"
            | "--dry-run"
            | "--disable-default-loop-guard"
            | "--from-registry"
            | "--stall-recovery"
            | "--no-stall-recovery"
    )
}
fn value(option: &str) -> &'static str {
    match option {
        "--scope" | "--instance-scope" => "user",
        "--output" => "json",
        "--field" => "promptTemplate",
        "--activation" => "active",
        "--provenance" => "mutable",
        "--actor-kind" => "user",
        "--variables" | "--node-patch" | "--patch" => "{}",
        "--var" => "key=value",
        "--source-origin" => "missing-fixture=fixture",
        "--stall-strategy" => "nudge",
        "--max-steps"
        | "--max-concurrency"
        | "--max-loop-iterations"
        | "--default-timeout-ms"
        | "--timeout-ms"
        | "--agent-silence-warning-ms"
        | "--agent-silence-monitor-interval-ms"
        | "--stall-nudge-grace-seconds"
        | "--stall-max-nudges"
        | "--stall-max-handover-restarts"
        | "--limit"
        | "--keep"
        | "--history-retention" => "1",
        "--stall-check-interval-seconds" | "--stall-threshold-seconds" => "60",
        "--retire" => "deactivate",
        _ => "fixture",
    }
}
#[test]
fn workflow_paths_match_catalog() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("fixture-source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let registered = env
        .command()
        .args(["workflow", "register", source.to_str().unwrap()])
        .current_dir(root)
        .output()
        .unwrap();
    assert!(
        registered.status.success(),
        "{}",
        String::from_utf8_lossy(&registered.stderr)
    );
    let mut errors = Vec::new();
    let mut paths = 0;
    for operation in catalog() {
        if !operation
            .availability
            .contains(&(SurfaceKind::Cli, Availability::Implemented))
        {
            continue;
        }
        for binding in operation.bindings {
            let Binding::Cli { path, options } = binding else {
                continue;
            };
            if !path.starts_with("noko workflow ") {
                continue;
            }
            paths += 1;
            for option in std::iter::once(None).chain(options.iter().map(Some)) {
                // Run overrides are covered by the separate P7-16d2 slice.
                if *path == "noko workflow run" && option.is_some() {
                    continue;
                }
                let mut args: Vec<&str> = path.split_whitespace().skip(1).collect();
                if *path == "noko workflow versions --before-snapshot" {
                    args.extend(["snapshot", "missing-fixture"]);
                } else if *path == "noko workflow package" {
                    args.push("list");
                } else if *path == "noko workflow version" {
                    args.extend(["show", "missing-fixture", "snapshot"]);
                } else if *path == "noko workflow consolidate" {
                    args.extend([
                        "--source",
                        "missing-fixture",
                        "--source",
                        "other",
                        "--replacement",
                        "missing-fixture",
                        "--retire",
                        "deactivate",
                    ]);
                } else if *path != "noko workflow list"
                    && !(option == Some(&"--all-workflows")
                        && matches!(
                            *path,
                            "noko workflow definition prune"
                                | "noko workflow definition purge-history"
                        ))
                {
                    args.push("missing-fixture");
                    if *path == "noko workflow update" {
                        args.push("source");
                    }
                    if matches!(
                        *path,
                        "noko workflow restore"
                            | "noko workflow version show"
                            | "noko workflow version diff"
                    ) {
                        args.push("snapshot");
                    }
                    if *path == "noko workflow version diff" {
                        args.push("other-snapshot");
                    }
                }
                if *path == "noko workflow restore" && option != Some(&"--yes") {
                    args.push("--yes");
                }
                if let Some(option) = option {
                    args.push(option);
                    if !boolean_option(option) {
                        args.push(value(option));
                    }
                }
                let output = env
                    .command()
                    .args(&args)
                    .current_dir(root)
                    .output()
                    .unwrap();
                let stderr = String::from_utf8_lossy(&output.stderr);
                let stdout = String::from_utf8_lossy(&output.stdout);
                let expected = if (option == Some(&"--all-workflows")
                    && matches!(
                        *path,
                        "noko workflow definition prune" | "noko workflow definition purge-history"
                    ))
                    || (*path == "noko workflow list" && option != Some(&"--source"))
                    || *path == "noko workflow package"
                    || (*path == "noko workflow checkout" && option == Some(&"--source"))
                {
                    output.status.success()
                } else if *path == "noko workflow import" {
                    output.status.code() == Some(1)
                        && stderr.trim()
                            == format!(
                                "cannot inspect '{}': No such file or directory (os error 2)",
                                root.join("missing-fixture").display()
                            )
                } else if matches!(
                    *path,
                    "noko workflow register" | "noko workflow update" | "noko workflow consolidate"
                ) && option != Some(&"--expected-revision")
                {
                    let input = if *path == "noko workflow update" {
                        "source"
                    } else if option == Some(&"--replacement") {
                        "fixture"
                    } else {
                        "missing-fixture"
                    };
                    output.status.code() == Some(1)
                        && stderr.trim()
                            == format!(
                                "workflow materialization failed: cannot inspect '{}': No such file or directory (os error 2)",
                                root.join(input).display()
                            )
                } else {
                    let message = match (*path, option.copied()) {
                        ("noko workflow list", Some("--source")) => {
                            "invalid --source (expected user|package)"
                        }
                        ("noko workflow update", Some("--expected-revision")) => {
                            "invalid --expected-revision"
                        }
                        ("noko workflow validate", Some("--file")) => {
                            "cannot specify both a workflow id and --file"
                        }
                        ("noko workflow self-improve", Some("--source-session-id")) => {
                            "specify --dry-run or --yes"
                        }
                        ("noko workflow self-improve", _) => "--source-session-id is required",
                        ("noko workflow manifest validate", Some("--working-dir")) => {
                            "No such file or directory (os error 2)"
                        }
                        ("noko workflow manifest validate", _) => "Is a directory (os error 21)",
                        ("noko workflow show" | "noko workflow export", _) => {
                            "unknown workflow 'missing-fixture'"
                        }
                        (
                            "noko workflow validate"
                            | "noko workflow inspect"
                            | "noko workflow usage",
                            Some("--workflow-definition-dir"),
                        ) => "invalid workflow path",
                        (path, Some("--workflow-definition-dir"))
                            if path.starts_with("noko workflow definition ") =>
                        {
                            "invalid workflow path"
                        }
                        ("noko workflow run", _) => "unknown workflow",
                        (
                            "noko workflow delete"
                            | "noko workflow activate"
                            | "noko workflow deactivate",
                            _,
                        ) => "workflow 'missing-fixture' not found",
                        (
                            "noko workflow versions"
                            | "noko workflow versions --before-snapshot"
                            | "noko workflow version"
                            | "noko workflow restore",
                            _,
                        ) => "unknown workflow 'missing-fixture'",
                        ("noko workflow version show" | "noko workflow version diff", _) => {
                            "unknown workflow 'missing-fixture'"
                        }
                        ("noko workflow checkout", Some("--from"))
                        | ("noko workflow create", Some("--source")) => {
                            "destination already exists; use --overwrite"
                        }
                        (
                            "noko workflow validate"
                            | "noko workflow inspect"
                            | "noko workflow usage"
                            | "noko workflow status"
                            | "noko workflow checkout"
                            | "noko workflow create",
                            _,
                        ) => "unknown workflow 'missing-fixture'",
                        (path, _) if path.starts_with("noko workflow definition ") => {
                            "unknown workflow 'missing-fixture'"
                        }
                        _ => panic!("missing expected result for {path} {option:?}"),
                    };
                    let usage_error = matches!(
                        (*path, option.copied()),
                        ("noko workflow list", Some("--source"))
                            | ("noko workflow update", Some("--expected-revision"))
                            | ("noko workflow validate", Some("--file"))
                            | ("noko workflow self-improve", _)
                    );
                    output.status.code() == Some(if usage_error { 2 } else { 1 })
                        && stderr.lines().next() == Some(message)
                };
                if !expected
                    || ["unsupported", "not supported"]
                        .iter()
                        .any(|phrase| stdout.contains(phrase) || stderr.contains(phrase))
                {
                    errors.push(format!(
                        "{path} {option:?}: status {:?}: {stderr}{stdout}",
                        output.status.code()
                    ));
                }
            }
        }
    }
    assert_eq!(paths, 38, "workflow catalog count changed");
    assert!(
        errors.is_empty(),
        "workflow dispatch/option failures:\n{}",
        errors.join("\n")
    );
}
#[test]
fn workflow_registration_overwrite_and_list_description() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    let definition = source.join("workflow.json");
    std::fs::write(
        &definition,
        r#"{"id":"fixture","description":"original","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| env.command().args(args).current_dir(root).output().unwrap();
    let path = source.to_str().unwrap();
    let first = run(&["workflow", "register", path]);
    assert!(
        first.status.success(),
        "{}",
        String::from_utf8_lossy(&first.stderr)
    );
    std::fs::write(
        &definition,
        r#"{"id":"fixture","description":"updated","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let replacement = run(&["workflow", "register", path, "--overwrite"]);
    assert!(
        replacement.status.success(),
        "{}",
        String::from_utf8_lossy(&replacement.stderr)
    );
    let found = run(&[
        "workflow",
        "list",
        "--description",
        "updated",
        "--output",
        "json",
    ]);
    assert!(
        found.status.success(),
        "{}",
        String::from_utf8_lossy(&found.stderr)
    );
    let rows: serde_json::Value = serde_json::from_slice(&found.stdout).unwrap();
    assert_eq!(rows["workflows"].as_array().unwrap().len(), 1);
    let missing = run(&[
        "workflow",
        "list",
        "--description",
        "original",
        "--output",
        "json",
    ]);
    assert!(missing.status.success());
    let rows: serde_json::Value = serde_json::from_slice(&missing.stdout).unwrap();
    assert!(rows["workflows"].as_array().unwrap().is_empty());
}
#[test]
fn workflow_lifecycle_and_definition_operations() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| {
        let output = env.command().args(args).current_dir(root).output().unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    run(&["workflow", "register", source.to_str().unwrap()]);
    for action in ["validate", "inspect"] {
        let warning = run(&[
            "workflow", action, "fixture", "--host", "remote1", "--output", "json",
        ]);
        assert!(
            String::from_utf8_lossy(&warning.stderr)
                .contains("warning: host inventory unavailable")
        );
        let strict = env
            .command()
            .args([
                "workflow",
                action,
                "fixture",
                "--host",
                "remote1",
                "--strict-host",
                "--output",
                "json",
            ])
            .current_dir(root)
            .output()
            .unwrap();
        assert!(!strict.status.success(), "{action} strict host should fail");
        assert!(
            format!(
                "{}{}",
                String::from_utf8_lossy(&strict.stdout),
                String::from_utf8_lossy(&strict.stderr)
            )
            .contains("host inventory unavailable")
        );
    }
    run(&["workflow", "deactivate", "fixture"]);
    let list = run(&[
        "workflow",
        "list",
        "--activation",
        "deactivated",
        "--output",
        "json",
    ]);
    let rows: serde_json::Value = serde_json::from_slice(&list.stdout).unwrap();
    assert!(
        rows["workflows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["id"] == "fixture" && item["active"] == false)
    );
    run(&["workflow", "activate", "fixture"]);
    let list = run(&[
        "workflow",
        "list",
        "--activation",
        "active",
        "--output",
        "json",
    ]);
    let rows: serde_json::Value = serde_json::from_slice(&list.stdout).unwrap();
    assert!(
        rows["workflows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["id"] == "fixture" && item["active"] == true)
    );
    let history = run(&[
        "workflow",
        "definition",
        "history",
        "fixture",
        "--output",
        "json",
    ]);
    let history: serde_json::Value = serde_json::from_slice(&history.stdout).unwrap();
    assert!(history["current"].as_str().is_some());
    let show = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    let show: serde_json::Value = serde_json::from_slice(&show.stdout).unwrap();
    assert!(show.is_object());
    let diff = run(&[
        "workflow",
        "definition",
        "diff",
        "fixture",
        "--output",
        "json",
    ]);
    let diff: serde_json::Value = serde_json::from_slice(&diff.stdout).unwrap();
    assert_eq!(diff, serde_json::json!([]));
}
#[test]
fn workflow_lifecycle_changes_activation_and_deletes() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| env.command().args(args).current_dir(root).output().unwrap();
    for args in [
        vec!["workflow", "register", source.to_str().unwrap()],
        vec!["workflow", "deactivate", "fixture"],
        vec!["workflow", "activate", "fixture"],
        vec!["workflow", "delete", "fixture"],
    ] {
        let output = run(&args);
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let output = run(&["workflow", "inspect", "fixture"]);
    assert!(!output.status.success());
}
#[test]
fn workflow_copy_overwrite_and_consolidation() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let run = |args: &[&str]| {
        let output = env.command().args(args).current_dir(root).output().unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    for id in ["one", "two", "replacement"] {
        let source = root.join(id);
        std::fs::create_dir(&source).unwrap();
        std::fs::write(
            source.join("workflow.json"),
            format!(r#"{{"id":"{id}","nodes":[{{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{{"payload":{{"ok":true}}}}}}],"steps":[{{"id":"run","nodeId":"run"}}]}}"#),
        )
        .unwrap();
        if id != "replacement" {
            run(&["workflow", "register", source.to_str().unwrap()]);
        }
    }
    for (action, name, destination) in [
        ("checkout", "copy", "checked-out"),
        ("create", "newname", "created"),
    ] {
        run(&[
            "workflow",
            action,
            name,
            "--source",
            "one",
            "--destination",
            destination,
        ]);
        std::fs::write(root.join(destination).join("stale"), "stale").unwrap();
        run(&[
            "workflow",
            action,
            name,
            "--source",
            "one",
            "--destination",
            destination,
            "--overwrite",
        ]);
        assert!(!root.join(destination).join("stale").exists());
        let bundle: serde_json::Value = serde_json::from_slice(
            &std::fs::read(root.join(destination).join("workflow.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(
            bundle["id"],
            if action == "create" { "newname" } else { "one" }
        );
    }
    let output = run(&[
        "workflow",
        "consolidate",
        "--source",
        "one",
        "--source",
        "two",
        "--replacement",
        "replacement",
        "--retire",
        "deactivate",
        "--output",
        "json",
    ]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["workflow_id"], "replacement");
    let output = run(&[
        "workflow",
        "list",
        "--activation",
        "deactivated",
        "--output",
        "json",
    ]);
    let rows: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    for id in ["one", "two"] {
        assert!(
            rows["workflows"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["id"] == id)
        );
    }
}
#[test]
fn workflow_definition_undo_redo_export_and_restore() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| {
        let output = env.command().args(args).current_dir(root).output().unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    run(&["workflow", "register", source.to_str().unwrap()]);
    let initial = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    std::fs::write(root.join("initial-definition.json"), initial.stdout).unwrap();
    run(&[
        "workflow",
        "definition",
        "update",
        "fixture",
        "--patch",
        r#"[{"op":"add","path":"/workflow.json/description","value":"changed"}]"#,
    ]);
    for (action, expected) in [("undo", "1"), ("redo", "2")] {
        let output = run(&[
            "workflow",
            "definition",
            action,
            "fixture",
            "--output",
            "json",
        ]);
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["version"], expected);
    }
    run(&[
        "workflow",
        "definition",
        "export",
        "fixture",
        "--to",
        "exported",
        "--output",
        "text",
    ]);
    assert!(root.join("exported/workflow.json").exists());
    std::fs::write(root.join("exported/stale"), "stale").unwrap();
    run(&[
        "workflow",
        "definition",
        "export",
        "fixture",
        "--to",
        "exported",
        "--overwrite",
    ]);
    assert!(!root.join("exported/stale").exists());
    assert!(root.join("exported/workflow.json").exists());
    for format in ["text", "table"] {
        let output = run(&[
            "workflow",
            "definition",
            "history",
            "fixture",
            "--output",
            format,
        ]);
        assert!(!output.stdout.is_empty());
    }
    run(&[
        "workflow",
        "definition",
        "update",
        "fixture",
        "--patch",
        r#"[{"op":"replace","path":"/workflow.json/description","value":"changed again"}]"#,
    ]);
    let history = || {
        let output = run(&[
            "workflow",
            "definition",
            "history",
            "fixture",
            "--output",
            "json",
        ]);
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let before = history();
    let check = run(&[
        "workflow",
        "definition",
        "import",
        "fixture",
        "--from-file",
        "initial-definition.json",
        "--output",
        "json",
    ]);
    let check: serde_json::Value = serde_json::from_slice(&check.stdout).unwrap();
    assert_eq!(check["outcome"], "Differs");
    assert_eq!(history(), before);
    let dry = run(&[
        "workflow",
        "definition",
        "prune",
        "fixture",
        "--keep",
        "1",
        "--dry-run",
        "--output",
        "json",
    ]);
    let dry: serde_json::Value = serde_json::from_slice(&dry.stdout).unwrap();
    assert_eq!(dry["dryRun"], true);
    assert!(!dry["removed"].as_array().unwrap().is_empty());
    assert_eq!(history(), before);
    let forced = run(&[
        "workflow",
        "definition",
        "import",
        "fixture",
        "--from-file",
        "initial-definition.json",
        "--force",
        "--output",
        "json",
    ]);
    let forced: serde_json::Value = serde_json::from_slice(&forced.stdout).unwrap();
    assert_eq!(forced["outcome"], "ForceUpdated");
    let shown = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    let shown: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    assert!(shown["runtime"]["workflow"].get("description").is_none());
    run(&[
        "workflow",
        "definition",
        "restore",
        "fixture",
        "--version",
        "1",
        "--output",
        "json",
    ]);
    let output = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(value["runtime"]["workflow"].get("description").is_none());
    for args in [
        vec![
            "workflow",
            "definition",
            "prune",
            "fixture",
            "--keep",
            "1",
            "--output",
            "json",
        ],
        vec![
            "workflow",
            "definition",
            "purge-history",
            "fixture",
            "--dry-run",
            "--output",
            "json",
        ],
        vec![
            "workflow",
            "definition",
            "purge-history",
            "fixture",
            "--output",
            "json",
        ],
    ] {
        let output = run(&args);
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(result["removed"].is_array());
    }
}

#[test]
fn workflow_version_diff_and_restore() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    let definition = source.join("workflow.json");
    std::fs::write(&definition, r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let run = |args: &[&str]| {
        let output = env.command().args(args).current_dir(root).output().unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    run(&["workflow", "register", source.to_str().unwrap()]);
    std::fs::write(
        &definition,
        r#"{"id":"fixture","description":"changed","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    run(&["workflow", "update", "fixture", source.to_str().unwrap()]);
    let output = run(&["workflow", "versions", "fixture", "--output", "json"]);
    let snapshots: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let snapshots = snapshots["snapshots"].as_array().unwrap();
    let newest = snapshots.first().unwrap()["snapshotId"].as_str().unwrap();
    let oldest = snapshots.last().unwrap()["snapshotId"].as_str().unwrap();
    let output = run(&[
        "workflow", "version", "diff", "fixture", newest, oldest, "--output", "json",
    ]);
    let diff: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(diff["equal"], false);
    run(&[
        "workflow", "restore", "fixture", oldest, "--yes", "--output", "json",
    ]);
    let output = run(&["workflow", "inspect", "fixture", "--output", "json"]);
    let inspected: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(!inspected.to_string().contains("changed"));
}
#[test]
fn workflow_manifest_executable_and_output_formats() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let manifest = serde_json::json!({
        "name": "@owner/example", "version": "1.2.3",
        "integrity": {"algorithm": "sha256", "format": "noko-pkg-sha256-v1", "digest": format!("sha256:{}", "a".repeat(64))}
    });
    std::fs::write(
        root.join("noko-package.json"),
        serde_json::to_vec(&manifest).unwrap(),
    )
    .unwrap();
    let run = |args: &[&str]| env.command().args(args).current_dir(root).output().unwrap();
    let output = run(&[
        "workflow",
        "manifest",
        "validate",
        "noko-package.json",
        "--executable",
        "--output",
        "json",
    ]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["valid"], true);
    let output = run(&[
        "workflow",
        "manifest",
        "validate",
        "noko-package.json",
        "--executable",
        "--output",
        "text",
    ]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("valid"));
    let mut native = manifest.clone();
    native["dependencies"] = serde_json::json!([{ "packageId": "dep", "plugins": [{"name": "native", "version": "1", "executionKind": "native-bundle"}] }]);
    std::fs::write(
        root.join("riela-package.json"),
        serde_json::to_vec(&native).unwrap(),
    )
    .unwrap();
    let args = [
        "workflow",
        "manifest",
        "validate",
        "riela-package.json",
        "--output",
        "json",
    ];
    let accepted = run(&args);
    assert!(
        accepted.status.success(),
        "{}",
        String::from_utf8_lossy(&accepted.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&accepted.stdout).unwrap();
    assert_eq!(value["valid"], true);
    let rejected = run(&[&args[..], &["--executable"]].concat());
    assert!(!rejected.status.success());
    let error = String::from_utf8_lossy(&rejected.stderr);
    assert!(
        error.contains("D20") && error.contains("native-bundle"),
        "{error}"
    );
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let output = run(&["workflow", "register", source.to_str().unwrap()]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    for format in ["json", "table", "text"] {
        let output = run(&["workflow", "list", "--output", format]);
        assert!(
            output.status.success(),
            "{format}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        if format == "json" {
            let rows: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert!(
                rows["workflows"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|row| row["id"] == "fixture")
            );
        } else {
            assert!(String::from_utf8_lossy(&output.stdout).contains("fixture"));
        }
    }
}

#[path = "cli_workflow_paths/definition.rs"]
mod definition;

#[path = "cli_workflow_paths/self_improve.rs"]
mod self_improve;
