use noko_registry::catalog_owner::{CatalogOwnerStore, OwnerError};

#[test]
fn catalog_owner_binding_is_durable_and_immutable() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().canonicalize().unwrap().join("owners");
    let store = CatalogOwnerStore::new(&path);
    assert_eq!(store.owner("origin-a").unwrap(), None);
    let bound = store.bind_owner("origin-a", "alice", "digest-a").unwrap();
    assert_eq!(bound.operation, "bind_owner");
    assert_eq!(
        store.bind_owner("origin-a", "bob", "digest-b").unwrap(),
        bound
    );
    let reopened = CatalogOwnerStore::new(path);
    assert_eq!(reopened.owner("origin-a").unwrap(), Some(bound));
    assert_eq!(reopened.owner("origin-b").unwrap(), None);
}

#[test]
fn catalog_owner_rejects_invalid_input_and_corrupt_store() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().canonicalize().unwrap().join("owners");
    let store = CatalogOwnerStore::new(&path);
    for (origin, owner, digest) in [
        ("", "alice", "digest"),
        ("origin", "", "digest"),
        ("origin", "alice", ""),
    ] {
        assert!(matches!(
            store.bind_owner(origin, owner, digest),
            Err(OwnerError::InvalidData)
        ));
    }
    store.bind_owner("origin", "alice", "digest").unwrap();
    std::fs::write(path.join("owners.json"), b"{broken").unwrap();
    assert!(store.owner("origin").is_err());
    assert!(store.bind_owner("other", "bob", "digest").is_err());
}
