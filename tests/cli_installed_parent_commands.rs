//! Workflow commands over a user derived workflow whose parent is only installed.
//!
//! Each assertion is paired with a control in which the parent package is
//! removed, so that it cannot pass without the installed-parent lookup.
#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf, process::Output};

const CHILD: &str = "user-derived";
const MARKER: &str = "described only by the installed parent";

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    work: PathBuf,
    package: PathBuf,
}

impl Fixture {
    /// A user-authored derived workflow beside a not yet installed parent.
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let fixture = Self {
            home: root.join("home"),
            work: root.join("work"),
            package: root.join("sources/parent-package"),
            _temp: temp,
        };
        fs::create_dir_all(&fixture.work).unwrap();
        write(
            &fixture
                .home
                .join(".noko/nokoapp/workflows/workflows")
                .join(CHILD)
                .join("workflow.json"),
            &json!({"workflowId":CHILD, "extends":{"workflowId":"base-flow"}}),
        );
        let flow = fixture.package.join("flows/base-flow");
        write(
            &flow.join("workflow.json"),
            &json!({"workflowId":"base-flow", "description":MARKER, "entryStepId":"worker",
                "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
                "steps":[{"id":"worker", "nodeId":"worker"}]}),
        );
        write(
            &flow.join("nodes/worker.json"),
            &json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
        );
        let manifest = |digest: &str| {
            json!({"name":"parent-package", "version":"1.0.0", "workflowDirectory":"flows",
                "registry":"default", "workflows":["base-flow"],
                "integrity":{"algorithm":"sha256",
                    "format":noko_pkg::manifest::INTEGRITY_FORMAT, "digest":digest}})
        };
        let path = fixture.package.join("noko-package.json");
        write(&path, &manifest(&format!("sha256:{}", "0".repeat(64))));
        let inspected = noko_pkg::integrity::inspect_package(&fixture.package).unwrap();
        write(&path, &manifest(inspected.digest()));
        for directory in [".noko", ".noko/nokoapp", ".noko/nokoapp/workflows"] {
            fs::set_permissions(
                fixture.home.join(directory),
                fs::Permissions::from_mode(0o700),
            )
            .unwrap();
        }
        fixture
    }
}

fn write(path: &std::path::Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

#[test]
fn history_commands_load_a_derived_workflow_through_its_installed_parent() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let register = run(&["workflow", "register", child.to_str().unwrap()]);
    assert!(!register.status.success());
    let ok = |args: &[&str]| {
        let output = run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    ok(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    ok(&["workflow", "register", child.to_str().unwrap()]);
    let versions = ok(&["workflow", "versions", CHILD, "--output", "json"]);
    let versions: Value = serde_json::from_slice(&versions.stdout).unwrap();
    let snapshot = versions["snapshots"][0]["snapshotId"].as_str().unwrap();
    let check = || {
        ok(&["workflow", "versions", CHILD]);
        ok(&["workflow", "version", "show", CHILD, snapshot]);
        ok(&["workflow", "version", "diff", CHILD, snapshot, snapshot]);
        ok(&["workflow", "restore", CHILD, snapshot, "--yes"]);
    };
    check();
    ok(&["package", "remove", "parent-package", "--scope", "user"]);
    check();
}

#[test]
fn list_description_filter_reads_a_description_from_the_installed_parent() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let run = |args: &[&str]| {
        let output = env
            .command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    let listed = || {
        let output = run(&[
            "workflow",
            "list",
            "--source",
            "user",
            "--description",
            MARKER,
            "--output",
            "json",
        ]);
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        value["workflows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["name"].as_str().unwrap().to_owned())
            .collect::<Vec<_>>()
    };
    assert!(listed().is_empty());
    run(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    assert!(listed().is_empty());
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    assert_eq!(listed(), [CHILD]);
    run(&["package", "remove", "parent-package", "--scope", "user"]);
    assert_eq!(listed(), [CHILD]);
}

// Exercise package ownership and self-contained registered workflows.

impl Fixture {
    /// A registrable workflow bundle outside every catalog root.
    fn bundle(&self, id: &str, description: &str, gated: bool) -> String {
        let source = self.work.join(format!("bundles/{description}/{id}"));
        let mut workflow = json!({"id":id, "description":description,
            "nodeRegistry":[{"id":"review", "nodeFile":"review.json"}],
            "steps":[{"id":"review", "nodeId":"review"}]});
        if gated {
            workflow["loop"] = json!({"gates":[{"id":"review-gate", "stepId":"review"}]});
        }
        write(&source.join("workflow.json"), &workflow);
        write(
            &source.join("review.json"),
            &json!({"nodeType":"agent", "model":"original"}),
        );
        source.to_str().unwrap().to_owned()
    }
}

#[test]
fn list_filters_user_child_and_exposes_installed_parent() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let run = |args: &[&str]| {
        let output = env
            .command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    run(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    let listed = || {
        let output = run(&["workflow", "list", "--source", "user", "--output", "json"]);
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        value["workflows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| {
                (
                    item["name"].as_str().unwrap().to_owned(),
                    item["active"].as_bool().unwrap(),
                )
            })
            .collect::<Vec<_>>()
    };
    let all_names = || {
        let output = run(&["workflow", "list", "--output", "json"]);
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        let mut names: Vec<_> = value["workflows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["name"].as_str().unwrap().to_owned())
            .collect();
        names.sort();
        names
    };
    assert_eq!(listed(), [(CHILD.to_owned(), true)]);
    assert_eq!(all_names(), ["base-flow", CHILD]);
    run(&["package", "remove", "parent-package", "--scope", "user"]);
    assert_eq!(listed(), [(CHILD.to_owned(), true)]);
    assert_eq!(all_names(), [CHILD]);
}

#[test]
fn lifecycle_commands_respect_database_workflow_ownership() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let ok = |args: &[&str]| {
        let output = run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    let source = fixture.bundle("registered", "first", false);
    env.register_workflow_path(std::path::Path::new(&source));
    ok(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    let replacement = fixture.bundle("base-flow", "replacement", false);
    let package_mutations_refused = || {
        for args in [
            vec!["workflow", "delete", "base-flow"],
            vec!["workflow", "update", "base-flow", &replacement],
        ] {
            let result = run(&args);
            assert!(!result.status.success(), "{args:?}");
            assert!(!stderr(&result).contains("panicked"), "{}", stderr(&result));
        }
    };
    package_mutations_refused();
    ok(&["workflow", "deactivate", "base-flow"]);
    ok(&["workflow", "activate", "base-flow"]);
    let child_update = fixture.bundle(CHILD, "replacement", false);
    let exercise_child = || {
        ok(&["workflow", "deactivate", CHILD]);
        ok(&["workflow", "activate", CHILD]);
        ok(&["workflow", "update", CHILD, &child_update]);
        ok(&["workflow", "delete", CHILD]);
    };
    exercise_child();
    env.register_workflow_path(&child);
    let active = |expected: bool| {
        let result = ok(&["workflow", "list", "--source", "user", "--output", "json"]);
        let rows: Value = serde_json::from_slice(&result.stdout).unwrap();
        assert!(
            rows["workflows"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["name"] == "registered" && row["active"] == expected)
        );
    };
    ok(&["workflow", "deactivate", "registered"]);
    active(false);
    ok(&["workflow", "activate", "registered"]);
    active(true);
    let update = fixture.bundle("registered", "second", false);
    ok(&["workflow", "update", "registered", &update]);
    ok(&["workflow", "delete", "registered"]);
    ok(&["package", "remove", "parent-package", "--scope", "user"]);
    ok(&["workflow", "show", CHILD]);
    package_mutations_refused();
    for action in ["activate", "deactivate"] {
        assert!(!run(&["workflow", action, "base-flow"]).status.success());
    }
    exercise_child();
}

#[test]
fn consolidate_works_beside_an_installed_parent_which_is_not_a_source() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    for name in ["first-source", "second-source"] {
        let source = fixture.bundle(name, "first", false);
        env.register_workflow_path(std::path::Path::new(&source));
    }
    let installed = env
        .command()
        .args([
            "package",
            "install",
            fixture.package.to_str().unwrap(),
            "--scope",
            "user",
        ])
        .current_dir(&fixture.work)
        .output()
        .unwrap();
    assert!(installed.status.success(), "{}", stderr(&installed));
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    let replacement = fixture.bundle("combined", "combined", false);
    let consolidate = |second: &str| {
        [
            "workflow",
            "consolidate",
            "--source",
            "first-source",
            "--source",
            second,
            "--replacement",
            &replacement,
            "--retire",
            "deactivate",
        ]
        .map(str::to_owned)
    };
    let run = |args: &[String]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let refused = run(&consolidate("base-flow"));
    assert!(!refused.status.success(), "{}", stderr(&refused));
    let accepted = run(&consolidate("second-source"));
    assert!(accepted.status.success(), "{}", stderr(&accepted));
    let listed = env
        .command()
        .args(["workflow", "list", "--source", "user", "--output", "json"])
        .current_dir(&fixture.work)
        .output()
        .unwrap();
    assert!(listed.status.success(), "{}", stderr(&listed));
    let result: Value = serde_json::from_slice(&listed.stdout).unwrap();
    let mut rows: Vec<_> = result["workflows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| {
            (
                item["name"].as_str().unwrap().to_owned(),
                item["active"].as_bool().unwrap(),
            )
        })
        .collect();
    rows.sort();
    assert_eq!(
        rows,
        [
            ("combined".to_owned(), true),
            ("first-source".to_owned(), false),
            ("second-source".to_owned(), false),
            (CHILD.to_owned(), true),
        ]
    );
}

#[test]
fn self_improve_selects_user_workflows_beside_the_package() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let ok = |args: &[&str]| {
        let output = run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
    };
    let source = fixture.bundle("registered", "first", false);
    env.register_workflow_path(std::path::Path::new(&source));
    ok(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    let improve = |name: &str| {
        let output = run(&[
            "workflow",
            "self-improve",
            name,
            "--source-session-id",
            "absent",
            "--dry-run",
        ]);
        assert!(!output.status.success());
        assert!(!stderr(&output).contains("panicked"));
        stderr(&output)
    };
    for name in [CHILD, "registered"] {
        let error = improve(name);
        assert!(!error.contains("unknown workflow"), "{error}");
    }
    let parent_error = improve("base-flow");
    assert!(!parent_error.contains("panicked"), "{parent_error}");
    ok(&["package", "remove", "parent-package", "--scope", "user"]);
    for name in [CHILD, "registered"] {
        let error = improve(name);
        assert!(!error.contains("unknown workflow"), "{error}");
    }
    assert!(improve("base-flow").contains("unknown workflow"));
}

#[test]
fn session_gates_read_the_pinned_policy_beside_an_installed_parent() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let ok = |args: &[&str]| {
        let output = run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    let source = fixture.bundle("gated", "gated", true);
    env.register_workflow_path(std::path::Path::new(&source));
    let scenario = fixture.work.join("scenario.json");
    write(
        &scenario,
        &json!({"mode":"strict", "nodes":{"review":[{"output":{"decision":"accepted"}}]}}),
    );
    ok(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let result = ok(&[
        "workflow",
        "run",
        "gated",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--output",
        "json",
    ]);
    let result: Value = serde_json::from_slice(&result.stdout).unwrap();
    let session = result["sessionId"].as_str().unwrap();
    let gates = || {
        let output = run(&["loop", "gates", session]);
        (
            output.status.code(),
            String::from_utf8_lossy(&output.stdout).into_owned(),
            stderr(&output),
        )
    };
    let installed = gates();
    assert_eq!(installed.0, Some(0), "{installed:?}");
    assert!(
        !installed.2.contains("gate policy pending"),
        "{installed:?}"
    );
    ok(&["package", "remove", "parent-package", "--scope", "user"]);
    assert_eq!(gates(), installed);
}

#[test]
fn specialist_refresh_and_submit_follow_database_visibility() {
    let fixture = Fixture::new();
    let env = IsolatedNokoEnv::new();
    write(&fixture.work.join("config.json"), &json!({}));
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&fixture.work)
            .output()
            .unwrap()
    };
    let ok = |args: &[&str]| {
        let output = run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    };
    ok(&[
        "package",
        "install",
        fixture.package.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let child = fixture
        .home
        .join(".noko/nokoapp/workflows/workflows")
        .join(CHILD);
    env.register_workflow_path(&child);
    let cards = || {
        let output = ok(&["specialist", "catalog-refresh", "--working-dir", "."]);
        serde_json::from_slice::<Value>(&output.stdout).unwrap()["cards"].to_string()
    };
    let submit = |request: &str, workflow: &str| {
        run(&[
            "specialist",
            "submit",
            request,
            "--workflow",
            workflow,
            "--specialist-config",
            "config.json",
            "--state-root",
            "state",
        ])
    };
    let installed = cards();
    assert!(installed.contains(CHILD), "{installed}");
    assert!(installed.contains("base-flow"), "{installed}");
    for workflow in [CHILD, "base-flow"] {
        let result = submit(&format!("installed-{workflow}"), workflow);
        assert!(result.status.success(), "{}", stderr(&result));
    }
    ok(&["package", "remove", "parent-package", "--scope", "user"]);
    let removed = cards();
    assert!(removed.contains(CHILD), "{removed}");
    assert!(!removed.contains("base-flow"), "{removed}");
    let result = submit("removed-child", CHILD);
    assert!(result.status.success(), "{}", stderr(&result));
    assert!(!submit("removed-parent", "base-flow").status.success());
}
