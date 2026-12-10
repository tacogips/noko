//! `..` in user-typed package paths, and where it stays rejected.
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

/// Commands run in `work/sub`, so everything else is reached through `..`.
struct Fixture {
    _temp: tempfile::TempDir,
    work: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let fixture = Self {
            work: root.join("work"),
            _temp: temp,
        };
        fs::create_dir_all(fixture.work.join("sub")).unwrap();
        fs::create_dir_all(fixture.work.join("registry")).unwrap();
        let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
        let flow = fixture.work.join("pkg/flows/example");
        fs::create_dir_all(&flow).unwrap();
        fs::copy(source.join("workflow.json"), flow.join("workflow.json")).unwrap();
        fs::copy(
            source.join("scenario.json"),
            fixture.work.join("scenario.json"),
        )
        .unwrap();
        manifest(&fixture.work.join("pkg"), "flows");
        fixture
    }

    fn run(&self, args: &[&str]) -> Output {
        let home = self.work.parent().unwrap().join("home");
        fs::create_dir_all(&home).unwrap();
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(self.work.join("sub"))
            .output()
            .unwrap()
    }

    fn ok(&self, args: &[&str]) {
        let output = self.run(args);
        assert!(output.status.success(), "{args:?}: {}", stderr(&output));
    }

    fn refused(&self, args: &[&str], message: &str) {
        let output = self.run(args);
        assert!(!output.status.success(), "{args:?}");
        assert!(
            stderr(&output).contains(message),
            "{args:?}: {}",
            stderr(&output)
        );
    }
}

fn manifest(package: &Path, workflow_directory: &str) {
    let value = |digest: &str| -> Value {
        json!({"name":"typed-package", "version":"1.0.0",
            "workflowDirectory":workflow_directory, "workflows":["example"],
            "integrity":{"algorithm":"sha256",
                "format":noko_pkg::manifest::INTEGRITY_FORMAT, "digest":digest}})
    };
    let path = package.join("noko-package.json");
    let write = |digest: &str| {
        fs::write(&path, serde_json::to_vec(&value(digest)).unwrap()).unwrap();
    };
    write(&format!("sha256:{}", "0".repeat(64)));
    if let Ok(inspected) = noko_pkg::integrity::inspect_package(package) {
        write(inspected.digest());
    }
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

#[test]
fn validate_pack_install_and_update_accept_parent_components() {
    let fixture = Fixture::new();
    fixture.ok(&["package", "validate", "../pkg"]);
    fixture.ok(&["package", "validate", "../sub/../pkg"]);
    fixture.ok(&[
        "package",
        "pack",
        "../pkg",
        "--destination",
        "../out.nokopkg",
    ]);
    assert!(fixture.work.join("out.nokopkg").is_file());
    fixture.ok(&["package", "validate", "../out.nokopkg"]);
    fixture.ok(&["package", "install", "../out.nokopkg"]);
    fixture.ok(&["package", "install", "--source", "../pkg", "--overwrite"]);
    fixture.ok(&["package", "ci"]);
}

#[test]
fn registry_paths_accept_parent_components() {
    let fixture = Fixture::new();
    fixture.ok(&[
        "package",
        "publish",
        "../pkg",
        "--dry-run",
        "--registry-local-path",
        "../registry",
    ]);
    fs::write(
        fixture.work.join("registry/registry-index.json"),
        serde_json::to_vec(&json!({"packages":[
            {"name":"typed-package", "version":"1.0.0", "directory":"packages/typed-package"}]}))
        .unwrap(),
    )
    .unwrap();
    let published = fixture.work.join("registry/packages/typed-package");
    fs::create_dir_all(published.join("flows/example")).unwrap();
    for leaf in ["noko-package.json", "flows/example/workflow.json"] {
        fs::copy(fixture.work.join("pkg").join(leaf), published.join(leaf)).unwrap();
    }
    for option in ["--local-path", "--registry-local-path"] {
        fixture.ok(&[
            "package",
            "install",
            "typed-package",
            option,
            "../registry",
            "--overwrite",
        ]);
    }
}

#[test]
fn run_and_init_targets_accept_parent_components() {
    let fixture = Fixture::new();
    fixture.ok(&[
        "package",
        "run",
        "../pkg",
        "--mock-scenario",
        "../scenario.json",
        "--session-store",
        "sessions",
    ]);
    fs::create_dir(fixture.work.join("created")).unwrap();
    fs::write(
        fixture.work.join("created/workflow.json"),
        r#"{"id":"example","nodes":[]}"#,
    )
    .unwrap();
    fixture.ok(&["package", "init", "../created"]);
    assert!(fixture.work.join("created/noko-package.json").is_file());
}

#[test]
fn unresolvable_symlinked_and_in_package_paths_stay_refused() {
    let fixture = Fixture::new();
    fixture.refused(
        &["package", "validate", "../missing/../pkg"],
        "cannot resolve '..' in path",
    );
    // Only the part through the last `..` is resolved on disk.
    std::os::unix::fs::symlink(fixture.work.join("pkg"), fixture.work.join("link")).unwrap();
    let output = fixture.run(&["package", "install", "../link"]);
    assert!(!output.status.success(), "{}", stderr(&output));

    let definition = "must not contain '..'";
    fixture.refused(
        &[
            "package",
            "init",
            "../created",
            "--workflow-definition-dir",
            "../pkg",
        ],
        definition,
    );
    assert!(!fixture.work.join("created").exists());
    fixture.refused(
        &[
            "package",
            "run",
            "../pkg",
            "--workflow-definition-dir",
            "example/../example",
            "--mock-scenario",
            "../scenario.json",
        ],
        definition,
    );
    manifest(&fixture.work.join("pkg"), "flows/../flows");
    let output = fixture.run(&["package", "validate", "../pkg"]);
    assert!(!output.status.success(), "{}", stderr(&output));
}
