#![cfg(unix)]

use std::{
    fs::{self, Permissions},
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    sync::{Arc, Barrier},
};

use chrono::{DateTime, TimeDelta, Utc};
use noko_graphql::Scope;
use noko_server::api_keys::{ApiKeyError, ApiKeyIssue, ApiKeyStore, GrantActivation, KeyPurpose};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};

struct Location {
    _owner: tempfile::TempDir,
    home: PathBuf,
}

impl Location {
    fn new() -> Self {
        let owner = tempfile::tempdir().unwrap();
        let home = owner.path().canonicalize().unwrap();
        Self {
            _owner: owner,
            home,
        }
    }

    fn store(&self) -> ApiKeyStore {
        ApiKeyStore::new(&self.home).unwrap()
    }

    fn current(&self) -> PathBuf {
        self.home.join(".noko/nokoapp/api-auth")
    }

    fn legacy(&self) -> PathBuf {
        self.home.join(".riela/rielaapp/api-auth")
    }
}

fn now() -> DateTime<Utc> {
    "2026-05-18T03:04:05Z".parse().unwrap()
}

fn client(scope: Scope) -> ApiKeyIssue {
    ApiKeyIssue {
        name: "Fixture client".into(),
        purpose: KeyPurpose::Client,
        worker_id: None,
        scope,
        expires_at: None,
    }
}

fn private_json(directory: &Path, contents: &Value) {
    noko_fsafe::ensure_private_dir(directory, &Default::default()).unwrap();
    let file = directory.join("api-keys.json");
    fs::write(&file, serde_json::to_vec(contents).unwrap()).unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
}

fn digest_hex(token: &str) -> String {
    digest(&SHA256, token.as_bytes())
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

#[test]
fn issuance_and_revocation_roundtrip_without_persisting_the_plaintext_token() {
    let location = Location::new();
    let store = location.store();
    let issued = store.issue(client(Scope::Operate), now()).unwrap();
    assert!(issued.token.starts_with("noko_"));
    assert_eq!(issued.token.len(), 48);
    assert_eq!(issued.record.scope, Scope::Operate);
    assert_eq!(
        issued.record.effective_activation(),
        GrantActivation::Active
    );
    let directory = location.current();
    let path = directory.join("api-keys.json");
    assert_eq!(
        fs::metadata(&directory).unwrap().permissions().mode() & 0o777,
        0o700
    );
    for file in [&path, &directory.join("api-keys.lock")] {
        assert_eq!(
            fs::metadata(file).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    let contents = fs::read_to_string(&path).unwrap();
    assert!(!contents.contains(&*issued.token));
    let contents: Value = serde_json::from_str(&contents).unwrap();
    assert_eq!(contents["keys"][0]["digest"], digest_hex(&issued.token));
    assert_eq!(contents["keys"][0]["record"]["scope"], "operate");

    let reopened = location.store();
    assert_eq!(
        reopened
            .verify(&issued.token, KeyPurpose::Client, None, now())
            .unwrap(),
        Some(issued.record.clone())
    );
    assert!(
        reopened
            .verify(&issued.token, KeyPurpose::Worker, None, now())
            .unwrap()
            .is_none()
    );
    let revoked_at = now() + TimeDelta::seconds(30);
    reopened.revoke(&issued.record.id, revoked_at).unwrap();
    reopened
        .revoke(&issued.record.id, now() + TimeDelta::seconds(60))
        .unwrap();
    assert!(
        store
            .verify(&issued.token, KeyPurpose::Client, None, revoked_at)
            .unwrap()
            .is_none()
    );
    let record = store.list().unwrap().pop().unwrap();
    assert_eq!(record.revoked_at, Some(revoked_at));
    assert_eq!(record.effective_activation(), GrantActivation::Revoked);
    assert!(
        !store
            .touch(&issued.record.id, now() + TimeDelta::seconds(100))
            .unwrap()
    );
}

#[test]
fn expires_and_touches_on_exact_utc_boundaries_with_purpose_binding() {
    let location = Location::new();
    let store = location.store();
    let max = now() + TimeDelta::seconds(120);
    for invalid in [
        ApiKeyIssue {
            purpose: KeyPurpose::Worker,
            ..client(Scope::Read)
        },
        ApiKeyIssue {
            worker_id: Some("worker-fixture".into()),
            ..client(Scope::Read)
        },
        ApiKeyIssue {
            expires_at: Some(now()),
            ..client(Scope::Read)
        },
    ] {
        assert!(matches!(
            store.issue(invalid, now()),
            Err(ApiKeyError::InvalidRequest)
        ));
    }
    assert!(matches!(
        store.issue(
            ApiKeyIssue {
                purpose: KeyPurpose::Worker,
                worker_id: Some("worker-fixture".into()),
                expires_at: Some(max),
                ..client(Scope::Read)
            },
            now()
        ),
        Err(ApiKeyError::InvalidRequest)
    ));
    let issued = store
        .issue(
            ApiKeyIssue {
                expires_at: Some(max),
                ..client(Scope::Read)
            },
            now(),
        )
        .unwrap();
    assert!(store.touch(&issued.record.id, now()).unwrap());
    assert!(
        !store
            .touch(&issued.record.id, now() + TimeDelta::seconds(59))
            .unwrap()
    );
    assert!(
        store
            .touch(&issued.record.id, now() + TimeDelta::seconds(60))
            .unwrap()
    );
    assert!(
        store
            .verify(
                &issued.token,
                KeyPurpose::Client,
                None,
                max - TimeDelta::microseconds(1)
            )
            .unwrap()
            .is_some()
    );
    assert!(
        store
            .verify(&issued.token, KeyPurpose::Client, None, max)
            .unwrap()
            .is_none()
    );
    assert!(!store.touch(&issued.record.id, max).unwrap());
}

fn legacy_record(token: &str, id: &str) -> Value {
    json!({
        "digest": digest_hex(token),
        "record": {"id":id, "name":"Legacy fixture", "purpose":"client", "createdAt":12.25}
    })
}

#[test]
fn stored_worker_credentials_are_not_client_credentials() {
    let location = Location::new();
    let token = format!("riela_{}", "W".repeat(43));
    let mut worker = legacy_record(&token, "legacy-worker");
    worker["record"]["purpose"] = json!("worker");
    worker["record"]["workerID"] = json!("fixture-worker");
    private_json(&location.legacy(), &json!({"version": 1, "keys": [worker]}));
    let store = location.store();
    assert!(
        store
            .verify(&token, KeyPurpose::Client, None, now())
            .unwrap()
            .is_none()
    );
    assert!(
        store
            .verify(&token, KeyPurpose::Worker, None, now())
            .unwrap()
            .is_some()
    );
}

#[test]
fn legacy_scope_and_clock_are_conservative_and_migration_does_not_modify_legacy() {
    let location = Location::new();
    let usable = format!("riela_{}", "A".repeat(43));
    let revoked = format!("riela_{}", "B".repeat(43));
    let pending = format!("noko_{}", "C".repeat(43));
    let active = legacy_record(&usable, "legacy-active");
    let mut denied = legacy_record(&revoked, "legacy-revoked");
    denied["record"]["revokedAt"] = json!(15.0);
    let mut provisional = legacy_record(&pending, "pairing-pending");
    provisional["record"]["activation"] = json!("provisional");
    private_json(
        &location.legacy(),
        &json!({"version":1,"keys":[active, denied, provisional]}),
    );
    let legacy = location.legacy().join("api-keys.json");
    let original = fs::read(&legacy).unwrap();
    // An existing empty native auth root must not make a legacy verification
    // leave behind a lock in either directory.
    noko_fsafe::ensure_private_dir(&location.current(), &Default::default()).unwrap();
    let store = location.store();
    let imported = store
        .verify(&usable, KeyPurpose::Client, None, now())
        .unwrap()
        .unwrap();
    assert_eq!(imported.scope, Scope::Read);
    assert_eq!(
        imported.created_at,
        "2001-01-01T00:00:12.250Z".parse::<DateTime<Utc>>().unwrap()
    );
    assert!(
        store
            .verify(&revoked, KeyPurpose::Client, None, now())
            .unwrap()
            .is_none()
    );
    assert!(
        store
            .verify(&pending, KeyPurpose::Client, None, now())
            .unwrap()
            .is_none()
    );
    assert_eq!(store.list().unwrap().len(), 3);
    assert!(!location.legacy().join("api-keys.lock").exists());
    assert!(!location.current().join("api-keys.lock").exists());
    assert_eq!(fs::read(&legacy).unwrap(), original);
    assert!(!store.touch("pairing-pending", now()).unwrap());
    assert!(!location.current().join("api-keys.json").exists());

    let issued = store.issue(client(Scope::Admin), now()).unwrap();
    assert_eq!(fs::read(&legacy).unwrap(), original);
    let reopened = location.store();
    assert_eq!(reopened.list().unwrap().len(), 4);
    assert!(
        reopened
            .verify(&usable, KeyPurpose::Client, None, now())
            .unwrap()
            .is_some()
    );
    assert!(
        reopened
            .verify(&pending, KeyPurpose::Client, None, now())
            .unwrap()
            .is_none()
    );
    assert!(
        reopened
            .verify(&issued.token, KeyPurpose::Client, None, now())
            .unwrap()
            .is_some()
    );
}

#[test]
fn unsafe_current_file_and_duplicate_digest_do_not_fall_back_or_rewrite() {
    let location = Location::new();
    let token = format!("riela_{}", "A".repeat(43));
    let approved = legacy_record(&token, "approved");
    private_json(
        &location.legacy(),
        &json!({"version":1,"keys":[approved.clone()]}),
    );
    private_json(
        &location.current(),
        &json!({"version":1,"keys":[approved, legacy_record(&token, "duplicate")]}),
    );
    let current = location.current().join("api-keys.json");
    let original = fs::read(&current).unwrap();
    let store = location.store();
    assert_eq!(
        store.verify(&token, KeyPurpose::Client, None, now()),
        Err(ApiKeyError::Corrupt)
    );
    assert!(matches!(
        store.issue(client(Scope::Read), now()),
        Err(ApiKeyError::Corrupt)
    ));
    assert_eq!(fs::read(&current).unwrap(), original);
    fs::set_permissions(&current, Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        store.verify(&token, KeyPurpose::Client, None, now()),
        Err(ApiKeyError::Unavailable)
    );

    fs::remove_file(&current).unwrap();
    let outside = location.legacy().join("api-keys.json");
    fs::hard_link(&outside, &current).unwrap();
    assert_eq!(
        store.verify(&token, KeyPurpose::Client, None, now()),
        Err(ApiKeyError::Unavailable)
    );
    fs::remove_file(&current).unwrap();
    symlink(&outside, &current).unwrap();
    assert_eq!(
        store.verify(&token, KeyPurpose::Client, None, now()),
        Err(ApiKeyError::Unavailable)
    );
}

#[test]
fn existing_legacy_shared_lock_observes_a_concurrent_revocation_snapshot() {
    use std::{sync::mpsc, time::Duration};

    use noko_flock::{LockFile, LockMode};

    let location = Location::new();
    let token = format!("riela_{}", "A".repeat(43));
    let record = legacy_record(&token, "approved");
    let legacy = location.legacy();
    private_json(&legacy, &json!({"version":1,"keys":[record.clone()]}));
    let lock_path = legacy.join("api-keys.lock");
    let held = LockFile::open(&lock_path).unwrap();
    held.lock(LockMode::Exclusive).unwrap();

    let store = location.store();
    let (ready_tx, ready_rx) = mpsc::channel();
    let (verified_tx, verified_rx) = mpsc::channel();
    let verifier = std::thread::spawn(move || {
        ready_tx.send(()).unwrap();
        verified_tx
            .send(store.verify(&token, KeyPurpose::Client, None, now()))
            .unwrap();
    });
    ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(matches!(
        verified_rx.recv_timeout(Duration::from_millis(50)),
        Err(mpsc::RecvTimeoutError::Timeout)
    ));

    let mut revoked = record;
    revoked["record"]["revokedAt"] = json!(15);
    private_json(&legacy, &json!({"version":1,"keys":[revoked]}));
    drop(held);
    assert_eq!(
        verified_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
        Ok(None)
    );
    verifier.join().unwrap();
    assert!(fs::read(&lock_path).unwrap().is_empty());
    assert!(!location.current().exists());
}

#[test]
fn ordinary_key_verifier_rejects_reserved_namespace_even_if_a_digest_exists() {
    let location = Location::new();
    let collision = format!("noko_plg_{}", "A".repeat(39));
    let key = legacy_record(&collision, "overlap");
    private_json(&location.current(), &json!({"version":1,"keys":[key]}));
    assert_eq!(
        location
            .store()
            .verify(&collision, KeyPurpose::Client, None, now()),
        Ok(None)
    );
}

#[test]
fn concurrent_initialization_and_issuance_preserve_every_record() {
    let location = Location::new();
    let home = Arc::new(location.home.clone());
    let ready = Arc::new(Barrier::new(4));
    let threads: Vec<_> = (0..4)
        .map(|_| {
            let home = Arc::clone(&home);
            let ready = Arc::clone(&ready);
            std::thread::spawn(move || {
                let store = ApiKeyStore::new(&home).unwrap();
                ready.wait();
                store.issue(client(Scope::Read), now()).unwrap()
            })
        })
        .collect();
    let issued: Vec<_> = threads
        .into_iter()
        .map(|task| task.join().unwrap())
        .collect();
    let store = location.store();
    assert_eq!(store.list().unwrap().len(), 4);
    for key in issued {
        assert_eq!(
            store
                .verify(&key.token, KeyPurpose::Client, None, now())
                .unwrap(),
            Some(key.record)
        );
    }
}
