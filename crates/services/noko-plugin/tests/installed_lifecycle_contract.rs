#![cfg(unix)]

use std::{
    cell::Cell,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

use chrono::{DateTime, Utc};
use noko_plugin::{
    lifecycle::{
        BuildHookFailure, ConfinedBuildRunner, InstallOptions, LifecycleError, PluginAdmission,
        PluginLifecycle, StagedPluginBuild,
    },
    manifest::{BuildHook, MANIFEST_FILE, Platform, PluginId},
    registry::{PluginRecord, PluginSource, PluginStore, RegistryError},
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
            Err(BuildHookFailure::Failed)
        }
    }
}

struct SnapshotRunner {
    observed: Cell<bool>,
}

impl ConfinedBuildRunner for SnapshotRunner {
    fn run_confined(&self, _root: &Path, _hook: &BuildHook) -> Result<(), BuildHookFailure> {
        panic!("expected staged capability")
    }

    fn run_staged(&self, stage: StagedPluginBuild<'_>) -> Result<(), BuildHookFailure> {
        self.observed
            .set(stage.registry_snapshot().get(&id()).is_some());
        Err(BuildHookFailure::Failed)
    }
}

#[test]
fn installed_build_registry_reentry_uses_snapshot_without_waiting() {
    let fixture = Fixture::new();
    let source = fixture.source("v1", Some(b"existing executable"));
    let lifecycle = fixture.lifecycle();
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
    let replacement = fixture.source("v2", Some(b"replacement executable"));
    let runner = SnapshotRunner {
        observed: Cell::new(false),
    };
    let started = Instant::now();
    let result = lifecycle.update_local(
        &id(),
        &replacement,
        time(),
        InstallOptions {
            no_build: false,
            build_runner: Some(&runner),
        },
    );
    assert!(matches!(result, Err(LifecycleError::BuildFailed)));
    assert!(runner.observed.get());
    assert!(started.elapsed() < Duration::from_secs(5));
    assert_eq!(
        fs::read(fixture.installed().root_path().join("bin/inspect")).unwrap(),
        b"existing executable"
    );
    fixture.require_clean(&["fixture"]);
}

struct LongBuildRunner {
    store_path: PathBuf,
    succeeds: bool,
    reader: Mutex<Option<thread::JoinHandle<()>>>,
    receiver: Mutex<
        Option<mpsc::Receiver<Result<noko_plugin::registry::RegistrySnapshot, RegistryError>>>,
    >,
}

impl ConfinedBuildRunner for LongBuildRunner {
    fn run_confined(&self, root: &Path, _: &BuildHook) -> Result<(), BuildHookFailure> {
        let path = self.store_path.clone();
        let (tx, rx) = mpsc::channel();
        *self.reader.lock().unwrap() = Some(thread::spawn(move || {
            tx.send(PluginStore::open(&path).and_then(|store| store.read()))
                .unwrap();
        }));
        assert!(matches!(
            rx.recv_timeout(Duration::from_millis(2300)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ));
        *self.receiver.lock().unwrap() = Some(rx);
        write_executable(&root.join("bin/inspect"), b"built executable");
        if self.succeeds {
            Ok(())
        } else {
            Err(BuildHookFailure::Failed)
        }
    }
}

#[test]
fn unrelated_reader_waits_for_installed_build_and_reads_committed_state() {
    let fixture = Fixture::new();
    let source = fixture.source("v1", Some(b"old executable"));
    let lifecycle = fixture.lifecycle();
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
    let replacement = fixture.source("v2", Some(b"replacement executable"));
    let runner = LongBuildRunner {
        store_path: fixture.store.path().to_path_buf(),
        succeeds: true,
        reader: Mutex::new(None),
        receiver: Mutex::new(None),
    };
    let record = lifecycle
        .update_local(
            &id(),
            &replacement,
            time(),
            InstallOptions {
                no_build: false,
                build_runner: Some(&runner),
            },
        )
        .unwrap();
    let snapshot = runner
        .receiver
        .into_inner()
        .unwrap()
        .unwrap()
        .recv_timeout(Duration::from_secs(5))
        .unwrap()
        .unwrap();
    assert_eq!(snapshot.get(&id()), Some(&record));
    runner.reader.into_inner().unwrap().unwrap().join().unwrap();
    assert_eq!(
        fs::read(record.root_path().join("bin/inspect")).unwrap(),
        b"built executable"
    );
    fixture.require_clean(&["fixture"]);
}

#[test]
fn unrelated_reader_waits_for_failed_build_and_reads_original_state() {
    let fixture = Fixture::new();
    let source = fixture.source("v1", Some(b"old executable"));
    let lifecycle = fixture.lifecycle();
    let before = lifecycle
        .install_local(
            &source,
            time(),
            InstallOptions {
                no_build: true,
                build_runner: None,
            },
        )
        .unwrap();
    let replacement = fixture.source("v2", Some(b"replacement executable"));
    let runner = LongBuildRunner {
        store_path: fixture.store.path().to_path_buf(),
        succeeds: false,
        reader: Mutex::new(None),
        receiver: Mutex::new(None),
    };
    let result = lifecycle.update_local(
        &id(),
        &replacement,
        time(),
        InstallOptions {
            no_build: false,
            build_runner: Some(&runner),
        },
    );
    assert!(matches!(result, Err(LifecycleError::BuildFailed)));
    let snapshot = runner
        .receiver
        .into_inner()
        .unwrap()
        .unwrap()
        .recv_timeout(Duration::from_secs(5))
        .unwrap()
        .unwrap();
    assert_eq!(snapshot.get(&id()), Some(&before));
    runner.reader.into_inner().unwrap().unwrap().join().unwrap();
    assert_eq!(
        fs::read(before.root_path().join("bin/inspect")).unwrap(),
        b"old executable"
    );
    fixture.require_clean(&["fixture"]);
}

struct TimeoutRunner;
impl ConfinedBuildRunner for TimeoutRunner {
    fn run_confined(&self, _: &Path, _: &BuildHook) -> Result<(), BuildHookFailure> {
        Err(BuildHookFailure::Registry(RegistryError::LockTimeout))
    }
}

#[test]
fn installed_build_preserves_registry_timeout() {
    let fixture = Fixture::new();
    let source = fixture.source("v1", Some(b"existing executable"));
    let result = fixture.lifecycle().install_local(
        &source,
        time(),
        InstallOptions {
            no_build: false,
            build_runner: Some(&TimeoutRunner),
        },
    );
    assert!(matches!(
        result,
        Err(LifecycleError::Registry(RegistryError::LockTimeout))
    ));
    assert!(fixture.store.read().unwrap().get(&id()).is_none());
    fixture.require_clean(&[]);
}

#[test]
fn ordinary_registry_reader_waits_for_long_exclusive_update() {
    let fixture = Fixture::new();
    let path = fixture.store.path().to_path_buf();
    let (held_tx, held_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let writer = thread::spawn(move || {
        let store = PluginStore::open(&path).unwrap();
        store
            .update(|_| {
                held_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(())
            })
            .unwrap();
    });
    held_rx.recv().unwrap();
    let path = fixture.store.path().to_path_buf();
    let (reader_tx, reader_rx) = mpsc::channel();
    let reader = thread::spawn(move || {
        reader_tx
            .send(PluginStore::open(&path).and_then(|store| store.read()))
            .unwrap();
    });
    assert!(matches!(
        reader_rx.recv_timeout(Duration::from_millis(2300)),
        Err(mpsc::RecvTimeoutError::Timeout)
    ));
    release_tx.send(()).unwrap();
    assert!(
        reader_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap()
            .is_ok()
    );
    writer.join().unwrap();
    reader.join().unwrap();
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
