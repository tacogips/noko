#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output},
};

fn run(env: &IsolatedNokoEnv, root: &Path, args: &[&str]) -> Output {
    env.command().current_dir(root).args(args).output().unwrap()
}

fn succeeds(output: &Output) {
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn fixture(root: &Path) {
    std::fs::create_dir(root.join("fixture")).unwrap();
    std::fs::write(
        root.join("fixture/noko-plugin.toml"),
        "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    std::fs::write(root.join("fixture/payload"), "fixture contents").unwrap();
}

#[test]
fn package_paths_match_catalog() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    let paths: BTreeSet<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko package "))
        .map(|(path, _)| path)
        .collect();
    let expected: BTreeSet<_> = [
        "init",
        "pack",
        "validate",
        "install",
        "ci",
        "list",
        "search",
        "status",
        "update",
        "remove",
        "checkout",
        "run",
        "temp-run",
        "publish",
        "registry",
        "registry add",
        "registry list",
        "registry index",
        "sync",
    ]
    .into_iter()
    .map(|p| format!("noko package {p}"))
    .collect();
    assert_eq!(
        paths
            .iter()
            .map(|s| (*s).to_owned())
            .collect::<BTreeSet<_>>(),
        expected
    );
    for path in paths {
        if path == "noko package registry" {
            continue;
        }
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        if !path.ends_with("registry list") && !path.ends_with("package sync") {
            args.push("missing-fixture");
        }
        let result = run(&env, root.path(), &args);
        assert_ne!(
            result.status.code(),
            Some(2),
            "{path}: {}",
            String::from_utf8_lossy(&result.stderr)
        );
        let error = String::from_utf8_lossy(&result.stderr);
        assert!(
            !error.contains("not yet available") && !error.contains("not yet implemented"),
            "{path}: {error}"
        );
    }
    let cross_path = run(
        &env,
        root.path(),
        &["package", "init", "other", "--limit", "1"],
    );
    assert!(
        !cross_path.status.success(),
        "init must reject a search-only option"
    );
    assert!(!root.path().join("other").exists());
}

#[test]
fn package_pack_overwrite() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    let args = ["package", "pack", "fixture", "--destination", "out.nokopkg"];
    succeeds(&run(&env, root.path(), &args));
    let before = std::fs::read(root.path().join("out.nokopkg")).unwrap();
    assert!(!run(&env, root.path(), &args).status.success());
    assert_eq!(
        std::fs::read(root.path().join("out.nokopkg")).unwrap(),
        before
    );
    std::fs::write(root.path().join("fixture/payload"), "changed").unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "pack",
            "fixture",
            "--destination",
            "out.nokopkg",
            "--overwrite",
        ],
    ));
    assert_ne!(
        std::fs::read(root.path().join("out.nokopkg")).unwrap(),
        before
    );
}

#[test]
fn package_init() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("source")).unwrap();
    std::fs::write(
        root.path().join("source/workflow.json"),
        r#"{"id":"sample","nodes":[]}"#,
    )
    .unwrap();
    let result = run(
        &env,
        root.path(),
        &["package", "init", "source", "--package-name", "sample"],
    );
    succeeds(&result);
    let manifest = root.path().join("source/noko-package.json");
    assert!(manifest.is_file());
    let before = std::fs::read(&manifest).unwrap();
    assert!(
        !run(
            &env,
            root.path(),
            &["package", "init", "source", "--package-name", "sample"]
        )
        .status
        .success()
    );
    assert_eq!(std::fs::read(&manifest).unwrap(), before);
    succeeds(&run(&env, root.path(), &["package", "validate", "source"]));
    let result = run(
        &env,
        root.path(),
        &[
            "package",
            "init",
            "source",
            "--package-name",
            "renamed",
            "--overwrite",
            "--output",
            "json",
        ],
    );
    succeeds(&result);
    let output: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(output["name"], "renamed");
    assert_ne!(std::fs::read(&manifest).unwrap(), before);
    succeeds(&run(&env, root.path(), &["package", "validate", "source"]));
}

#[test]
fn package_ci() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    succeeds(&run(&env, root.path(), &["package", "install", "fixture"]));
    std::fs::remove_dir_all(root.path().join(".noko/packages/fixture")).unwrap();
    succeeds(&run(&env, root.path(), &["package", "ci"]));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"fixture contents"
    );
    std::fs::write(root.path().join("fixture/payload"), "tampered").unwrap();
    let mismatch = run(&env, root.path(), &["package", "ci"]);
    assert!(!mismatch.status.success());
    assert!(String::from_utf8_lossy(&mismatch.stderr).contains("mismatch"));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"fixture contents"
    );
}

#[test]
fn package_registry_add() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "registry",
            "add",
            "example",
            "https://github.com/example/registry",
        ],
    ));
    let output = run(&env, root.path(), &["package", "registry", "list"]);
    succeeds(&output);
    assert!(String::from_utf8_lossy(&output.stdout).contains("example"));
    assert!(
        !run(
            &env,
            root.path(),
            &[
                "package",
                "registry",
                "add",
                "example",
                "https://github.com/example/registry"
            ]
        )
        .status
        .success()
    );
    succeeds(&run(
        &env,
        root.path(),
        &["package", "registry", "remove", "example"],
    ));
    let output = run(&env, root.path(), &["package", "registry", "list"]);
    succeeds(&output);
    assert!(!String::from_utf8_lossy(&output.stdout).contains("example"));
}

#[test]
fn package_conditional_sources_and_registry_operands() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    let missing = run(&env, root.path(), &["package", "install"]);
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("missing package source"));
    let conflicting = run(
        &env,
        root.path(),
        &["package", "install", "fixture", "--source", "fixture"],
    );
    assert!(!conflicting.status.success());
    assert!(
        String::from_utf8_lossy(&conflicting.stderr).contains("expected one local package source")
    );
    succeeds(&run(
        &env,
        root.path(),
        &["package", "install", "--source", "fixture"],
    ));

    let missing_id = run(&env, root.path(), &["package", "registry", "add"]);
    assert!(!missing_id.status.success());
    assert!(String::from_utf8_lossy(&missing_id.stderr).contains("expected registry ID"));
    let missing_url = run(&env, root.path(), &["package", "registry", "add", "local"]);
    assert!(!missing_url.status.success());
    assert!(String::from_utf8_lossy(&missing_url.stderr).contains("expected registry URL"));
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "registry",
            "add",
            "--registry",
            "local",
            "--registry-url",
            "https://github.com/example/registry",
            "--check",
        ],
    ));
}

#[test]
fn package_search() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(root.path().join(".noko/workflow-packages")).unwrap();
    std::fs::create_dir(root.path().join("registry")).unwrap();
    std::fs::write(root.path().join(".noko/workflow-packages/registries.json"), r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
    std::fs::write(
        root.path().join("registry/registry-index.json"),
        r#"{"packages":[{"name":"fixture","directory":"packages/fixture","version":"1.0.0","tags":["blue"],"backends":["codex"]}]}"#,
    )
    .unwrap();
    let output = run(
        &env,
        root.path(),
        &[
            "package",
            "search",
            "fixture",
            "--registry",
            "local",
            "--tag",
            "missing",
            "--tag",
            "blue",
            "--backend",
            "missing",
            "--backend",
            "codex",
        ],
    );
    succeeds(&output);
    assert!(String::from_utf8_lossy(&output.stdout).contains("fixture"));
}

#[test]
fn package_update() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    succeeds(&run(&env, root.path(), &["package", "install", "fixture"]));
    std::fs::write(root.path().join("fixture/payload"), "updated").unwrap();
    let plan = run(
        &env,
        root.path(),
        &["package", "update", "fixture", "--dry-run"],
    );
    succeeds(&plan);
    assert!(String::from_utf8_lossy(&plan.stdout).contains("fixture"));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"fixture contents"
    );
    succeeds(&run(&env, root.path(), &["package", "update", "fixture"]));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"updated"
    );
}

#[cfg(unix)]
#[test]
fn package_checkout() {
    let env = IsolatedNokoEnv::new();
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    let git = root.path().join("mock-git");
    std::fs::write(
        &git,
        r##"#!/bin/sh
if [ "$1" = clone ]; then
  for arg do dest=$arg; done
  mkdir -p "$dest"
  printf 'id = "fixture"\nname = "Fixture"\nversion = "1.0.0"\n' > "$dest/noko-plugin.toml"
  printf 'fixture contents' > "$dest/payload"
else
  printf '0123456789abcdef0123456789abcdef01234567\n'
fi
"##,
    )
    .unwrap();
    std::fs::set_permissions(&git, std::fs::Permissions::from_mode(0o755)).unwrap();
    env.set_config_with_extra(&format!(
        "[tools]\ngit_executable = {:?}\n",
        git.to_string_lossy()
    ));
    let output = env
        .command()
        .current_dir(root.path())
        .args(["package", "checkout", "https://github.com/example/fixture"])
        .output()
        .unwrap();
    succeeds(&output);
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"fixture contents"
    );
}

fn workflow_fixture(root: &Path) {
    let package = root.canonicalize().unwrap().join("workflow-package");
    std::fs::create_dir_all(package.join("flows/example")).unwrap();
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    std::fs::copy(
        source.join("workflow.json"),
        package.join("flows/example/workflow.json"),
    )
    .unwrap();
    std::fs::copy(source.join("scenario.json"), root.join("scenario.json")).unwrap();
    let manifest = |digest: &str| {
        serde_json::json!({
            "name": "workflow-fixture", "version": "1.0.0", "workflowDirectory": "flows",
            "workflows": ["example"],
            "integrity": {"algorithm": "sha256", "format": noko_pkg::manifest::INTEGRITY_FORMAT, "digest": digest}
        })
    };
    let path = package.join("noko-package.json");
    std::fs::write(
        &path,
        serde_json::to_vec(&manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap(),
    )
    .unwrap();
    let digest = noko_pkg::integrity::inspect_package(&package)
        .unwrap()
        .digest()
        .to_owned();
    std::fs::write(path, serde_json::to_vec(&manifest(&digest)).unwrap()).unwrap();
}

#[test]
fn package_run() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    workflow_fixture(root.path());
    let output = run(
        &env,
        root.path(),
        &[
            "package",
            "run",
            "workflow-package",
            "--mock-scenario",
            "scenario.json",
        ],
    );
    succeeds(&output);
    assert!(env.database_path().exists());
}

#[test]
fn package_temp_run() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    workflow_fixture(root.path());
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "pack",
            "workflow-package",
            "--destination",
            "fixture.nokopkg",
        ],
    ));
    let output = run(
        &env,
        root.path(),
        &[
            "package",
            "temp-run",
            "fixture.nokopkg",
            "--mock-scenario",
            "scenario.json",
        ],
    );
    succeeds(&output);
    assert!(env.database_path().exists());
    assert!(!root.path().join(".noko/packages/workflow-fixture").exists());
}

#[test]
fn package_publish() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    std::fs::create_dir(root.path().join("registry")).unwrap();
    let output = run(
        &env,
        root.path(),
        &[
            "package",
            "publish",
            "fixture",
            "--dry-run",
            "--registry-local-path",
            "registry",
        ],
    );
    succeeds(&output);
    assert!(!root.path().join("registry/registry-index.json").exists());
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "publish",
            "fixture",
            "--dry-run",
            "--create-pr",
            "--pr-base",
            "main",
            "--registry-local-path",
            "registry",
        ],
    ));
    assert!(
        !run(
            &env,
            root.path(),
            &[
                "package",
                "publish",
                "fixture",
                "--dry-run",
                "--pr-base",
                "main",
                "--registry-local-path",
                "registry"
            ]
        )
        .status
        .success()
    );
}

#[test]
fn package_publish_rejects_mismatched_package_id() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    workflow_fixture(root.path());
    std::fs::create_dir(root.path().join("registry")).unwrap();
    let result = run(
        &env,
        root.path(),
        &[
            "package",
            "publish",
            "workflow-package",
            "--package-id",
            "different",
            "--dry-run",
            "--registry-local-path",
            "registry",
        ],
    );
    assert!(!result.status.success());
    assert!(String::from_utf8_lossy(&result.stderr).contains("match"));
    assert!(!root.path().join("registry/registry-index.json").exists());
}

#[test]
fn package_publish_local_git_registry() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    std::fs::create_dir(root.path().join("registry")).unwrap();
    let output = Command::new("git")
        .env("HOME", env.home_dir())
        .env("XDG_CONFIG_HOME", env.xdg_dir())
        .current_dir(root.path().join("registry"))
        .args(["init", "--quiet"])
        .output()
        .unwrap();
    succeeds(&output);
    for args in [
        ["config", "user.name", "Test"],
        ["config", "user.email", "test@example.invalid"],
    ] {
        succeeds(
            &Command::new("git")
                .env("HOME", env.home_dir())
                .env("XDG_CONFIG_HOME", env.xdg_dir())
                .current_dir(root.path().join("registry"))
                .args(args)
                .output()
                .unwrap(),
        );
    }
    let result = run(
        &env,
        root.path(),
        &[
            "package",
            "publish",
            "fixture",
            "--yes",
            "--branch",
            "publication-test",
            "--registry",
            "local",
            "--registry-local-path",
            "registry",
        ],
    );
    succeeds(&result);
    assert!(
        root.path()
            .join("registry/packages/fixture/workflow/noko-plugin.toml")
            .is_file()
    );
    let index = std::fs::read_to_string(root.path().join("registry/registry-index.json")).unwrap();
    assert!(index.contains("fixture"));
    succeeds(
        &Command::new("git")
            .env("HOME", env.home_dir())
            .env("XDG_CONFIG_HOME", env.xdg_dir())
            .current_dir(root.path().join("registry"))
            .args(["rev-parse", "publication-test"])
            .output()
            .unwrap(),
    );
    let status = Command::new("git")
        .env("HOME", env.home_dir())
        .env("XDG_CONFIG_HOME", env.xdg_dir())
        .current_dir(root.path().join("registry"))
        .args(["status", "--porcelain"])
        .output()
        .unwrap();
    succeeds(&status);
    assert!(status.stdout.is_empty());
}

#[test]
fn package_locked_local_registry_replay() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    std::fs::create_dir_all(root.path().join("registry/packages")).unwrap();
    std::fs::rename(
        root.path().join("fixture"),
        root.path().join("registry/packages/fixture"),
    )
    .unwrap();
    std::fs::write(
        root.path().join("registry/registry-index.json"),
        r#"{"packages":[{"name":"fixture","directory":"packages/fixture","version":"1.0.0"}]}"#,
    )
    .unwrap();
    std::fs::create_dir_all(root.path().join(".noko/workflow-packages")).unwrap();
    std::fs::write(root.path().join(".noko/workflow-packages/registries.json"), r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &["package", "install", "fixture", "--registry", "local"],
    ));
    let lock: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.path().join("noko-lock.json")).unwrap())
            .unwrap();
    assert_eq!(lock["packages"]["fixture"]["source"]["kind"], "Registry");
    assert_eq!(
        lock["packages"]["fixture"]["source"]["reference"],
        "packages/fixture"
    );
    assert_eq!(lock["packages"]["fixture"]["registry"], "local");
    succeeds(&run(
        &env,
        root.path(),
        &["package", "update", "fixture", "--dry-run"],
    ));
    std::fs::write(
        root.path().join("registry/packages/fixture/payload"),
        "updated registry contents",
    )
    .unwrap();
    succeeds(&run(&env, root.path(), &["package", "update", "fixture"]));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"updated registry contents"
    );
    std::fs::remove_dir_all(root.path().join(".noko/packages/fixture")).unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "install",
            "fixture",
            "--locked",
            "--registry",
            "local",
        ],
    ));
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"updated registry contents"
    );
    std::fs::remove_dir_all(root.path().join(".noko/packages/fixture")).unwrap();
    succeeds(&run(&env, root.path(), &["package", "ci", "fixture"]));
    assert!(root.path().join(".noko/packages/fixture/payload").is_file());
}

#[test]
fn package_ci_single_from_multiple_lock_entries() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    succeeds(&run(&env, root.path(), &["package", "install", "fixture"]));
    std::fs::create_dir(root.path().join("other")).unwrap();
    std::fs::write(
        root.path().join("other/noko-plugin.toml"),
        "id = \"other\"\nname = \"Other\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    succeeds(&run(&env, root.path(), &["package", "install", "other"]));
    std::fs::remove_dir_all(root.path().join(".noko/packages/fixture")).unwrap();
    std::fs::remove_dir_all(root.path().join(".noko/packages/other")).unwrap();
    succeeds(&run(&env, root.path(), &["package", "ci", "fixture"]));
    assert!(root.path().join(".noko/packages/fixture/payload").is_file());
    assert!(!root.path().join(".noko/packages/other").exists());
}

#[test]
fn package_locked_install_accepts_directory_and_archive() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    succeeds(&run(&env, root.path(), &["package", "install", "fixture"]));
    std::fs::remove_dir_all(root.path().join(".noko/packages/fixture")).unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &["package", "install", "./fixture", "--locked"],
    ));
    let archive_root = tempfile::tempdir().unwrap();
    fixture(archive_root.path());
    succeeds(&run(
        &env,
        archive_root.path(),
        &[
            "package",
            "pack",
            "fixture",
            "--destination",
            "fixture.nokopkg",
        ],
    ));
    succeeds(&run(
        &env,
        archive_root.path(),
        &["package", "install", "fixture.nokopkg"],
    ));
    std::fs::remove_dir_all(archive_root.path().join(".noko/packages/fixture")).unwrap();
    succeeds(&run(
        &env,
        archive_root.path(),
        &["package", "install", "./fixture.nokopkg", "--locked"],
    ));
}

#[test]
fn package_installed_source_lock_kind() {
    let env = IsolatedNokoEnv::new();
    let temporary = tempfile::tempdir().unwrap();
    let root = temporary.path().canonicalize().unwrap();
    fixture(&root);
    succeeds(&run(&env, &root, &["package", "install", "fixture"]));
    let source =
        noko_pkg::materialize::installed(&root.join(".noko/packages"), &root, "fixture", &root)
            .unwrap();
    assert_eq!(source.source().kind, "Installed");
    assert_eq!(source.source().reference.as_deref(), Some("fixture"));
    let store = noko_pkg::package_store::PackageStore::new(
        noko_pkg::package_store::StoreConfig::with_lockfile_root(root.join(".noko"), root.clone()),
        noko_pkg::skills::SkillScope::Project {
            working_directory: &root,
        },
    );
    store
        .update(
            "fixture",
            &[noko_pkg::package_store::InstallSource {
                materialized: &source,
                expected_digest: source.inspection().digest(),
                branch: None,
            }],
            noko_pkg::package_store::OperationOptions::default(),
            |_| false,
        )
        .unwrap();
    let lock: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("noko-lock.json")).unwrap()).unwrap();
    assert_eq!(lock["packages"]["fixture"]["source"]["kind"], "Installed");
    drop(store);
    drop(source);
    succeeds(&run(&env, &root, &["package", "ci", "fixture"]));
}

#[test]
fn package_publish_uses_configured_registry_local_path() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    fixture(root.path());
    std::fs::create_dir(root.path().join("registry")).unwrap();
    std::fs::create_dir_all(root.path().join(".noko/workflow-packages")).unwrap();
    std::fs::write(root.path().join(".noko/workflow-packages/registries.json"), r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
    succeeds(&run(
        &env,
        root.path(),
        &[
            "package",
            "publish",
            "fixture",
            "--registry",
            "local",
            "--dry-run",
        ],
    ));
}

#[test]
fn package_registry_list_check_validates_configuration() {
    let env = IsolatedNokoEnv::new();
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(root.path().join(".noko/workflow-packages")).unwrap();
    let config = root.path().join(".noko/workflow-packages/registries.json");
    std::fs::write(&config, r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
    let result = run(
        &env,
        root.path(),
        &["package", "registry", "list", "--check"],
    );
    succeeds(&result);
    assert!(String::from_utf8_lossy(&result.stdout).contains("local"));
    std::fs::write(
        &config,
        r#"{"registries":[{"id":"local","url":"invalid"}]}"#,
    )
    .unwrap();
    assert!(
        !run(
            &env,
            root.path(),
            &["package", "registry", "list", "--check"]
        )
        .status
        .success()
    );
}
