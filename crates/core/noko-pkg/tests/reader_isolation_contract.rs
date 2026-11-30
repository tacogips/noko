#![cfg(unix)]

use std::{
    fs::{self, File},
    os::unix::fs::{MetadataExt, PermissionsExt, symlink},
    path::{Path, PathBuf},
    sync::{
        Arc,
        mpsc::{self, RecvTimeoutError},
    },
    thread,
    time::Duration,
};

use noko_flock::{LockFile as AdvisoryLock, LockMode};
use noko_fsafe::Root;
use noko_pkg::{
    installed::InstalledReader,
    integrity::{inspect_package, inspect_pinned_package},
    lockfile::LockFile,
    manifest::INTEGRITY_FORMAT,
    materialize::{self, Materialized},
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
    pluginverify::{
        ExpectedPluginDependency, PluginExecutable, PluginStore, with_verified_plugin_dependency,
    },
    skills::SkillScope,
};
use noko_registry::{
    catalog::{Catalog, CatalogScope, PackageReader, PluginScope, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use serde_json::json;

const PACKAGE: &str = "fixture";
const STORE_LOCK: &str = ".packages.lock";
const LOCKFILE: &str = "noko-lock.json";
const HANDOFF_TIMEOUT: Duration = Duration::from_secs(30);
const UPDATE_WATCHDOG: Duration = Duration::from_secs(120);

#[derive(Clone, Copy)]
enum Reader {
    Status,
    Workflow,
    Plugin,
}

struct Revision {
    version: &'static str,
    payload_path: &'static str,
    payload: &'static [u8],
    materialized: Materialized,
}

impl Revision {
    fn new(base: &Path, reader: Reader, version: &'static str, second: bool) -> Self {
        let source = base.join(version);
        fs::create_dir(&source).unwrap();
        let (payload_path, payload): (&str, &[u8]) = match reader {
            Reader::Plugin => {
                fs::create_dir(source.join("bin")).unwrap();
                fs::write(
                    source.join("noko-plugin.toml"),
                    format!(
                        "id = \"fixture\"\nname = \"Fixture\"\nversion = \"{version}\"\n\
                         [[actions]]\nname = \"run\"\nexecutable = \"bin/run\"\n\
                         workflow_ids = [\"noko/example\"]\nhost_scopes = [\"read\"]\n"
                    ),
                )
                .unwrap();
                let executable = if second {
                    b"#!/bin/sh\nexit 1\n"
                } else {
                    b"#!/bin/sh\nexit 0\n"
                };
                fs::write(source.join("bin/run"), executable).unwrap();
                fs::set_permissions(source.join("bin/run"), fs::Permissions::from_mode(0o755))
                    .unwrap();
                ("bin/run", executable)
            }
            Reader::Status | Reader::Workflow => {
                fs::create_dir_all(source.join("flows/example")).unwrap();
                let path = "flows/example/workflow.json";
                let workflow: &[u8] = if second {
                    b"{\"id\":\"example\", \"nodes\":[]}\n"
                } else {
                    br#"{"id":"example","nodes":[]}"#
                };
                fs::write(source.join(path), workflow).unwrap();
                let write_manifest = |digest: &str| {
                    fs::write(
                        source.join("noko-package.json"),
                        serde_json::to_vec(&json!({
                            "name": PACKAGE,
                            "version": version,
                            "workflowDirectory": "flows",
                            "workflows": ["example"],
                            "integrity": {
                                "algorithm": "sha256", "format": INTEGRITY_FORMAT, "digest": digest
                            }
                        }))
                        .unwrap(),
                    )
                    .unwrap();
                };
                write_manifest(&format!("sha256:{}", "0".repeat(64)));
                write_manifest(inspect_package(&source).unwrap().digest());
                (path, workflow)
            }
        };
        Self {
            version,
            payload_path,
            payload,
            materialized: materialize::source(&source, base, None).unwrap(),
        }
    }

    fn digest(&self) -> &str {
        self.materialized.inspection().digest()
    }

    fn source(&self) -> InstallSource<'_> {
        InstallSource {
            materialized: &self.materialized,
            expected_digest: self.digest(),
            branch: None,
        }
    }

    fn assert_lock_entry(&self, lock: &LockFile) {
        let entry = &lock.packages[PACKAGE];
        assert_eq!(entry.version.as_deref(), Some(self.version));
        assert_eq!(entry.trusted_digest().unwrap(), self.digest());
    }

    fn assert_tree(&self, root: &Root) {
        assert_eq!(
            root.read_file(self.payload_path, 4096).unwrap(),
            self.payload
        );
        assert_eq!(
            inspect_pinned_package(root).unwrap().digest(),
            self.digest()
        );
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    project: PathBuf,
    packages: PathBuf,
    first: Revision,
    second: Revision,
}

impl Fixture {
    fn new(reader: Reader) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        fs::create_dir(&project).unwrap();
        let first = Revision::new(&base, reader, "1.0.0", false);
        let second = Revision::new(&base, reader, "2.0.0", true);
        assert_ne!(first.digest(), second.digest());
        let fixture = Self {
            _temp: temp,
            packages: project.join(".noko/packages"),
            project,
            first,
            second,
        };
        let installed = fixture
            .store()
            .install(
                &[fixture.first.source()],
                OperationOptions::default(),
                |_| false,
            )
            .unwrap();
        fixture.first.assert_lock_entry(&installed.lock);
        fs::set_permissions(fixture.lock_path(), fs::Permissions::from_mode(0o400)).unwrap();
        fixture
    }

    fn lock_path(&self) -> PathBuf {
        self.packages.join(STORE_LOCK)
    }

    fn lock_bytes(&self) -> Vec<u8> {
        fs::read(self.project.join(LOCKFILE)).unwrap()
    }

    fn store(&self) -> PackageStore<'_> {
        PackageStore::new(
            StoreConfig::with_lockfile_root(self.project.join(".noko"), self.project.clone()),
            SkillScope::Project {
                working_directory: &self.project,
            },
        )
    }

    fn read(&self, reader: Reader, revision: &Revision, after_journal_check: impl FnOnce()) {
        match reader {
            Reader::Status => {
                self.store()
                    .read(false, |_, lock_root, guard, snapshot| {
                        assert!(guard.require_exclusive().is_err());
                        assert_eq!(snapshot.selected_name, Some(LOCKFILE));
                        after_journal_check();
                        let lock_bytes = lock_root.read_file(LOCKFILE, 4096).unwrap();
                        assert_eq!(
                            snapshot.selected_bytes.as_deref(),
                            Some(lock_bytes.as_slice())
                        );
                        revision.assert_lock_entry(&snapshot.decoded_or_default()?);
                        revision.assert_tree(&guard.root().open_dir(PACKAGE).unwrap());
                        Ok(())
                    })
                    .unwrap();
            }
            Reader::Workflow => {
                let installed = InstalledReader::new(self.packages.clone(), self.project.clone());
                let package = installed.inspect(PACKAGE, CatalogScope::Project).unwrap();
                let home = self.project.join("home");
                let registry =
                    MutableRegistry::new(home.join("temporary-workflows"), home.join("tmp"));
                let catalog = Catalog::new(self.project.clone(), home, registry)
                    .with_packages(vec![package.clone()])
                    .with_package_reader(Arc::new(installed.clone()));
                let entry = catalog
                    .resolve(&WorkflowQuery {
                        scope: WorkflowScope::Auto,
                        name: PACKAGE.into(),
                        origin_id: None,
                        include_deactivated: false,
                    })
                    .unwrap();
                assert_eq!(entry.workflow_id, "example");
                let mut pause = Some(after_journal_check);
                installed
                    .with_verified_installation(&package, &entry.workflow_id, &mut |root| {
                        pause.take().expect("one verified workflow callback")();
                        revision.assert_tree(root);
                        revision.assert_lock_entry(&LockFile::decode(&self.lock_bytes()).unwrap());
                        Ok(())
                    })
                    .unwrap();
                assert!(pause.is_none());
            }
            Reader::Plugin => {
                let installed = InstalledReader::new(self.packages.clone(), self.project.clone());
                let stores = [PluginStore {
                    scope: PluginScope::Project,
                    reader: &installed,
                }];
                let expected = ExpectedPluginDependency {
                    package_name: PACKAGE,
                    package_version: revision.version,
                    registry_id: None,
                    plugin_id: PACKAGE,
                    plugin_version: revision.version,
                    workflow_id: "noko/example",
                    action_name: "run",
                    pinned_executable: Path::new(revision.payload_path),
                    manifest_digest: None,
                };
                with_verified_plugin_dependency(&stores, &expected, |root, verified| {
                    after_journal_check();
                    assert_eq!(verified.package_digest, revision.digest());
                    assert_eq!(
                        verified.executable,
                        PluginExecutable::PackageRelative(revision.payload_path.into())
                    );
                    revision.assert_tree(root);
                    revision.assert_lock_entry(&LockFile::decode(&self.lock_bytes()).unwrap());
                    Ok(())
                })
                .unwrap();
            }
        }
    }
}

fn assert_reader_isolation(reader: Reader) {
    let fixture = Arc::new(Fixture::new(reader));
    let old_bytes = fixture.lock_bytes();
    let lock = fixture.lock_path().metadata().unwrap();
    let (entered_tx, entered_rx) = mpsc::channel();
    let (attempted_tx, attempted_rx) = mpsc::channel();
    let (finished_tx, finished_rx) = mpsc::channel();
    let updater_fixture = Arc::clone(&fixture);
    let updater = thread::spawn(move || {
        match entered_rx.recv_timeout(HANDOFF_TIMEOUT) {
            Ok(()) => {}
            Err(RecvTimeoutError::Disconnected) => return,
            Err(error) => panic!("waiting for the reader callback: {error}"),
        }
        let descriptor = File::open(updater_fixture.lock_path()).unwrap();
        let opened = descriptor.metadata().unwrap();
        assert_eq!((opened.dev(), opened.ino()), (lock.dev(), lock.ino()));
        // The kernel probe confirms contention on the persistent inode
        // before the public updater makes its blocking request.
        let probe = AdvisoryLock::from_file(descriptor);
        let acquired = probe.try_lock(LockMode::Exclusive).unwrap();
        drop(probe);
        attempted_tx.send(acquired).unwrap();
        let result = updater_fixture
            .store()
            .update(
                PACKAGE,
                &[updater_fixture.second.source()],
                OperationOptions::default(),
                |_| false,
            )
            .unwrap();
        updater_fixture.second.assert_lock_entry(&result.lock);
        finished_tx.send(()).unwrap();
    });

    fixture.read(reader, &fixture.first, || {
        entered_tx.send(()).unwrap();
        drop(entered_tx);
        assert!(!attempted_rx.recv_timeout(HANDOFF_TIMEOUT).unwrap());
        assert_eq!(
            finished_rx.recv_timeout(Duration::from_millis(100)),
            Err(RecvTimeoutError::Timeout),
            "the public updater returned while the v1 reader held its lock"
        );
        assert_eq!(fixture.lock_bytes(), old_bytes);
        assert!(!fixture.packages.join(".pkg-txn.json").exists());
    });
    // Once the reader releases the lock, a real update still has to stage
    // and sync files. Keep a separate watchdog for that work.
    let completion = finished_rx.recv_timeout(UPDATE_WATCHDOG);
    assert_ne!(
        completion,
        Err(RecvTimeoutError::Timeout),
        "v2 update did not complete after the v1 reader released its lock"
    );
    updater.join().expect("v2 updater panicked");
    completion.expect("v2 updater did not report completion");
    fixture.read(reader, &fixture.second, || {});
    assert_ne!(fixture.lock_bytes(), old_bytes);
}

#[test]
fn public_status_isolates_reader_from_v2_update() {
    assert_reader_isolation(Reader::Status);
}

#[test]
fn installed_workflow_resolution_isolates_reader_from_v2_update() {
    assert_reader_isolation(Reader::Workflow);
}

#[test]
fn installed_plugin_resolution_isolates_reader_from_v2_update() {
    assert_reader_isolation(Reader::Plugin);
}

#[test]
fn public_read_only_status_preserves_readable_missing_and_unopenable_locks() {
    let fixture = Fixture::new(Reader::Status);
    let root = Root::open(&fixture.project, true, None).unwrap();
    let lock = fixture.lock_path();
    let saved = fixture.project.join("saved-lock");
    let lockfile = fixture.lock_bytes();
    let package = root.open_dir(".noko/packages/fixture").unwrap();

    assert_eq!(lock.metadata().unwrap().permissions().mode() & 0o777, 0o400);
    let before = root.inventory().unwrap();
    fixture.read(Reader::Status, &fixture.first, || {});
    assert_eq!(root.inventory().unwrap(), before);

    fs::rename(&lock, &saved).unwrap();
    let before = root.inventory().unwrap();
    assert!(
        fixture
            .store()
            .read::<()>(false, |_, _, _, _| unreachable!())
            .is_err()
    );
    assert!(!lock.exists());
    assert_eq!(root.inventory().unwrap(), before);

    symlink(&saved, &lock).unwrap();
    // A no-follow lock open fails even if the test process can bypass mode bits.
    assert!(
        fixture
            .store()
            .read::<()>(false, |_, _, _, _| unreachable!())
            .is_err()
    );
    assert_eq!(fs::read_link(&lock).unwrap(), saved);
    fs::remove_file(&lock).unwrap();
    assert_eq!(root.inventory().unwrap(), before);
    assert_eq!(fixture.lock_bytes(), lockfile);
    fixture.first.assert_tree(&package);
}
