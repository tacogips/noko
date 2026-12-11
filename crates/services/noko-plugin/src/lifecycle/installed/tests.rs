use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
};

use semver::Version;

use crate::{
    lifecycle::PluginAdmission,
    manifest::{MANIFEST_FILE, Platform},
    registry::{INSTALLED_JOURNAL, PluginStore},
};

use super::*;

const MANIFEST: &str = "id = 'fixture'\nname = 'Fixture'\nversion = '1.0.0'\n[[actions]]\nname = 'run'\nexecutable = 'run'\n";

fn plugin(base: &Path, name: &str, bytes: &[u8]) -> PathBuf {
    let path = base.join(name);
    fs::create_dir(&path).unwrap();
    fs::write(path.join(MANIFEST_FILE), MANIFEST).unwrap();
    fs::write(path.join("run"), bytes).unwrap();
    fs::set_permissions(path.join("run"), fs::Permissions::from_mode(0o700)).unwrap();
    path
}

#[derive(Clone, Copy)]
enum Interruption {
    OldInBackup,
    NewLive,
    MetadataCommitted,
}

fn check_recovery(boundary: Interruption) {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let store = PluginStore::create(&base.join("scope")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let when = "2025-01-02T03:04:05Z".parse().unwrap();
    let old_source = plugin(&base, "old-source", b"previous installed fixture");
    let before = lifecycle
        .install_local(&old_source, when, InstallOptions::default())
        .unwrap();
    let id = before.id().clone();
    let new_source = plugin(&base, "new-source", b"new installed fixture");
    let header = admission.manifest_header(&new_source).unwrap();
    let mut after = before.clone();
    after
        .refresh_installed(
            Url::from_file_path(&new_source).unwrap(),
            header.digest,
            before.updated_at() + TimeDelta::seconds(1),
        )
        .unwrap();

    store
        .update_installed(|scope, snapshot| -> Result<_, LifecycleError> {
            let installed = open_installed(scope)?;
            let live = identity_at(&installed, id.as_str())?;
            let (container, mut operation) =
                start(scope, &installed, &id, Some(before.clone()), live)?;
            let (stage, _, _) = lifecycle.stage(
                &header,
                &container,
                InstallOptions::default(),
                after.root_path(),
                snapshot,
            )?;
            operation.change = Change::Ready {
                after: Some(Box::new(after.clone())),
                stage: Some(stage),
            };
            operation.write(scope)?;
            match boundary {
                Interruption::OldInBackup => {
                    journal::set_tree_mode(&installed.open_dir(id.as_str())?, 0o700)?;
                    installed.rename_exclusive(
                        id.as_str(),
                        &format!("{}/previous", operation.directory),
                    )?;
                    installed.sync_dir(SyncMode::FullBarrier)?;
                }
                Interruption::NewLive | Interruption::MetadataCommitted => {
                    operation.publish(scope, &installed)?
                }
            }
            if matches!(boundary, Interruption::MetadataCommitted) {
                *snapshot.get_mut(&id).unwrap() = after.clone();
            }
            Ok(())
        })
        .unwrap();

    // A stale journal from the simulated crash must not impose a lock deadline.
    // Recovery runs while the unrelated reader waits, before it can observe state.
    if matches!(boundary, Interruption::OldInBackup) {
        use std::{sync::mpsc, thread, time::Duration};
        let path = store.path().to_path_buf();
        let (held_tx, held_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let writer = thread::spawn(move || {
            let store = PluginStore::open(&path).unwrap();
            store
                .update_installed(|scope, snapshot| -> Result<_, LifecycleError> {
                    held_tx.send(()).unwrap();
                    release_rx.recv().unwrap();
                    let installed = open_installed(scope)?;
                    journal::recover(scope, &installed, snapshot, store.path())
                })
                .unwrap();
        });
        held_rx.recv().unwrap();
        let path = store.path().to_path_buf();
        let (tx, rx) = mpsc::channel();
        let reader = thread::spawn(move || {
            tx.send(PluginStore::open(&path).and_then(|store| store.read()))
                .unwrap();
        });
        assert!(matches!(
            rx.recv_timeout(Duration::from_millis(2300)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ));
        release_tx.send(()).unwrap();
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(5))
                .unwrap()
                .unwrap()
                .get(&id),
            Some(&before)
        );
        writer.join().unwrap();
        reader.join().unwrap();
        assert_eq!(
            fs::read(before.root_path().join("run")).unwrap(),
            b"previous installed fixture"
        );
        assert!(!store.path().join(INSTALLED_JOURNAL).exists());
        return;
    }

    let reopened = PluginStore::open(store.path()).unwrap();
    assert!(matches!(
        reopened.read(),
        Err(RegistryError::PendingInstalledTransaction)
    ));
    assert!(matches!(
        reopened.update(|_| Ok(())),
        Err(RegistryError::PendingInstalledTransaction)
    ));

    let unrelated = store
        .path()
        .join("installed/.noko-installed-00000000000000000000000000000000");
    fs::create_dir(&unrelated).unwrap();
    fs::write(unrelated.join("independent"), b"retained fixture").unwrap();

    let recovered = PluginLifecycle::new(&reopened, &admission);
    recovered.recover_installed().unwrap();
    recovered.recover_installed().unwrap();
    let (record, contents): (&PluginRecord, &[u8]) =
        if matches!(boundary, Interruption::MetadataCommitted) {
            (&after, b"new installed fixture")
        } else {
            (&before, b"previous installed fixture")
        };
    assert_eq!(reopened.read().unwrap().get(&id), Some(record));
    assert_eq!(fs::read(record.root_path().join("run")).unwrap(), contents);
    assert_eq!(
        fs::read(unrelated.join("independent")).unwrap(),
        b"retained fixture"
    );
    assert!(!reopened.path().join(INSTALLED_JOURNAL).exists());
    assert_eq!(
        fs::read_dir(reopened.path().join("installed"))
            .unwrap()
            .count(),
        2
    );
}

#[test]
fn recovery_restores_after_old_tree_move() {
    check_recovery(Interruption::OldInBackup);
}

#[test]
fn recovery_restores_after_new_tree_move_and_before_metadata() {
    check_recovery(Interruption::NewLive);
}

#[test]
fn recovery_finishes_after_registry_metadata_commits() {
    check_recovery(Interruption::MetadataCommitted);
}

#[test]
fn recovery_scrubs_unpublished_symlinks_without_touching_targets() {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let store = PluginStore::create(&base.join("scope")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let id = PluginId::parse("fixture").unwrap();
    let unrelated = base.join("independent");
    fs::write(&unrelated, b"retained fixture").unwrap();

    store
        .update_installed(|scope, _| -> Result<_, LifecycleError> {
            let installed = open_installed(scope)?;
            let (container, _) = start(scope, &installed, &id, None, None)?;
            container.root().mkdir_at(STAGE, 0o700)?;
            symlink(
                &unrelated,
                container.path().join(STAGE).join("unpublished-link"),
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
    lifecycle.recover_installed().unwrap();
    assert_eq!(fs::read(&unrelated).unwrap(), b"retained fixture");
    assert!(!store.path().join(INSTALLED_JOURNAL).exists());
    assert_eq!(
        fs::read_dir(store.path().join("installed"))
            .unwrap()
            .count(),
        0
    );
}

#[test]
fn recovery_rolls_back_before_authorizing_recorded_uninstall_purge() {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let store = PluginStore::create(&base.join("scope")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let source = plugin(&base, "old-source", b"installed fixture");
    let before = lifecycle
        .install_local(
            &source,
            "2025-01-02T03:04:05Z".parse().unwrap(),
            InstallOptions::default(),
        )
        .unwrap();
    let id = before.id();
    let paths = store.paths(id);
    fs::write(paths.config.join("config"), b"keep config").unwrap();

    store
        .update_installed(|scope, _| -> Result<_, LifecycleError> {
            let installed = open_installed(scope)?;
            let live = identity_at(&installed, id.as_str())?;
            let (_container, mut operation) =
                start(scope, &installed, id, Some(before.clone()), live)?;
            operation.change = Change::Ready {
                after: None,
                stage: None,
            };
            operation.purge = Some(purge::Purge::capture(scope, id)?);
            operation.write(scope)?;
            operation.publish(scope, &installed)?;
            Ok(())
        })
        .unwrap();

    lifecycle.recover_installed().unwrap();
    assert_eq!(store.read().unwrap().get(id), Some(&before));
    assert_eq!(
        fs::read(paths.config.join("config")).unwrap(),
        b"keep config"
    );
    assert!(paths.installed.join("run").is_file());
}

#[test]
fn reinstall_prepares_data_after_recovering_a_committed_purge() {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let store = PluginStore::create(&base.join("scope")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let when = "2025-01-02T03:04:05Z".parse().unwrap();
    let prior_source = plugin(&base, "prior-source", b"first installed fixture");
    let before = lifecycle
        .install_local(&prior_source, when, InstallOptions::default())
        .unwrap();
    let id = before.id();
    let paths = store.paths(id);
    fs::write(paths.config.join("prior"), b"explicitly purged config").unwrap();
    fs::write(paths.state.join("prior"), b"explicitly purged state").unwrap();
    fs::write(paths.log_file(), b"retained log").unwrap();

    // Reinstall has passed its initial recovery and source admission. The
    // preceding writer commits an uninstall before reinstall takes its lock.
    lifecycle.recover_installed().unwrap();
    let source = plugin(&base, "new-source", b"reinstalled fixture");
    let header = admission.manifest_header(&source).unwrap();
    store
        .update_installed(|scope, snapshot| -> Result<_, LifecycleError> {
            let installed = open_installed(scope)?;
            let live = identity_at(&installed, id.as_str())?;
            let (_container, mut operation) =
                start(scope, &installed, id, Some(before.clone()), live)?;
            operation.change = Change::Ready {
                after: None,
                stage: None,
            };
            operation.purge = Some(purge::Purge::capture(scope, id)?);
            operation.write(scope)?;
            operation.publish(scope, &installed)?;
            assert_eq!(snapshot.remove(id), Some(before.clone()));
            Ok(())
        })
        .unwrap();

    assert!(paths.config.join("prior").is_file());
    assert!(paths.state.join("prior").is_file());
    assert!(matches!(
        store.prepare_data_dirs(id),
        Err(RegistryError::PendingInstalledTransaction)
    ));
    let reinstalled = lifecycle
        .replace_admitted(&header, None, when, InstallOptions::default(), None)
        .unwrap();

    for path in [
        paths.config.as_path(),
        paths.state.as_path(),
        paths.logs.as_path(),
    ] {
        assert!(path.is_dir());
        assert_eq!(
            fs::metadata(path).unwrap().permissions().mode() & 0o7777,
            0o700
        );
    }
    assert!(!paths.config.join("prior").exists());
    assert!(!paths.state.join("prior").exists());
    assert_eq!(fs::read(paths.log_file()).unwrap(), b"retained log");
    assert_eq!(
        fs::read(paths.installed.join("run")).unwrap(),
        b"reinstalled fixture"
    );
    assert_eq!(store.read().unwrap().get(id), Some(&reinstalled));
    assert!(!store.path().join(INSTALLED_JOURNAL).exists());
    lifecycle.uninstall(id).unwrap();
}
