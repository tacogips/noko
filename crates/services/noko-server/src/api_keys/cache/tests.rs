use std::{
    fs::{self, Permissions},
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    sync::Arc,
};

use chrono::{DateTime, Utc};
use noko_graphql::Scope;

use crate::api_keys::{
    ApiKeyError, ApiKeyIssue, ApiKeyStore, FILE, IssuedApiKey, KeyPurpose, LOCK,
};

fn now() -> DateTime<Utc> {
    "2026-05-18T03:04:05Z".parse().unwrap()
}

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    store: ApiKeyStore,
    issued: IssuedApiKey,
}

impl Fixture {
    /// A store with one issued client key and a warm cache.
    fn warm() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let store = ApiKeyStore::new(&home).unwrap();
        let issued = issue(&store);
        let fixture = Self {
            _temp: temp,
            home,
            store,
            issued,
        };
        assert!(fixture.verify().unwrap().is_some());
        assert!(fixture.is_cached());
        fixture
    }

    fn file(&self) -> PathBuf {
        self.store.current.join(FILE)
    }

    fn verify(&self) -> Result<Option<String>, ApiKeyError> {
        Ok(self
            .store
            .verify(&self.issued.token, KeyPurpose::Client, None, now())?
            .map(|record| record.id))
    }

    fn is_cached(&self) -> bool {
        let first = self.store.read_state().unwrap();
        let second = self.store.read_state().unwrap();
        Arc::ptr_eq(&first, &second)
    }
}

fn issue(store: &ApiKeyStore) -> IssuedApiKey {
    store
        .issue(
            ApiKeyIssue {
                name: "fixture".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: Scope::Read,
                expires_at: None,
            },
            now(),
        )
        .unwrap()
}

fn set_mode(path: &Path, mode: u32) {
    fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
}

/// Atomically publish private contents, as an external writer would.
fn replace(path: &Path, contents: &[u8]) {
    let staged = path.with_extension("staged");
    fs::write(&staged, contents).unwrap();
    set_mode(&staged, 0o600);
    fs::rename(staged, path).unwrap();
}

#[test]
fn unchanged_metadata_reuses_one_parsed_state() {
    let fixture = Fixture::warm();
    let first = fixture.store.read_state().unwrap();
    assert!(fixture.verify().unwrap().is_some());
    assert_eq!(fixture.store.list().unwrap().len(), 1);
    assert!(Arc::ptr_eq(&first, &fixture.store.read_state().unwrap()));
}

#[test]
fn writes_by_another_instance_are_seen_immediately() {
    let fixture = Fixture::warm();
    let before = fixture.store.read_state().unwrap();
    let other = ApiKeyStore::new(&fixture.home).unwrap();

    other.revoke(&fixture.issued.record.id, now()).unwrap();

    assert_eq!(fixture.verify().unwrap(), None);
    let after = fixture.store.read_state().unwrap();
    assert!(!Arc::ptr_eq(&before, &after));
    assert!(fixture.is_cached());
    let added = issue(&other);
    assert!(
        fixture
            .store
            .verify(&added.token, KeyPurpose::Client, None, now())
            .unwrap()
            .is_some()
    );
}

#[test]
fn loosened_permissions_fail_closed_after_warming() {
    let fixture = Fixture::warm();
    let directory = fixture.store.current.clone();
    for (path, loose, private) in [
        (fixture.file(), 0o644, 0o600),
        (directory.clone(), 0o755, 0o700),
        (directory.join(LOCK), 0o644, 0o600),
    ] {
        set_mode(&path, loose);
        assert_eq!(
            fixture.verify(),
            Err(ApiKeyError::Unavailable),
            "{}",
            path.display()
        );
        assert_eq!(fixture.store.list(), Err(ApiKeyError::Unavailable));
        set_mode(&path, private);
        assert!(fixture.verify().unwrap().is_some());
    }
}

#[test]
fn corrupt_replacement_fails_closed_and_is_not_cached() {
    let fixture = Fixture::warm();
    replace(&fixture.file(), b"{not json");
    assert_eq!(fixture.verify(), Err(ApiKeyError::Corrupt));
    assert_eq!(fixture.verify(), Err(ApiKeyError::Corrupt));

    let fixture = Fixture::warm();
    fs::write(fixture.file(), br#"{"version":2,"keys":[]}"#).unwrap();
    assert_eq!(fixture.verify(), Err(ApiKeyError::Corrupt));
}

#[test]
fn linked_files_fail_closed_after_warming() {
    let fixture = Fixture::warm();
    let alias = fixture.home.join("alias.json");
    fs::hard_link(fixture.file(), &alias).unwrap();
    assert_eq!(fixture.verify(), Err(ApiKeyError::Unavailable));

    fs::remove_file(&alias).unwrap();
    assert!(fixture.verify().unwrap().is_some());
    fs::rename(fixture.file(), &alias).unwrap();
    symlink(&alias, fixture.file()).unwrap();
    assert_eq!(fixture.verify(), Err(ApiKeyError::Unavailable));
}

#[test]
fn deletion_is_not_served_from_the_cache() {
    let fixture = Fixture::warm();
    fs::remove_file(fixture.file()).unwrap();
    assert_eq!(fixture.verify().unwrap(), None);
    assert!(fixture.store.list().unwrap().is_empty());
    assert!(!fixture.is_cached(), "absence must not be cached");
}

#[test]
fn a_riela_directory_store_is_neither_served_nor_cached() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let store = ApiKeyStore::new(&home).unwrap();
    // A well-formed store at the removed location, published by the real writer.
    let donor = ApiKeyStore {
        current: home.join(".riela/rielaapp/api-auth"),
        cache: Default::default(),
    };
    let issued = issue(&donor);
    let verify = |store: &ApiKeyStore| {
        store
            .verify(&issued.token, KeyPurpose::Client, None, now())
            .unwrap()
    };
    assert!(verify(&donor).is_some());

    let first = store.read_state().unwrap();
    assert!(first.keys.is_empty());
    assert!(!Arc::ptr_eq(&first, &store.read_state().unwrap()));
    assert!(verify(&store).is_none());
    assert!(!store.current.exists());
}

#[test]
fn poisoned_lock_neither_panics_nor_serves_the_entry() {
    let fixture = Fixture::warm();
    let entry = Arc::clone(&fixture.store.cache.entry);
    let poisoner = std::thread::spawn(move || {
        let _guard = entry.write().unwrap();
        panic!("poison the API key cache");
    });
    assert!(poisoner.join().is_err());
    assert!(fixture.store.cache.entry.is_poisoned());

    assert!(fixture.verify().unwrap().is_some());
    assert!(!fixture.is_cached());
    ApiKeyStore::new(&fixture.home)
        .unwrap()
        .revoke(&fixture.issued.record.id, now())
        .unwrap();
    assert_eq!(fixture.verify().unwrap(), None);
}
