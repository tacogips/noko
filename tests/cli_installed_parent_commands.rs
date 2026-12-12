//! Workflow commands over a user derived workflow whose parent is only installed.
//!
//! Each assertion is paired with a control in which the parent package is
//! removed, so that it cannot pass without the installed-parent lookup.
#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Command, Output},
};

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

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &self.home)
            .env("NOKO_STATE_DIR", self.home.join("state"))
            .current_dir(&self.work)
            .output()
            .unwrap()
    }

    fn ok(&self, args: &[&str]) -> Output {
        let output = self.run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    }

    fn install(&self) {
        let source = self.package.to_str().unwrap();
        self.ok(&["package", "install", source, "--scope", "user"]);
    }

    fn remove(&self) {
        self.ok(&["package", "remove", "parent-package", "--scope", "user"]);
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
    let listed = || {
        let output = fixture.ok(&[
            "workflow",
            "list",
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
    fixture.install();
    // Installed parents are never listed themselves.
    assert_eq!(listed(), [CHILD]);
    fixture.remove();
    assert!(listed().is_empty());
}

// Only `load_resolved` reads a derived parent. The commands below inventory
// definitions, mutate registered workflows (which can never be derived) or read
// pinned registry copies. Their tests pin that an installed parent package is
// never listed or mutated itself, and that removing it changes nothing.

impl Fixture {
    fn json(&self, args: &[&str]) -> Value {
        serde_json::from_slice(&self.ok(args).stdout).unwrap()
    }

    fn listed(&self) -> Vec<(String, bool)> {
        let mut listed: Vec<_> = self.json(&["workflow", "list", "--output", "json"])["workflows"]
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
        listed.sort();
        listed
    }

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

    fn register(&self, id: &str) {
        let source = self.bundle(id, "first", false);
        self.ok(&["workflow", "register", &source, "--mutable"]);
    }

    /// The exit code and diagnostic of a command which must fail.
    fn refused(&self, args: &[&str]) -> (Option<i32>, String) {
        let output = self.run(args);
        assert!(!output.status.success(), "{args:?}");
        (output.status.code(), stderr(&output))
    }

    /// Run `check` with the parent package installed and again without it.
    fn with_and_without_parent<T: PartialEq + std::fmt::Debug>(&self, check: impl Fn() -> T) -> T {
        self.install();
        let installed = check();
        self.remove();
        assert_eq!(check(), installed);
        installed
    }
}

#[test]
fn plain_list_shows_the_derived_child_but_never_the_installed_parent() {
    let fixture = Fixture::new();
    let listed = fixture.with_and_without_parent(|| fixture.listed());
    assert_eq!(listed, [(CHILD.to_owned(), true)]);
}

#[test]
fn lifecycle_commands_never_mutate_a_derived_child_or_an_installed_parent() {
    let fixture = Fixture::new();
    let replacement = fixture.bundle(CHILD, "replacement", false);
    fixture.register("registered");
    let refusals = fixture.with_and_without_parent(|| {
        let mut refusals = Vec::new();
        for name in [CHILD, "base-flow"] {
            for action in ["activate", "deactivate", "delete"] {
                refusals.push(fixture.refused(&["workflow", action, name]));
            }
            refusals.push(fixture.refused(&["workflow", "update", name, &replacement]));
        }
        refusals
    });
    assert!(
        refusals
            .iter()
            .all(|(_, error)| !error.contains("panicked"))
    );

    // A registered workflow keeps its whole lifecycle beside the package.
    fixture.install();
    let active = |expected: bool| {
        assert!(
            fixture
                .listed()
                .contains(&("registered".to_owned(), expected))
        );
    };
    fixture.ok(&["workflow", "deactivate", "registered"]);
    active(false);
    fixture.ok(&["workflow", "activate", "registered"]);
    active(true);
    let update = fixture.bundle("registered", "second", false);
    fixture.ok(&["workflow", "update", "registered", &update]);
    fixture.ok(&["workflow", "delete", "registered"]);
    assert_eq!(fixture.listed(), [(CHILD.to_owned(), true)]);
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
fn self_improve_refuses_a_derived_child_and_accepts_a_registered_target_beside_the_package() {
    let fixture = Fixture::new();
    fixture.register("registered");
    let improve = |name: &str| {
        fixture.refused(&[
            "workflow",
            "self-improve",
            name,
            "--source-session-id",
            "absent",
            "--dry-run",
        ])
    };
    let (child, parent, registered) = fixture
        .with_and_without_parent(|| (improve(CHILD), improve("base-flow"), improve("registered")));
    // Only a registered workflow can be improved, and a derived one never is.
    assert!(child.1.contains("unknown workflow"), "{}", child.1);
    assert!(!parent.1.contains("panicked"), "{}", parent.1);
    // The registered target passes selection and fails on the absent session.
    assert!(
        !registered.1.contains("unknown workflow"),
        "{}",
        registered.1
    );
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
fn specialist_refresh_and_submit_card_the_derived_child_only() {
    let fixture = Fixture::new();
    write(&fixture.work.join("config.json"), &json!({}));
    let submit = |request: &str, workflow: &str| {
        fixture.run(&[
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
    let outcome = |round: &str| {
        let cards = fixture.json(&["specialist", "catalog-refresh", "--working-dir", "."])["cards"]
            .to_string();
        assert!(cards.contains(CHILD), "{cards}");
        assert!(!cards.contains("base-flow"), "{cards}");
        let child = submit(&format!("child-{round}"), CHILD);
        assert!(child.status.success(), "{}", stderr(&child));
        let parent = submit(&format!("parent-{round}"), "base-flow");
        assert!(!parent.status.success());
        (cards, stderr(&parent))
    };
    fixture.install();
    let installed = outcome("installed");
    fixture.remove();
    assert_eq!(outcome("removed"), installed);
}
