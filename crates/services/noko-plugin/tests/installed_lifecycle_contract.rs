#![cfg(unix)]

use std::{
    cell::Cell,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use chrono::{DateTime, Utc};
use noko_plugin::{
    lifecycle::{
        BuildHookFailure, ConfinedBuildRunner, InstallOptions, LifecycleError, PluginAdmission,
        PluginLifecycle,
    },
    manifest::{BuildHook, MANIFEST_FILE, Platform, PluginId},
    registry::{PluginRecord, PluginSource, PluginStore},
};
use semver::Version;

const MANIFEST: &str = r#"
id = "fixture"
name = "Fictional Installed Plugin"
version = "1.0.0"

[[build]]
command = "cargo"
args = ["build", "--offline"]
timeout_seconds = 5

[[actions]]
name = "inspect"
executable = "bin/inspect"
workflow_ids = ["noko/fixture-inspect"]
"#;

fn id() -> PluginId {
    PluginId::parse("fixture").unwrap()
}

fn time() -> DateTime<Utc> {
    "2025-01-02T03:04:05Z".parse().unwrap()
}

struct Fixture {
    _directory: tempfile::TempDir,
    store: PluginStore,
    admission: PluginAdmission,
    base: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let base = directory.path().canonicalize().unwrap();
        let store = PluginStore::create(&base.join("plugins")).unwrap();
        let admission =
            PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None)
                .unwrap();
        Self {
            _directory: directory,
            store,
            admission,
            base,
        }
    }

    fn source(&self, name: &str, executable: Option<&[u8]>) -> PathBuf {
        let source = self.base.join(name);
        fs::create_dir_all(source.join("bin")).unwrap();
        fs::write(source.join(MANIFEST_FILE), MANIFEST).unwrap();
        if let Some(bytes) = executable {
            write_executable(&source.join("bin/inspect"), bytes);
        }
        source
    }

    fn lifecycle(&self) -> PluginLifecycle<'_> {
        PluginLifecycle::new(&self.store, &self.admission)
    }

    fn installed(&self) -> PluginRecord {
        self.store.read().unwrap().get(&id()).unwrap().clone()
    }

    fn require_clean(&self, expected: &[&str]) {
        let mut children = fs::read_dir(self.store.path().join("installed"))
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect::<Vec<_>>();
        children.sort_unstable();
        assert_eq!(children, expected);
        assert!(
            !self
                .store
                .path()
                .join(".installed-transaction.json")
                .exists()
        );
    }
}

fn write_executable(path: &Path, bytes: &[u8]) {
    fs::write(path, bytes).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

struct BuildFixture<'a> {
    store: &'a Path,
    calls: Cell<usize>,
    succeeds: bool,
}

impl ConfinedBuildRunner for BuildFixture<'_> {
    fn run_confined(&self, staging_root: &Path, hook: &BuildHook) -> Result<(), BuildHookFailure> {
        assert!(staging_root.starts_with(self.store.join("installed")));
        assert!(staging_root.join(MANIFEST_FILE).is_file());
        assert_eq!(hook.command.as_str(), "cargo");
        assert_eq!(hook.args, ["build", "--offline"]);
        assert_eq!(hook.timeout_seconds, Some(5));
        self.calls.set(self.calls.get() + 1);
        write_executable(&staging_root.join("bin/inspect"), b"generated fixture");
        if self.succeeds {
            Ok(())
        } else {
            Err(BuildHookFailure)
        }
    }
}

#[test]
fn install_update_uninstall_preserve_data_and_seal_copies() {
    let fixture = Fixture::new();
    let lifecycle = fixture.lifecycle();
    let source = fixture.source("v1", Some(b"local original"));
    let updated = fixture.source("v2", Some(b"local replacement"));

    let first = lifecycle
        .install_local(
            &source,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: None,
            },
        )
        .unwrap();
    assert_eq!(first.source_kind(), PluginSource::Installed);
    assert_eq!(first.source_uri().to_file_path().unwrap(), source);
    let paths = fixture.store.paths(&id());
    assert_eq!(first.root_path(), paths.installed);
    let binary = paths.installed.join("bin/inspect");
    assert_eq!(fs::read(&binary).unwrap(), b"local original");
    assert_eq!(
        fs::metadata(&binary).unwrap().permissions().mode() & 0o7777,
        0o500
    );
    assert_eq!(
        fs::metadata(&paths.installed).unwrap().permissions().mode() & 0o7777,
        0o500
    );
    assert!(lifecycle.admit_enabled(&id()).is_ok());
    fs::write(source.join("bin/inspect"), b"later source change").unwrap();
    assert_eq!(fs::read(&binary).unwrap(), b"local original");
    fs::write(paths.config.join("config"), b"config retained").unwrap();
    fs::write(paths.state.join("state"), b"state retained").unwrap();
    fixture.require_clean(&["fixture"]);

    lifecycle.disable(&id(), time()).unwrap();
    let record = lifecycle
        .update_local(
            &id(),
            &updated,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: None,
            },
        )
        .unwrap();
    assert!(!record.enabled());
    assert_eq!(record.installed_at(), first.installed_at());
    assert!(record.updated_at() > first.updated_at());
    assert_eq!(fs::read(&binary).unwrap(), b"local replacement");
    assert_eq!(record.manifest_digest(), first.manifest_digest());
    fixture.require_clean(&["fixture"]);

    assert_eq!(lifecycle.uninstall(&id()).unwrap(), record);
    assert!(!paths.installed.exists());
    assert!(source.join("bin/inspect").is_file());
    assert!(updated.join("bin/inspect").is_file());
    assert_eq!(
        fs::read(paths.config.join("config")).unwrap(),
        b"config retained"
    );
    assert_eq!(
        fs::read(paths.state.join("state")).unwrap(),
        b"state retained"
    );
    assert_eq!(fixture.store.read().unwrap().records().len(), 0);
    fixture.require_clean(&[]);
}

#[test]
fn build_is_supervised_no_build_skips_and_build_failure_restores_old_snapshot() {
    let fixture = Fixture::new();
    let lifecycle = fixture.lifecycle();
    let source = fixture.source("build-source", None);
    assert!(matches!(
        lifecycle.install_local(&source, time(), InstallOptions::default()),
        Err(LifecycleError::BuildSupervisorRequired)
    ));
    assert!(matches!(
        lifecycle.install_local(
            &source,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: None
            }
        ),
        Err(LifecycleError::Filesystem(_))
    ));
    fixture.require_clean(&[]);

    let success = BuildFixture {
        store: fixture.store.path(),
        calls: Cell::new(0),
        succeeds: true,
    };
    let built = lifecycle
        .install_local(
            &source,
            time(),
            InstallOptions {
                no_build: false,
                build_runner: Some(&success),
            },
        )
        .unwrap();
    assert_eq!(success.calls.get(), 1);
    assert!(!source.join("bin/inspect").exists());
    assert_eq!(
        fs::read(built.root_path().join("bin/inspect")).unwrap(),
        b"generated fixture"
    );
    let old_index = fs::read(fixture.store.path().join("registry.json")).unwrap();

    let replacement = fixture.source("failed-source", Some(b"replacement"));
    let fails = BuildFixture {
        store: fixture.store.path(),
        calls: Cell::new(0),
        succeeds: false,
    };
    assert!(matches!(
        lifecycle.update_local(
            &id(),
            &replacement,
            time(),
            InstallOptions {
                no_build: false,
                build_runner: Some(&fails)
            }
        ),
        Err(LifecycleError::BuildFailed)
    ));
    assert_eq!(fails.calls.get(), 1);
    assert_eq!(
        fs::read(fixture.store.path().join("registry.json")).unwrap(),
        old_index
    );
    assert_eq!(fixture.installed(), built);
    assert_eq!(
        fs::read(built.root_path().join("bin/inspect")).unwrap(),
        b"generated fixture"
    );
    fixture.require_clean(&["fixture"]);

    lifecycle
        .update_local(
            &id(),
            &replacement,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: Some(&fails),
            },
        )
        .unwrap();
    assert_eq!(fails.calls.get(), 1);
    assert_eq!(
        fs::read(built.root_path().join("bin/inspect")).unwrap(),
        b"replacement"
    );
}

#[test]
fn installed_operations_leave_linked_records_and_their_sources_alone() {
    let fixture = Fixture::new();
    let lifecycle = fixture.lifecycle();
    let source = fixture.source("linked", Some(b"linked fixture"));
    let linked = lifecycle.link(&source, time()).unwrap();
    let options = || InstallOptions {
        no_build: true,
        build_runner: None,
    };
    assert!(matches!(
        lifecycle.install_local(&source, time(), options()),
        Err(LifecycleError::AlreadyRegistered)
    ));
    assert!(matches!(
        lifecycle.update_local(&id(), &source, time(), options()),
        Err(LifecycleError::WrongSourceKind)
    ));
    assert!(matches!(
        lifecycle.uninstall(&id()),
        Err(LifecycleError::WrongSourceKind)
    ));
    assert_eq!(fixture.installed(), linked);
    assert_eq!(
        fs::read(source.join("bin/inspect")).unwrap(),
        b"linked fixture"
    );
    fixture.require_clean(&[]);
}

#[test]
fn explicit_uninstall_purge_removes_only_the_installed_plugins_config_and_state() {
    let fixture = Fixture::new();
    let lifecycle = fixture.lifecycle();
    let source = fixture.source("purge-source", Some(b"installed fixture"));
    lifecycle
        .install_local(
            &source,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: None,
            },
        )
        .unwrap();
    let paths = fixture.store.paths(&id());
    fs::write(paths.config.join("config"), b"remove config").unwrap();
    fs::write(paths.state.join("state"), b"remove state").unwrap();
    fs::write(paths.log_file(), b"keep logs").unwrap();
    let independent = fixture.base.join("independent");
    fs::write(&independent, b"keep independent").unwrap();
    std::os::unix::fs::symlink(&independent, paths.config.join("link")).unwrap();

    let neighbor = fixture
        .store
        .prepare_data_dirs(&PluginId::parse("neighbor").unwrap())
        .unwrap();
    fs::write(neighbor.config.join("config"), b"keep neighbor").unwrap();
    lifecycle.uninstall_and_purge(&id()).unwrap();

    assert!(!paths.installed.exists());
    assert!(!paths.config.exists());
    assert!(!paths.state.exists());
    assert_eq!(fs::read(paths.log_file()).unwrap(), b"keep logs");
    assert_eq!(
        fs::read(neighbor.config.join("config")).unwrap(),
        b"keep neighbor"
    );
    assert_eq!(fs::read(independent).unwrap(), b"keep independent");
    assert!(source.join("bin/inspect").is_file());
    fixture.require_clean(&[]);
}
