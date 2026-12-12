//! A derived package whose parent lives only in another installed user package.
#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Output,
};

struct Fixture {
    env: IsolatedNokoEnv,
    home: PathBuf,
    work: PathBuf,
    /// A second working directory, at another depth than `work`.
    elsewhere: PathBuf,
}

/// Package sources live outside both working directories, so that a package
/// name can never be taken for a directory.
const PARENT: &str = "parent-package";
const DERIVED: &str = "derived-package";

impl Fixture {
    fn new() -> Self {
        let env = IsolatedNokoEnv::new();
        let root = env.root().to_path_buf();
        let (home, work) = (env.home_dir().to_path_buf(), root.join("work"));
        let elsewhere = root.join("elsewhere/nested");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(work.join("registry")).unwrap();
        fs::create_dir_all(&elsewhere).unwrap();
        let fixture = Self {
            env,
            home,
            work,
            elsewhere,
        };
        fixture.packages();
        fixture
    }

    fn source(&self, name: &str) -> String {
        let sources = self.work.parent().unwrap().join("sources");
        sources.join(name).to_str().unwrap().to_owned()
    }

    fn run(&self, args: &[&str]) -> Output {
        self.run_in(&self.work, args)
    }

    fn run_in(&self, directory: &Path, args: &[&str]) -> Output {
        self.env
            .command()
            .args(args)
            .current_dir(directory)
            .output()
            .unwrap()
    }

    fn package(&self, name: &str, workflow: &str, files: &[(&str, Value)]) {
        let package = PathBuf::from(self.source(name));
        for (path, value) in files {
            let path = package.join("flows").join(workflow).join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
        }
        let manifest = |digest: &str| {
            serde_json::to_vec(&json!({
                "name": name, "version": "1.0.0", "workflowDirectory": "flows",
                // As every Riela package does; a direct install stays replayable.
                "registry": "default",
                "workflows": [workflow],
                "integrity": {"algorithm": "sha256",
                    "format": noko_pkg::manifest::INTEGRITY_FORMAT, "digest": digest}
            }))
            .unwrap()
        };
        let path = package.join("noko-package.json");
        fs::write(&path, manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap();
        let digest = noko_pkg::integrity::inspect_package(&package)
            .unwrap()
            .digest()
            .to_owned();
        fs::write(path, manifest(&digest)).unwrap();
    }

    fn packages(&self) {
        self.package(
            "parent-package",
            "base-flow",
            &[
                (
                    "workflow.json",
                    json!({"workflowId":"base-flow", "entryStepId":"worker",
                        "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
                        "steps":[{"id":"worker", "nodeId":"worker"}]}),
                ),
                (
                    "nodes/worker.json",
                    json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
                ),
            ],
        );
        self.package(
            "derived-package",
            "derived-flow",
            &[(
                "workflow.json",
                json!({"workflowId":"derived-flow", "extends":{"workflowId":"base-flow",
                    "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}}),
            )],
        );
        fs::write(
            self.work.join("scenario.json"),
            serde_json::to_vec(&json!({"mode":"strict",
                "nodes":{"worker":[{"output":{"value":1}}]}}))
            .unwrap(),
        )
        .unwrap();
    }

    fn ok(&self, directory: &Path, args: &[&str]) -> String {
        let output = self.run_in(directory, args);
        assert!(output.status.success(), "{args:?}: {}", text(&output));
        text(&output)
    }

    fn run_package(&self, command: &str, source: &str, extra: &[&str]) -> Output {
        let mut args = vec![
            "package",
            command,
            source,
            "--mock-scenario",
            "scenario.json",
        ];
        args.extend_from_slice(extra);
        self.run(&args)
    }

    fn publish(&self, confirmation: &str) -> Output {
        self.run(&[
            "package",
            "publish",
            &self.source(DERIVED),
            confirmation,
            "--registry-local-path",
            "registry",
        ])
    }
}

fn text(output: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

fn find(root: &Path, name: &str) -> Option<PathBuf> {
    for entry in fs::read_dir(root).ok()?.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = find(&path, name) {
                return Some(found);
            }
        } else if path.ends_with(name) {
            return Some(path);
        }
    }
    None
}

#[test]
fn derived_package_needs_its_parent_installed() {
    let fixture = Fixture::new();
    for output in [
        fixture.run_package("run", &fixture.source(DERIVED), &[]),
        fixture.publish("--dry-run"),
    ] {
        assert!(!output.status.success(), "{}", text(&output));
        assert!(
            text(&output).contains("extends missing base 'base-flow'"),
            "{}",
            text(&output)
        );
    }
}

#[test]
fn derived_package_runs_and_publishes_with_an_installed_parent() {
    let fixture = Fixture::new();
    fixture.ok(
        &fixture.work,
        &[
            "package",
            "install",
            &fixture.source(PARENT),
            "--scope",
            "user",
        ],
    );

    for command in ["run", "temp-run"] {
        let output = fixture.run_package(command, &fixture.source(DERIVED), &[]);
        assert!(output.status.success(), "{command}: {}", text(&output));
    }
    let output = fixture.publish("--dry-run");
    assert!(output.status.success(), "{}", text(&output));
    let output = fixture.publish("--yes");
    assert!(output.status.success(), "{}", text(&output));
    // The inferred backend is the one the inheritance patch selected.
    let record =
        find(&fixture.work, "package-registry/derived-package.json").expect("publication record");
    let record: Value = serde_json::from_slice(&fs::read(record).unwrap()).unwrap();
    assert_eq!(record["backends"], json!(["claude-code-agent"]));

    // The package source also validates by path.
    let definition = format!("{}/flows/derived-flow", fixture.source(DERIVED));
    fixture.ok(
        &fixture.work,
        &["workflow", "validate", "--file", &definition],
    );
}

#[test]
fn installed_derived_package_runs_by_name() {
    let fixture = Fixture::new();
    let user = ["--scope", "user"];
    for source in [fixture.source(PARENT), fixture.source(DERIVED)] {
        fixture.ok(
            &fixture.work,
            &["package", "install", &source, "--scope", "user"],
        );
    }
    // With the source gone, only the installed copy can satisfy the name.
    fs::remove_dir_all(fixture.source(DERIVED)).unwrap();
    assert!(!fixture.work.join(DERIVED).exists());
    let output = fixture.run_package("run", DERIVED, &user);
    assert!(output.status.success(), "{}", text(&output));
    // temp-run accepts local paths, not installed package names.
    let output = fixture.run_package("temp-run", DERIVED, &user);
    assert!(!output.status.success(), "{}", text(&output));
    assert!(
        text(&output).contains("package path not found: derived-package"),
        "{}",
        text(&output)
    );
    // The project scope has no such installation.
    let output = fixture.run_package("run", DERIVED, &[]);
    assert!(!output.status.success(), "{}", text(&output));
}

#[test]
fn user_scope_packages_do_not_depend_on_the_working_directory() {
    let fixture = Fixture::new();
    let (work, elsewhere) = (fixture.work.clone(), fixture.elsewhere.clone());
    let list = ["package", "list", "--scope", "user"];
    fixture.ok(
        &work,
        &[
            "package",
            "install",
            &fixture.source(PARENT),
            "--scope",
            "user",
        ],
    );
    assert!(fixture.home.join(".noko/noko-lock.json").is_file());
    assert!(!work.join("noko-lock.json").exists());
    assert!(fixture.ok(&elsewhere, &list).contains("parent-package"));

    // The installed parent is found from a directory that never installed it.
    let definition = format!("{}/flows/derived-flow", fixture.source(DERIVED));
    fixture.ok(&elsewhere, &["workflow", "validate", "--file", &definition]);

    // The recorded relative source is resolved from the lockfile root, and a
    // typed path from the working directory.
    fixture.ok(&elsewhere, &["package", "ci", "--scope", "user"]);
    let typed = format!("../../sources/{PARENT}");
    fixture.ok(
        &elsewhere,
        &["package", "install", &typed, "--locked", "--scope", "user"],
    );
    let wrong = fixture.run_in(
        &elsewhere,
        &[
            "package",
            "install",
            "../sources/parent-package",
            "--locked",
            "--scope",
            "user",
        ],
    );
    assert!(!wrong.status.success(), "{}", text(&wrong));

    fixture.ok(
        &elsewhere,
        &["package", "remove", "parent-package", "--scope", "user"],
    );
    assert!(!fixture.ok(&work, &list).contains("parent-package"));
    let output = fixture.run_in(&elsewhere, &["workflow", "validate", "--file", &definition]);
    assert!(!output.status.success(), "{}", text(&output));
}

/// The parent borrows its node from a third package: publication has to follow
/// the `nodeRef` through the parent, as a run does.
#[test]
fn publication_resolves_an_external_node_ref_inside_a_parent() {
    let fixture = Fixture::new();
    fixture.package(
        "ref-parent-package",
        "ref-base",
        &[(
            "workflow.json",
            json!({"workflowId":"ref-base", "entryStepId":"worker",
                "nodes":[{"id":"worker",
                    "nodeRef":{"workflowId":"lender-flow", "nodeId":"worker"}}],
                "steps":[{"id":"worker", "nodeId":"worker"}]}),
        )],
    );
    fixture.package(
        "lender-package",
        "lender-flow",
        &[
            (
                "workflow.json",
                json!({"workflowId":"lender-flow", "entryStepId":"worker",
                    "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
                    "steps":[{"id":"worker", "nodeId":"worker"}]}),
            ),
            (
                "nodes/worker.json",
                json!({"id":"worker", "executionBackend":"cursor-cli-agent",
                    "model":"synthetic"}),
            ),
        ],
    );
    fixture.package(
        "ref-derived-package",
        "ref-derived",
        &[(
            "workflow.json",
            json!({"workflowId":"ref-derived", "extends":{"workflowId":"ref-base"}}),
        )],
    );
    let install = |name: &str| {
        fixture.ok(
            &fixture.work,
            &[
                "package",
                "install",
                &fixture.source(name),
                "--scope",
                "user",
            ],
        );
    };
    let publish = |confirmation: &str| {
        fixture.run(&[
            "package",
            "publish",
            &fixture.source("ref-derived-package"),
            confirmation,
            "--registry-local-path",
            "registry",
        ])
    };
    let missing_parent_dependency = fixture.run(&[
        "package",
        "install",
        &fixture.source("ref-parent-package"),
        "--scope",
        "user",
    ]);
    assert!(
        !missing_parent_dependency.status.success(),
        "{}",
        text(&missing_parent_dependency)
    );
    assert!(
        text(&missing_parent_dependency).contains("shared node not found"),
        "{}",
        text(&missing_parent_dependency)
    );
    let missing = publish("--dry-run");
    assert!(!missing.status.success(), "{}", text(&missing));

    install("lender-package");
    install("ref-parent-package");
    let output = publish("--yes");
    assert!(output.status.success(), "{}", text(&output));
    let record = find(&fixture.work, "package-registry/ref-derived-package.json")
        .expect("publication record");
    let record: Value = serde_json::from_slice(&fs::read(record).unwrap()).unwrap();
    assert_eq!(record["backends"], json!(["cursor-cli-agent"]));
}
