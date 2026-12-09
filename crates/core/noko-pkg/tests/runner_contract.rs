#![cfg(unix)]

use noko_pkg::{
    archive::pack_archive,
    integrity::inspect_package,
    manifest::INTEGRITY_FORMAT,
    runner::{
        PackageSource, RunEnvironment, RunOptions, WorkflowExecutor, WorkflowRunOutcome, run,
        temp_run,
    },
};
use noko_registry::bundle::resolved::ResolvedBundle;
use serde_json::json;
use std::{fs, path::Path};

#[derive(Default)]
struct FakeExecutor {
    calls: usize,
    fail: bool,
    exit: Option<i32>,
}

impl WorkflowExecutor for FakeExecutor {
    fn run_package_workflow(
        &mut self,
        _bundle: &ResolvedBundle,
        _options: &RunOptions,
        _environment: &RunEnvironment,
    ) -> Result<WorkflowRunOutcome, String> {
        self.calls += 1;
        if self.fail {
            Err("fake execution failure".into())
        } else {
            Ok(WorkflowRunOutcome {
                session_id: Some("fixture-session".into()),
                exit_code: self.exit,
            })
        }
    }
}

fn fixture(path: &Path) {
    fs::create_dir_all(path.join("flows/example")).unwrap();
    fs::write(
        path.join("flows/example/workflow.json"),
        br#"{"id":"example","nodes":[]}"#,
    )
    .unwrap();
    let manifest = |digest: &str| {
        json!({
            "name": "fixture", "version": "1.0.0", "workflowDirectory": "flows",
            "workflows": ["example"],
            "integrity": {"algorithm": "sha256", "format": INTEGRITY_FORMAT, "digest": digest}
        })
    };
    fs::write(
        path.join("noko-package.json"),
        serde_json::to_vec(&manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap(),
    )
    .unwrap();
    let digest = inspect_package(path).unwrap().digest().to_owned();
    fs::write(
        path.join("noko-package.json"),
        serde_json::to_vec(&manifest(&digest)).unwrap(),
    )
    .unwrap();
}

fn environment(root: &Path) -> RunEnvironment {
    RunEnvironment {
        working_directory: root.to_path_buf(),
    }
}

#[test]
fn dry_run_and_direct_scope_never_invoke_executor() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    fixture(&package);
    let mut executor = FakeExecutor::default();
    let mut options = RunOptions {
        workflow: None,
        scope: None,
        dry_run: true,
    };
    let result = run(
        PackageSource::Directory(&package),
        &options,
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 0);
    assert_eq!(executor.calls, 0);
    options.scope = Some("direct".into());
    let result = run(
        PackageSource::Directory(&package),
        &options,
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 2);
    assert_eq!(executor.calls, 0);
}

#[test]
fn archive_execution_propagates_exit_and_cleans_up_on_success_and_error() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    fixture(&package);
    let archive = temp.path().join("package.nokopkg");
    pack_archive(&package, &archive).unwrap();
    let options = RunOptions {
        workflow: None,
        scope: None,
        dry_run: false,
    };
    let environment = environment(temp.path());
    let mut executor = FakeExecutor {
        exit: Some(37),
        ..FakeExecutor::default()
    };
    let result = temp_run(
        PackageSource::Archive(&archive),
        &options,
        &environment,
        &mut executor,
    );
    assert_eq!(result.exit_code, 37);
    assert_eq!(result.run_session_id.as_deref(), Some("fixture-session"));
    assert_eq!(executor.calls, 1);
    let staging = temp.path().join(".noko/tmp/nokopkg");
    assert!(fs::read_dir(&staging).unwrap().next().is_none());
    executor.fail = true;
    let result = temp_run(
        PackageSource::Archive(&archive),
        &options,
        &environment,
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert!(result.error.is_some());
    assert!(fs::read_dir(&staging).unwrap().next().is_none());
    fs::write(&archive, b"not an archive").unwrap();
    let result = temp_run(
        PackageSource::Archive(&archive),
        &options,
        &environment,
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert_eq!(executor.calls, 2);
    assert!(fs::read_dir(&staging).unwrap().next().is_none());

    let retired = temp.path().join("package.rielapkg");
    pack_archive(&package, &retired).unwrap();
    let result = temp_run(
        PackageSource::Archive(&retired),
        &options,
        &environment,
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert_eq!(
        result.error.as_deref(),
        Some("unsupported archive extension")
    );
    assert_eq!(executor.calls, 2);
}

#[test]
fn unknown_exit_maps_to_one() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    fixture(&package);
    let mut executor = FakeExecutor::default();
    let result = run(
        PackageSource::Directory(&package),
        &RunOptions::default(),
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert_eq!(result.run_session_id.as_deref(), Some("fixture-session"));
    assert_eq!(executor.calls, 1);
}

struct ReplacementExecutor;
impl WorkflowExecutor for ReplacementExecutor {
    fn run_package_workflow(
        &mut self,
        bundle: &ResolvedBundle,
        _: &RunOptions,
        _: &RunEnvironment,
    ) -> Result<WorkflowRunOutcome, String> {
        let package = bundle
            .configured_workflow_directory
            .parent()
            .unwrap()
            .parent()
            .unwrap();
        let container = package.parent().unwrap();
        fs::rename(package, container.join("original")).unwrap();
        fs::create_dir(package).unwrap();
        fs::write(package.join("unrelated"), b"preserve").unwrap();
        Ok(WorkflowRunOutcome {
            session_id: None,
            exit_code: Some(0),
        })
    }
}

#[test]
fn cleanup_preserves_substituted_package_inode() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    fixture(&package);
    let result = run(
        PackageSource::Directory(&package),
        &RunOptions::default(),
        &environment(temp.path()),
        &mut ReplacementExecutor,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
    let staging = temp.path().join(".noko/tmp/nokopkg");
    let container = fs::read_dir(staging)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    assert_eq!(
        fs::read(container.join("package/unrelated")).unwrap(),
        b"preserve"
    );
}

struct CaptureExecutor {
    expected: String,
    source: std::path::PathBuf,
}
impl WorkflowExecutor for CaptureExecutor {
    fn run_package_workflow(
        &mut self,
        bundle: &ResolvedBundle,
        _: &RunOptions,
        _: &RunEnvironment,
    ) -> Result<WorkflowRunOutcome, String> {
        assert!(
            !bundle
                .configured_workflow_directory
                .starts_with(&self.source)
        );
        let value = bundle.node_payloads.values().next().unwrap();
        assert_eq!(value["promptTemplate"], self.expected);
        Ok(WorkflowRunOutcome {
            session_id: None,
            exit_code: Some(0),
        })
    }
}

fn shared_fixture(package: &Path) {
    fs::create_dir_all(package.join("flows/child")).unwrap();
    fs::create_dir_all(package.join("flows/base")).unwrap();
    fs::write(package.join("flows/child/workflow.json"), br#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"base","nodeId":"bb"}}]}"#).unwrap();
    fs::write(
        package.join("flows/base/workflow.json"),
        br#"{"id":"base","nodeRegistry":[{"id":"bb","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(
        package.join("flows/base/node.json"),
        br#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#,
    )
    .unwrap();
    fs::write(package.join("flows/base/prompt.txt"), "base prompt").unwrap();
    fs::write(package.join("flows/child/prompt.txt"), "wrong prompt").unwrap();
    let manifest = |digest: &str| json!({"name":"fixture","version":"1.0.0","workflowDirectory":"flows","workflows":["child","base"],"integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":digest}});
    fs::write(
        package.join("noko-package.json"),
        serde_json::to_vec(&manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap(),
    )
    .unwrap();
    let digest = inspect_package(package).unwrap().digest().to_owned();
    fs::write(
        package.join("noko-package.json"),
        serde_json::to_vec(&manifest(&digest)).unwrap(),
    )
    .unwrap();
}

#[test]
fn shared_nodes_materialize_from_referenced_origin() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    shared_fixture(&package);
    let mut executor = CaptureExecutor {
        expected: "base prompt".into(),
        source: package.clone(),
    };
    let options = RunOptions {
        workflow: Some("child".into()),
        ..RunOptions::default()
    };
    let result = run(
        PackageSource::Directory(&package),
        &options,
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
}

#[test]
fn installed_capture_is_verified_against_lock() {
    use noko_pkg::installed::InstalledReader;
    use noko_registry::catalog::CatalogScope;
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let packages = temp.path().join("packages");
    let scope = temp.path().join("scope");
    fs::create_dir_all(&scope).unwrap();
    fixture(&packages.join("fixture"));
    fs::write(packages.join(".packages.lock"), b"").unwrap();
    let digest = inspect_package(&packages.join("fixture"))
        .unwrap()
        .digest()
        .to_owned();
    let write_lock = |digest: &str| {
        fs::write(scope.join("noko-lock.json"), serde_json::to_vec(&json!({"lockfileVersion":1,"generatedBy":"noko","packages":{"fixture":{"name":"fixture","version":"1.0.0","kind":"workflow","integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":digest},"source":{"kind":"installed"}}}})).unwrap()).unwrap()
    };
    write_lock(&digest);
    let reader = InstalledReader::new(packages.clone(), scope.clone());
    struct CheckCapture {
        source: std::path::PathBuf,
        called: bool,
    }
    impl WorkflowExecutor for CheckCapture {
        fn run_package_workflow(
            &mut self,
            bundle: &ResolvedBundle,
            _: &RunOptions,
            _: &RunEnvironment,
        ) -> Result<WorkflowRunOutcome, String> {
            assert!(
                !bundle
                    .configured_workflow_directory
                    .starts_with(&self.source)
            );
            self.called = true;
            Ok(WorkflowRunOutcome {
                session_id: None,
                exit_code: Some(0),
            })
        }
    }
    let mut executor = CheckCapture {
        source: packages,
        called: false,
    };
    let result = run(
        PackageSource::Installed {
            name: "fixture",
            reader: &reader,
            scope: CatalogScope::Project,
        },
        &RunOptions::default(),
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
    assert!(executor.called);
    write_lock(&format!("sha256:{}", "a".repeat(64)));
    executor.called = false;
    let result = run(
        PackageSource::Installed {
            name: "fixture",
            reader: &reader,
            scope: CatalogScope::Project,
        },
        &RunOptions::default(),
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert!(!executor.called);
}

fn refresh_integrity(package: &Path) {
    let path = package.join("noko-package.json");
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let digest = inspect_package(package).unwrap().digest().to_owned();
    manifest["integrity"]["digest"] = digest.into();
    fs::write(path, serde_json::to_vec(&manifest).unwrap()).unwrap();
}

#[test]
fn shared_execution_asset_is_bound_to_referenced_origin() {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    shared_fixture(&package);
    fs::write(package.join("flows/base/workflow.json"), br#"{"id":"base","nodes":[{"id":"bb","kind":"command","command":{"executable":"run.sh"}}]}"#).unwrap();
    fs::write(
        package.join("flows/base/run.sh"),
        b"benign referenced asset",
    )
    .unwrap();
    fs::set_permissions(
        package.join("flows/base/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    fs::write(package.join("flows/child/run.sh"), b"wrong asset").unwrap();
    fs::set_permissions(
        package.join("flows/child/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    refresh_integrity(&package);
    struct InspectAsset;
    impl WorkflowExecutor for InspectAsset {
        fn run_package_workflow(
            &mut self,
            bundle: &ResolvedBundle,
            _: &RunOptions,
            _: &RunEnvironment,
        ) -> Result<WorkflowRunOutcome, String> {
            let payload = bundle.node_payloads.values().next().unwrap();
            let executable = Path::new(payload["command"]["executable"].as_str().unwrap());
            assert!(executable.ends_with("flows/base/run.sh"));
            assert_eq!(fs::read(executable).unwrap(), b"benign referenced asset");
            Ok(WorkflowRunOutcome {
                session_id: None,
                exit_code: Some(0),
            })
        }
    }
    let options = RunOptions {
        workflow: Some("child".into()),
        ..RunOptions::default()
    };
    let result = run(
        PackageSource::Directory(&package),
        &options,
        &environment(temp.path()),
        &mut InspectAsset,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
}

#[test]
fn package_workflow_extends_another_export() {
    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    shared_fixture(&package);
    fs::write(
        package.join("flows/child/workflow.json"),
        br#"{"id":"child","extends":"base","nodes":[]}"#,
    )
    .unwrap();
    fs::write(
        package.join("flows/base/workflow.json"),
        br#"{"id":"base","nodes":[]}"#,
    )
    .unwrap();
    refresh_integrity(&package);
    let options = RunOptions {
        workflow: Some("child".into()),
        ..RunOptions::default()
    };
    let mut executor = FakeExecutor {
        exit: Some(0),
        ..FakeExecutor::default()
    };
    let result = run(
        PackageSource::Directory(&package),
        &options,
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
    assert_eq!(executor.calls, 1);
}

#[test]
fn failed_partial_capture_leaves_no_runner_workspace() {
    use std::os::unix::fs::PermissionsExt;

    let temp = tempfile::tempdir_in(fs::canonicalize(std::env::temp_dir()).unwrap()).unwrap();
    let package = temp.path().join("package");
    fixture(&package);
    fs::create_dir(package.join(".git")).unwrap();
    let blocked = package.join(".git/copy-blocked");
    fs::write(&blocked, b"inert capture failure fixture").unwrap();
    fs::set_permissions(&blocked, fs::Permissions::from_mode(0o000)).unwrap();
    // A privileged runner can bypass this mode. The runner unit test also
    // exercises partial-copy cleanup without relying on file permissions.
    if fs::File::open(&blocked).is_ok() {
        return;
    }
    assert!(
        inspect_package(&package)
            .unwrap()
            .declared_checksum_matches()
            == Some(true)
    );
    let mut executor = FakeExecutor {
        exit: Some(0),
        ..FakeExecutor::default()
    };
    let result = run(
        PackageSource::Directory(&package),
        &RunOptions::default(),
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 1);
    assert!(
        result
            .error
            .as_deref()
            .is_some_and(|error| error.contains("copy-blocked")),
        "{:?}",
        result.error
    );
    assert_eq!(executor.calls, 0);

    let staging = temp.path().join(".noko/tmp/nokopkg");
    assert!(fs::read_dir(&staging).unwrap().next().is_none());
    fs::set_permissions(&blocked, fs::Permissions::from_mode(0o600)).unwrap();
    let result = run(
        PackageSource::Directory(&package),
        &RunOptions::default(),
        &environment(temp.path()),
        &mut executor,
    );
    assert_eq!(result.exit_code, 0, "{:?}", result.error);
    assert_eq!(executor.calls, 1);
    assert!(fs::read_dir(staging).unwrap().next().is_none());
}
