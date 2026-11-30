use noko_flock::LockRegistry;
use noko_registry::activation::{ActivationRecord, ActivationStore, OriginId};
use noko_registry::reglock::{Held, LockError};

#[test]
fn missing_activation_is_active_without_creating_directory() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap().join("missing");
    let store = ActivationStore::new(&root);
    let origin = OriginId::derive("user", "authored", "local", "name", "id", "/path");
    assert!(store.is_active(&origin).unwrap());
    assert!(!root.exists());
}
#[test]
fn lock_order_and_activation_roundtrip() {
    let temp = tempfile::tempdir().unwrap();
    let registry = LockRegistry::new();
    let root = temp.path().canonicalize().unwrap();
    let store = ActivationStore::new(&root);
    let origin = OriginId::derive("user", "authored", "local", "name", "id", "/path");
    let mut held = Held::new();
    assert!(
        store
            .set(
                &held,
                origin.clone(),
                Some(ActivationRecord {
                    reason: "disabled".into()
                })
            )
            .is_err()
    );
    assert!(store.record(&held, &origin).is_err());
    held.acquire_activation(&registry, &store.lock_path())
        .unwrap();
    assert_eq!(store.record(&held, &origin).unwrap(), None);
    assert!(matches!(
        held.acquire_catalog(&registry, &root.join("catalog.lock")),
        Err(LockError::OrderViolation)
    ));
    held.acquire_origin(&registry, "b", &root.join("b.lock"))
        .unwrap();
    assert!(matches!(
        held.acquire_origin(&registry, "a", &root.join("a.lock")),
        Err(LockError::OrderViolation)
    ));
    store
        .set(
            &held,
            origin.clone(),
            Some(ActivationRecord {
                reason: "disabled".into(),
            }),
        )
        .unwrap();
    assert!(!store.is_active(&origin).unwrap());
    assert_eq!(
        store.record(&held, &origin).unwrap(),
        Some(ActivationRecord {
            reason: "disabled".into()
        })
    );
    store.set(&held, origin.clone(), None).unwrap();
    assert!(store.is_active(&origin).unwrap());
}

#[cfg(unix)]
#[test]
fn symlinked_activation_directory_is_rejected() {
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::create_dir(root.join("real")).unwrap();
    symlink(root.join("real"), root.join("link")).unwrap();
    let store = ActivationStore::new(root.join("link"));
    let origin = OriginId::derive("user", "authored", "local", "name", "id", "/path");
    assert!(matches!(
        store.is_active(&origin),
        Err(noko_registry::activation::ActivationError::Filesystem(
            noko_fsafe::FsafeError::Symlink
        ))
    ));
}

#[cfg(unix)]
#[test]
fn pinned_activation_rejects_state_directory_replacement() {
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let state = base.join("state");
    fs::create_dir(&state).unwrap();
    let pinned = noko_fsafe::Root::open(&state, true, None).unwrap();
    let store = ActivationStore::from_pinned(&state, pinned).unwrap();
    let origin = OriginId::derive("user", "authored", "local", "name", "id", "/path");
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &store.lock_path())
        .unwrap();
    store
        .set(
            &held,
            origin.clone(),
            Some(ActivationRecord {
                reason: "prior".into(),
            }),
        )
        .unwrap();
    fs::rename(&state, base.join("original")).unwrap();
    fs::create_dir(&state).unwrap();
    fs::write(state.join("activation.json"), b"replacement").unwrap();
    assert!(store.record(&held, &origin).is_err());
    assert!(store.set(&held, origin, None).is_err());
    assert_eq!(
        fs::read(state.join("activation.json")).unwrap(),
        b"replacement"
    );
    assert!(
        fs::read_to_string(base.join("original/activation.json"))
            .unwrap()
            .contains("prior")
    );
}
