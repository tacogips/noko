//! Dependencies which pin their registry by URL or branch, resolved offline.
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::{Command, Output},
};

const URL: &str = "https://github.com/example/registry";
const DEPENDENCY: &str = "dependency-package";
const DEPENDENT: &str = "dependent-package";

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    work: PathBuf,
}

impl Fixture {
    fn new(dependency: Value) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let (home, work) = (root.join("home"), root.join("work"));
        fs::create_dir_all(&home).unwrap();
        let config = work.join(".noko/workflow-packages");
        fs::create_dir_all(&config).unwrap();
        fs::write(
            config.join("registries.json"),
            serde_json::to_vec(&json!({"registries":[
                {"id":"default", "url":URL, "localPath":"registry"}]}))
            .unwrap(),
        )
        .unwrap();
        package(&work, DEPENDENCY, json!([]));
        package(&work, DEPENDENT, json!([dependency]));
        Self {
            _temp: temp,
            home,
            work,
        }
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

    fn succeed(&self, args: &[&str]) {
        let output = self.run(args);
        assert!(output.status.success(), "{args:?}: {output:?}");
    }

    fn lock(&self) -> Value {
        serde_json::from_slice(&fs::read(self.work.join("noko-lock.json")).unwrap()).unwrap()
    }

    fn install_replay_and_update(&self) {
        self.succeed(&["package", "install", DEPENDENT]);
        let lock = self.lock();
        for name in [DEPENDENCY, DEPENDENT] {
            assert_eq!(lock["packages"][name]["registry"], "default", "{name}");
        }
        self.succeed(&["package", "ci"]);
        self.succeed(&["package", "install", "--locked", "--overwrite"]);
        self.succeed(&["package", "update", DEPENDENT, "--dry-run"]);
        self.succeed(&["package", "update", DEPENDENT]);
        self.succeed(&["package", "update", DEPENDENCY]);
        assert_eq!(self.lock(), lock);
    }
}

fn package(work: &Path, name: &str, dependencies: Value) {
    let root = work.join("registry/packages").join(name);
    fs::create_dir_all(&root).unwrap();
    fs::write(
        root.join("workflow.json"),
        format!(
            r#"{{"id":"{name}","nodes":[{{"id":"n1","kind":"agent"}}],"steps":[{{"id":"s1","nodeId":"n1"}}]}}"#
        ),
    )
    .unwrap();
    let manifest = |digest: &str| {
        serde_json::to_vec(&json!({
            "name": name, "version": "1.0.0", "kind": "workflow", "registry": URL,
            "dependencies": dependencies,
            "integrity": {"algorithm": "sha256",
                "format": noko_pkg::manifest::INTEGRITY_FORMAT, "digest": digest}
        }))
        .unwrap()
    };
    let path = root.join("noko-package.json");
    fs::write(&path, manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap();
    let digest = noko_pkg::integrity::inspect_package(&root)
        .unwrap()
        .digest()
        .to_owned();
    fs::write(path, manifest(&digest)).unwrap();
}

#[test]
fn dependency_pinning_registry_url_installs_replays_and_updates() {
    Fixture::new(json!({"packageId":DEPENDENCY, "registry":URL})).install_replay_and_update();
}

#[test]
fn dependency_pinning_branch_installs_replays_and_updates() {
    Fixture::new(json!({"packageId":DEPENDENCY, "registry":URL, "branch":"main"}))
        .install_replay_and_update();
}

#[test]
fn dependency_pinning_unknown_registry_url_is_not_installed() {
    let fixture = Fixture::new(json!({"packageId":DEPENDENCY,
        "registry":"https://github.com/example/elsewhere"}));
    let output = fixture.run(&["package", "install", DEPENDENT]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("dependency not found in registry"),
        "{stderr}"
    );
    assert!(!fixture.work.join("noko-lock.json").exists());
}

const SECOND: &str = "second-package";

/// Every installed file with its identity and contents.
fn tree(root: &Path) -> Vec<(PathBuf, u64, i64, i64, Vec<u8>)> {
    let mut files = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(directory) = pending.pop() {
        for entry in fs::read_dir(directory).unwrap() {
            let path = entry.unwrap().path();
            let metadata = fs::symlink_metadata(&path).unwrap();
            if metadata.is_dir() {
                pending.push(path);
            } else {
                let bytes = fs::read(&path).unwrap();
                let (inode, seconds, nanos) =
                    (metadata.ino(), metadata.ctime(), metadata.ctime_nsec());
                files.push((path, inode, seconds, nanos, bytes));
            }
        }
    }
    files.sort();
    files
}

fn shared_dependency() -> (Fixture, PathBuf) {
    let fixture = Fixture::new(json!({"packageId":DEPENDENCY, "registry":URL}));
    package(
        &fixture.work,
        SECOND,
        json!([{"packageId":DEPENDENCY, "registry":URL}]),
    );
    fixture.succeed(&["package", "install", DEPENDENT]);
    let installed = fixture
        .work
        .join(".noko/packages")
        .join(noko_pkg::index::package_filesystem_key(DEPENDENCY));
    (fixture, installed)
}

#[test]
fn installed_shared_dependency_is_left_untouched() {
    let (fixture, installed) = shared_dependency();
    let (before, locked) = (tree(&installed), fixture.lock());
    fixture.succeed(&["package", "install", SECOND]);
    assert_eq!(tree(&installed), before);
    assert_eq!(
        fixture.lock()["packages"][DEPENDENCY],
        locked["packages"][DEPENDENCY]
    );
    fixture.succeed(&["package", "install", SECOND, "--overwrite"]);
    assert_eq!(tree(&installed), before);

    // The explicitly requested package still needs --overwrite.
    let output = fixture.run(&["package", "install", DEPENDENCY]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("already exists"), "{stderr}");

    package(
        &fixture.work,
        "elsewhere-package",
        json!([{"packageId":DEPENDENCY, "registry":"https://github.com/example/elsewhere"}]),
    );
    let output = fixture.run(&["package", "install", "elsewhere-package"]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("conflicting package source"), "{stderr}");
    assert_eq!(tree(&installed), before);
}

#[test]
fn tampered_or_missing_installed_dependency_fails_closed() {
    let (fixture, installed) = shared_dependency();
    let locked = fixture.lock();
    let refused = || {
        for args in [
            &["package", "install", SECOND][..],
            &["package", "install", SECOND, "--overwrite"][..],
        ] {
            let output = fixture.run(args);
            assert_eq!(output.status.code(), Some(1), "{output:?}");
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(
                stderr.contains("missing or does not match the lock"),
                "{stderr}"
            );
            assert_eq!(fixture.lock(), locked);
        }
    };
    fs::write(installed.join("workflow.json"), r#"{"id":"changed"}"#).unwrap();
    refused();
    fs::remove_dir_all(&installed).unwrap();
    refused();
    assert!(!installed.exists());
}

fn warned(output: &Output, parent: &str, pinned: &str, recorded: &str) {
    assert!(output.status.success(), "{output:?}");
    let stderr = String::from_utf8_lossy(&output.stderr);
    let line = format!(
        "{parent} pins dependency {DEPENDENCY} to branch {pinned}, \
         but the installed dependency records {recorded}"
    );
    assert!(stderr.contains(&line), "{stderr}");
}

#[test]
fn lock_records_the_branch_and_a_new_pin_on_an_installed_dependency_warns() {
    let fixture = Fixture::new(json!({"packageId":DEPENDENCY, "branch":"main"}));
    let output = fixture.run(&["package", "install", DEPENDENT]);
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty(), "{output:?}");
    let branch = || fixture.lock()["packages"][DEPENDENCY]["branch"].clone();
    assert_eq!(branch(), "main");
    assert!(
        fixture.lock()["packages"][DEPENDENT]
            .get("branch")
            .is_none()
    );
    fixture.succeed(&["package", "update", DEPENDENCY]);
    fixture.succeed(&["package", "ci"]);
    assert_eq!(branch(), "main");

    package(
        &fixture.work,
        SECOND,
        json!([{"packageId":DEPENDENCY, "branch":"release"}]),
    );
    for args in [
        &["package", "install", SECOND][..],
        &["package", "update", SECOND, "--dry-run"][..],
        &["package", "update", SECOND][..],
    ] {
        warned(&fixture.run(args), SECOND, "release", "branch main");
    }
    assert_eq!(branch(), "main");
}

#[test]
fn a_changed_pin_on_a_dependency_without_a_recorded_branch_warns() {
    let fixture = Fixture::new(json!(DEPENDENCY));
    fixture.succeed(&["package", "install", DEPENDENT]);
    package(
        &fixture.work,
        DEPENDENT,
        json!([{"packageId":DEPENDENCY, "branch":"release"}]),
    );
    let output = fixture.run(&["package", "update", DEPENDENT]);
    warned(&output, DEPENDENT, "release", "no branch");
}

#[test]
fn tampered_or_missing_installed_dependency_can_be_repaired() {
    let (fixture, installed) = shared_dependency();
    let workflow = installed.join("workflow.json");
    let intact = fs::read(&workflow).unwrap();
    let repairs: [&[&str]; 2] = [
        &["package", "install", DEPENDENCY, "--overwrite"],
        &["package", "ci"],
    ];
    for repair in repairs {
        for remove in [false, true] {
            if remove {
                fs::remove_dir_all(&installed).unwrap();
            } else {
                fs::write(&workflow, r#"{"id":"changed"}"#).unwrap();
            }
            let output = fixture.run(&["package", "install", SECOND]);
            assert_eq!(output.status.code(), Some(1), "{output:?}");
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(
                stderr.contains("noko package install dependency-package --overwrite"),
                "{stderr}"
            );
            fixture.succeed(repair);
            assert_eq!(fs::read(&workflow).unwrap(), intact);
        }
    }
    fixture.succeed(&["package", "install", SECOND]);
}
