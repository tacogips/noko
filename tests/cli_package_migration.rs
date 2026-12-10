//! `package update --scope` and the one-time user lockfile migration.
use noko_pkg::{
    materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
    skills::SkillScope,
};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

const CHILD: &str = "user-derived";
const PARENT: &str = "parent-package";
const DEPENDENCY: &str = "dependency-package";

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    home: PathBuf,
    old: PathBuf,
    work: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let fixture = Self {
            home: root.join("home"),
            old: root.join("old"),
            work: root.join("elsewhere/work"),
            root,
            _temp: temp,
        };
        for directory in [&fixture.home, &fixture.old, &fixture.work] {
            fs::create_dir_all(directory).unwrap();
        }
        fixture.package(DEPENDENCY, "1.0.0", json!([]));
        fixture.package(PARENT, "1.0.0", json!([DEPENDENCY]));
        fixture
    }

    fn source(&self, name: &str) -> PathBuf {
        self.root.join("sources").join(name)
    }

    /// A directory source; the parent also carries the `base-flow` workflow.
    fn package(&self, name: &str, version: &str, dependencies: Value) {
        let source = self.source(name);
        let id = if name == PARENT {
            "base-flow"
        } else {
            "leaf-flow"
        };
        let flow = source.join("flows").join(id);
        write(
            &flow.join("workflow.json"),
            &json!({"workflowId":id, "description":version, "entryStepId":"worker",
                "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
                "steps":[{"id":"worker", "nodeId":"worker"}]}),
        );
        write(
            &flow.join("nodes/worker.json"),
            &json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
        );
        let manifest = |digest: &str| {
            json!({"name":name, "version":version, "workflowDirectory":"flows",
                "registry":"default", "workflows":[id], "dependencies":dependencies,
                "integrity":{"algorithm":"sha256",
                    "format":noko_pkg::manifest::INTEGRITY_FORMAT, "digest":digest}})
        };
        let path = source.join("noko-package.json");
        write(&path, &manifest(&format!("sha256:{}", "0".repeat(64))));
        let inspected = noko_pkg::integrity::inspect_package(&source).unwrap();
        write(&path, &manifest(inspected.digest()));
    }

    /// The layout earlier builds produced: the user store with its lockfile in
    /// the working directory of the install.
    fn install_old_layout(&self) {
        self.install_with_lock_root(&self.old);
    }

    /// Install both packages into the user store in one transaction.
    fn install_with_lock_root(&self, lock_root: &Path) {
        let materialized = [DEPENDENCY, PARENT]
            .map(|name| materialize::source(&self.source(name), lock_root, None).unwrap());
        let inputs = materialized.each_ref().map(|materialized| InstallSource {
            materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        });
        PackageStore::new(
            StoreConfig::with_lockfile_root(self.home.join(".noko"), lock_root.to_owned()),
            SkillScope::User {
                home_directory: &self.home,
                codex_home: None,
            },
        )
        .install(&inputs, OperationOptions::default(), |_| false)
        .unwrap();
    }

    fn run_in(&self, directory: &Path, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &self.home)
            .env("NOKO_STATE_DIR", self.home.join("state"))
            .current_dir(directory)
            .output()
            .unwrap()
    }

    fn run(&self, args: &[&str]) -> Output {
        self.run_in(&self.work, args)
    }

    fn ok(&self, args: &[&str]) -> Output {
        let output = self.run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
        output
    }

    /// Installed user package names and versions, with the diagnostics.
    fn listed(&self) -> (Vec<(String, String)>, String) {
        let output = self.ok(&["package", "list", "--scope", "user", "--output", "json"]);
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        let packages = value["packages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| {
                let text = |key: &str| entry[key].as_str().unwrap().to_owned();
                (text("name"), text("version"))
            })
            .collect();
        (packages, stderr(&output))
    }

    fn anchor_lock(&self) -> PathBuf {
        self.home.join(".noko/noko-lock.json")
    }
}

fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

fn versions(parent: &str, dependency: &str) -> Vec<(String, String)> {
    vec![
        (DEPENDENCY.into(), dependency.into()),
        (PARENT.into(), parent.into()),
    ]
}

#[test]
fn update_scope_user_updates_the_user_store_from_another_directory() {
    let fixture = Fixture::new();
    fs::create_dir(fixture.home.join(".noko")).unwrap();
    fixture.install_with_lock_root(&fixture.home.join(".noko"));
    let before = fs::read(fixture.anchor_lock()).unwrap();
    fixture.package(PARENT, "2.0.0", json!([DEPENDENCY]));

    // The default scope is the project, which has nothing installed here.
    let output = fixture.run(&["package", "update", PARENT]);
    assert_eq!(output.status.code(), Some(1), "{}", stderr(&output));
    let output = fixture.run(&["package", "update", PARENT, "--scope", "nowhere"]);
    assert!(
        stderr(&output).contains("scope must be project or user"),
        "{}",
        stderr(&output)
    );

    let output = fixture.ok(&["package", "update", PARENT, "--scope", "user", "--dry-run"]);
    assert!(String::from_utf8_lossy(&output.stdout).contains(PARENT));
    assert_eq!(fs::read(fixture.anchor_lock()).unwrap(), before);

    fixture.ok(&["package", "update", PARENT, "--scope", "user"]);
    assert_eq!(fixture.listed().0, versions("2.0.0", "1.0.0"));
    assert!(!fixture.work.join("noko-lock.json").exists());
    assert!(!fixture.work.join(".noko").exists());
}

#[test]
fn old_user_lockfile_is_migrated_once_and_stays_usable() {
    let fixture = Fixture::new();
    fixture.install_old_layout();
    write(
        &fixture
            .home
            .join(".noko/nokoapp/workflows/workflows")
            .join(CHILD)
            .join("workflow.json"),
        &json!({"workflowId":CHILD, "extends":{"workflowId":"base-flow"}}),
    );
    let old_lock = fixture.old.join("noko-lock.json");
    let original = fs::read(&old_lock).unwrap();
    assert!(!fixture.anchor_lock().exists());
    let history = || stderr(&fixture.run(&["workflow", "versions", CHILD]));
    // Only package commands migrate.
    assert!(history().contains("parent unavailable"), "{}", history());

    let (packages, report) = fixture.listed();
    assert_eq!(packages, versions("1.0.0", "1.0.0"));
    for name in [DEPENDENCY, PARENT] {
        let line = format!(
            "migrated {name}: copied its lock entry from {} (kept unchanged) to {}",
            old_lock.display(),
            fixture.anchor_lock().display()
        );
        assert!(report.contains(&line), "{report}");
    }
    assert_eq!(fs::read(&old_lock).unwrap(), original);
    // The rebound receipts admit the parent again.
    assert!(
        history().contains("workflow history requires an owned mutable workflow"),
        "{}",
        history()
    );

    let (packages, report) = fixture.listed();
    assert_eq!(packages, versions("1.0.0", "1.0.0"));
    assert_eq!(report, "");

    fixture.ok(&["package", "ci", "--scope", "user"]);
    fixture.package(PARENT, "2.0.0", json!([DEPENDENCY]));
    fixture.ok(&["package", "update", PARENT, "--scope", "user"]);
    assert_eq!(fixture.listed().0, versions("2.0.0", "1.0.0"));
    assert_eq!(fs::read(&old_lock).unwrap(), original);
}

#[test]
fn lockfiles_without_matching_receipts_are_not_adopted() {
    let fixture = Fixture::new();
    // A planted lockfile with no user store at all.
    let planted = fixture.work.join("noko-lock.json");
    let lock = json!({"lockfileVersion":1, "generatedBy":"noko", "packages":{
        "planted":{"name":"planted", "version":"1.0.0", "kind":"workflow",
            "source":{"kind":"Source", "reference":"planted"}}}});
    write(&planted, &lock);
    let output = fixture.run(&["package", "list", "--scope", "user"]);
    assert!(!stderr(&output).contains("migrat"), "{}", stderr(&output));
    assert!(!fixture.home.join(".noko").exists());

    // The same beside an installed user store: ignored and silent.
    let source = fixture.source(DEPENDENCY);
    fixture.ok(&[
        "package",
        "install",
        source.to_str().unwrap(),
        "--scope",
        "user",
    ]);
    let anchor = fs::read(fixture.anchor_lock()).unwrap();
    let (packages, report) = fixture.listed();
    assert_eq!(packages, [(DEPENDENCY.into(), "1.0.0".into())]);
    assert_eq!(report, "");
    assert_eq!(fs::read(fixture.anchor_lock()).unwrap(), anchor);
}

#[test]
fn an_old_entry_which_no_longer_matches_its_receipt_is_reported() {
    let fixture = Fixture::new();
    fixture.install_old_layout();
    let old_lock = fixture.old.join("noko-lock.json");
    let mut lock: Value = serde_json::from_slice(&fs::read(&old_lock).unwrap()).unwrap();
    lock["packages"][PARENT]["version"] = "9.9.9".into();
    fs::write(&old_lock, serde_json::to_vec(&lock).unwrap()).unwrap();
    let edited = fs::read(&old_lock).unwrap();

    let (packages, report) = fixture.listed();
    assert_eq!(packages, [(DEPENDENCY.into(), "1.0.0".into())]);
    assert!(report.contains("migrated dependency-package"), "{report}");
    assert!(
        report.contains("not migrated: parent-package")
            && report.contains("does not match its admission receipt"),
        "{report}"
    );
    assert_eq!(fs::read(&old_lock).unwrap(), edited);
    // Still reported, and the named repair works.
    assert!(fixture.listed().1.contains("not migrated: parent-package"));
    let source = fixture.source(PARENT);
    fixture.ok(&[
        "package",
        "install",
        source.to_str().unwrap(),
        "--scope",
        "user",
        "--overwrite",
    ]);
    assert_eq!(
        fixture.listed(),
        (versions("1.0.0", "1.0.0"), String::new())
    );
}

#[test]
fn a_lockfile_in_the_home_directory_is_migrated_with_a_scope_warning() {
    const WARNING: &str = "the home directory shares its package store with the user scope";
    let fixture = Fixture::new();
    // An earlier build run from the home directory.
    fixture.install_with_lock_root(&fixture.home);
    let old_lock = fixture.home.join("noko-lock.json");
    let original = fs::read(&old_lock).unwrap();

    let (packages, report) = fixture.listed();
    assert_eq!(packages, versions("1.0.0", "1.0.0"));
    assert!(report.contains(WARNING), "{report}");
    assert_eq!(fs::read(&old_lock).unwrap(), original);
    assert_eq!(fixture.listed().1, "");

    // A migration from any other directory does not warn.
    let other = Fixture::new();
    other.install_old_layout();
    let report = other.listed().1;
    assert!(report.contains("migrated parent-package"), "{report}");
    assert!(!report.contains(WARNING), "{report}");
}
