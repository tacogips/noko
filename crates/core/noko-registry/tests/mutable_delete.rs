#![cfg(unix)]
use noko_flock::LockRegistry;
use noko_registry::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    mutable::{MutableDeletePhase, MutableError, MutableRegistry},
    reglock::Held,
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn mutable_delete_recovers_public_interruption_boundaries() {
    for phase in [
        MutableDeletePhase::Prepared,
        MutableDeletePhase::MovingOriginal,
        MutableDeletePhase::OriginalBackedUp,
        MutableDeletePhase::ReplacementPublished,
        MutableDeletePhase::ActivationRemoval,
        MutableDeletePhase::ActivationRemoved,
    ] {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let state = registry.join(".registry-state");
        let workflow = registry.join("sample");
        let history_home = base.join("history-home");
        let activation_root = base.join("workflow-state");
        for dir in [
            &state,
            &state.join("locks"),
            &state.join("transactions"),
            &workflow,
            &history_home,
            &activation_root,
        ] {
            fs::create_dir_all(dir).unwrap();
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(
            workflow.join("workflow.json"),
            r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let store =
            MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home);
        let original = store.open("sample", &|_| true).unwrap();
        let origin = OriginId(original.origin_id);
        let activation = ActivationStore::new(&activation_root);
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        let prior = Some(ActivationRecord {
            reason: "paused".into(),
        });
        activation
            .set(&held, origin.clone(), prior.clone())
            .unwrap();
        drop(held);
        assert!(
            store
                .delete_with_hook("sample", &|current| if current == phase {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                })
                .is_err()
        );
        let reopened = store.open("sample", &|_| true);
        let committed = phase == MutableDeletePhase::ActivationRemoved;
        assert_eq!(workflow.exists(), !committed, "{phase:?}");
        assert_eq!(reopened.is_ok(), !committed, "{phase:?}");
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        assert_eq!(
            activation.record(&held, &origin).unwrap(),
            if committed { None } else { prior },
            "{phase:?}"
        );
        assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 0);
        assert_eq!(fs::read_dir(state.join("backups")).unwrap().count(), 0);
    }
}

#[test]
fn mutable_delete_mismatched_backup_fails_closed_on_public_reopen() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let workflow = registry.join("sample");
    let history_home = base.join("history-home");
    for dir in [
        &state,
        &state.join("locks"),
        &state.join("transactions"),
        &workflow,
        &history_home,
    ] {
        fs::create_dir_all(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    let store = MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home);
    assert!(
        store
            .delete_with_hook(
                "sample",
                &|phase| if phase == MutableDeletePhase::OriginalBackedUp {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            )
            .is_err()
    );
    let backup = fs::read_dir(state.join("backups"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    fs::write(backup.join("unexpected"), b"mismatch").unwrap();
    let journal = fs::read_dir(state.join("transactions"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let before = fs::read(&journal).unwrap();
    assert!(matches!(
        store.open("sample", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(&journal).unwrap(), before);
    assert_eq!(fs::read(backup.join("unexpected")).unwrap(), b"mismatch");
    assert!(!workflow.exists());
}

#[test]
fn mutable_delete_rejects_interference_before_commit() {
    for tamper_stage in [true, false] {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let state = registry.join(".registry-state");
        let workflow = registry.join("sample");
        let history_home = base.join("history-home");
        let activation_root = base.join("workflow-state");
        for dir in [
            &state,
            &state.join("locks"),
            &state.join("transactions"),
            &workflow,
            &history_home,
            &activation_root,
        ] {
            fs::create_dir_all(dir).unwrap();
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(
            workflow.join("workflow.json"),
            r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let store =
            MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home);
        let origin = OriginId(store.open("sample", &|_| true).unwrap().origin_id);
        let activation = ActivationStore::new(&activation_root);
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        let prior = Some(ActivationRecord {
            reason: "paused".into(),
        });
        activation
            .set(&held, origin.clone(), prior.clone())
            .unwrap();
        drop(held);
        let result = store.delete_with_hook("sample", &|phase| {
            if tamper_stage && phase == MutableDeletePhase::Prepared {
                let journal = fs::read_dir(state.join("transactions"))
                    .unwrap()
                    .next()
                    .unwrap()
                    .unwrap()
                    .path();
                let id = journal.file_stem().unwrap();
                fs::create_dir(state.join("staging").join(id)).unwrap();
            } else if !tamper_stage && phase == MutableDeletePhase::ReplacementPublished {
                let backup = fs::read_dir(state.join("backups"))
                    .unwrap()
                    .next()
                    .unwrap()
                    .unwrap()
                    .path();
                fs::write(backup.join("unexpected"), b"tampered").unwrap();
            }
            Ok(())
        });
        assert!(matches!(result, Err(MutableError::RecoveryRequired)));
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        assert_eq!(activation.record(&held, &origin).unwrap(), prior);
        assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 1);
        assert_eq!(workflow.exists(), tamper_stage);
    }
}

#[test]
fn mutable_delete_rejects_different_history_home_on_reopen() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    let state = registry.join(".registry-state");
    let workflow = registry.join("sample");
    let history = base.join("history");
    let other_history = base.join("other-history");
    for dir in [
        &state,
        &state.join("locks"),
        &state.join("transactions"),
        &workflow,
        &history,
        &other_history,
    ] {
        fs::create_dir_all(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    let store = MutableRegistry::with_history_home(registry.clone(), base.clone(), history);
    assert!(
        store
            .delete_with_hook(
                "sample",
                &|phase| if phase == MutableDeletePhase::OriginalBackedUp {
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            )
            .is_err()
    );
    let other = MutableRegistry::with_history_home(registry, base, other_history);
    assert!(matches!(
        other.open("sample", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    let selected = temp.path().join("history/.noko/workflow-history/sample");
    let displaced = temp.path().join("history/.noko/workflow-history/displaced");
    fs::rename(&selected, displaced).unwrap();
    fs::create_dir(&selected).unwrap();
    fs::set_permissions(&selected, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(matches!(
        store.open("sample", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert!(!workflow.exists());
    assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 1);
    assert_eq!(fs::read_dir(state.join("backups")).unwrap().count(), 1);
}
