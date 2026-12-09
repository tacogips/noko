//! Private, persistent scoped API keys for the host HTTP server.

use std::{
    io,
    path::{Path, PathBuf},
    sync::Arc,
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeDelta, Utc};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, Identity, OwnerCheck, Root, check_owner_policy, current_euid};
use ring::{
    digest::{SHA256, digest},
    rand::{SecureRandom, SystemRandom},
};
use subtle::ConstantTimeEq;
use uuid::Uuid;
use zeroize::Zeroizing;

mod cache;
mod model;
mod snapshot;
pub use model::{ApiKeyIssue, ApiKeyRecord, GrantActivation, KeyPurpose, PairingInfo};
use model::{Digest, State, StoredKey, valid_identifier, valid_name, valid_worker_binding};

const CURRENT_DIR: &str = ".noko/nokoapp/api-auth";
const LEGACY_DIR: &str = ".riela/rielaapp/api-auth";
const FILE: &str = "api-keys.json";
const LOCK: &str = "api-keys.lock";
const MAX_TOKEN_GENERATION_ATTEMPTS: usize = 8;
const STORE_LIMIT: u64 = 4 * 1024 * 1024;
const THROTTLE: TimeDelta = TimeDelta::seconds(60);
const PRIVATE_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};
const PRIVATE_DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};

/// One-time issuance response. The plaintext is wiped on drop and omitted from Debug.
pub struct IssuedApiKey {
    pub record: ApiKeyRecord,
    pub token: Zeroizing<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum ApiKeyError {
    #[error("invalid API key request")]
    InvalidRequest,
    #[error("API key not found")]
    NotFound,
    #[error("API key storage unavailable")]
    Unavailable,
    #[error("API key storage is corrupt")]
    Corrupt,
    #[error("API key storage size limit exceeded")]
    Capacity,
}

/// The current private store and its optional read-only legacy source.
///
/// All mutations take the current store lock and use durable atomic replacement.
/// Reads reuse the parsed canonical state while its file metadata is unchanged.
/// These filesystem methods are synchronous. Run them off an async executor.
pub struct ApiKeyStore {
    current: PathBuf,
    legacy: PathBuf,
    cache: cache::StateCache,
}

impl ApiKeyStore {
    /// Select the store underneath the explicit host home directory.
    pub fn new(home: &Path) -> Result<Self, ApiKeyError> {
        if !home.is_absolute()
            || home == Path::new("/")
            || home
                .components()
                .any(|part| matches!(part, std::path::Component::ParentDir))
        {
            return Err(ApiKeyError::InvalidRequest);
        }
        Ok(Self {
            current: home.join(CURRENT_DIR),
            legacy: home.join(LEGACY_DIR),
            cache: cache::StateCache::default(),
        })
    }

    /// Issue one explicitly scoped ordinary grant. Pairing activation is separate.
    pub fn issue(
        &self,
        input: ApiKeyIssue,
        now: DateTime<Utc>,
    ) -> Result<IssuedApiKey, ApiKeyError> {
        let name = input.name.trim();
        if input.purpose != KeyPurpose::Client
            || !valid_name(name)
            || !valid_worker_binding(input.purpose, input.worker_id.as_deref())
            || input.expires_at.is_some_and(|expiry| expiry <= now)
        {
            return Err(ApiKeyError::InvalidRequest);
        }
        let rng = SystemRandom::new();
        let token =
            generate_token(|buffer| rng.fill(buffer).map_err(|_| ApiKeyError::Unavailable))?;
        let record = ApiKeyRecord {
            id: Uuid::new_v4().to_string(),
            name: name.to_owned(),
            purpose: input.purpose,
            worker_id: input.worker_id,
            created_at: now,
            expires_at: input.expires_at,
            revoked_at: None,
            scope: input.scope,
            last_used_at: None,
            activation: Some(GrantActivation::Active),
            pairing: None,
        };
        self.transact(|state| {
            state.keys.push(StoredKey {
                record: record.clone(),
                digest: hash(&token),
            });
            Ok(((), true))
        })?;
        Ok(IssuedApiKey { record, token })
    }

    /// Verify an exact-purpose credential, optionally requiring a particular worker ID.
    ///
    /// Omit the worker binding only when the caller will derive it from the
    /// authenticated worker record. A client credential never yields a worker.
    pub fn verify(
        &self,
        token: &str,
        purpose: KeyPurpose,
        worker_id: Option<&str>,
        now: DateTime<Utc>,
    ) -> Result<Option<ApiKeyRecord>, ApiKeyError> {
        if worker_id
            .is_some_and(|worker| purpose != KeyPurpose::Worker || !valid_identifier(worker))
        {
            return Err(ApiKeyError::InvalidRequest);
        }
        if !valid_token(token) {
            return Ok(None);
        }
        let supplied = hash(token);
        let state = self.read_state()?;
        let mut matched = None;
        for key in state
            .keys
            .iter()
            .filter(|key| key.record.purpose == purpose)
        {
            let digest_matches = bool::from(supplied.0.ct_eq(&key.digest.0));
            if digest_matches
                && key.record.usable_at(now)
                && worker_id.is_none_or(|worker| key.record.worker_id.as_deref() == Some(worker))
            {
                matched = Some(&key.record);
            }
        }
        Ok(matched.cloned())
    }

    /// Update last-used time for a usable record, at most once per 60 seconds.
    pub fn touch(&self, id: &str, now: DateTime<Utc>) -> Result<bool, ApiKeyError> {
        self.transact(|state| {
            let Some(key) = state.keys.iter_mut().find(|key| key.record.id == id) else {
                return Ok((false, false));
            };
            let record = &mut key.record;
            if !record.usable_at(now)
                || record
                    .last_used_at
                    .is_some_and(|previous| now - previous < THROTTLE)
            {
                return Ok((false, false));
            }
            record.last_used_at = Some(now);
            Ok((true, true))
        })
    }

    /// Revoke a key without changing its original revocation time on repeated calls.
    pub fn revoke(&self, id: &str, now: DateTime<Utc>) -> Result<(), ApiKeyError> {
        self.transact(|state| {
            let key = state
                .keys
                .iter_mut()
                .find(|key| key.record.id == id)
                .ok_or(ApiKeyError::NotFound)?;
            if key.record.revoked_at.is_some() {
                return Ok(((), false));
            }
            key.record.revoked_at = Some(now);
            key.record.activation = Some(GrantActivation::Revoked);
            Ok(((), true))
        })
    }

    /// Read metadata without exposing the plaintext or digest.
    pub fn list(&self) -> Result<Vec<ApiKeyRecord>, ApiKeyError> {
        Ok(self
            .read_state()?
            .keys
            .iter()
            .map(|key| key.record.clone())
            .collect())
    }

    fn read_state(&self) -> Result<Arc<State>, ApiKeyError> {
        let before = cache::fingerprint(&self.current);
        if let Some(state) = before.and_then(|version| self.cache.get(version)) {
            return Ok(state);
        }
        let mut canonical = false;
        let state = Arc::new(self.read_state_with(|path| {
            let state = snapshot::read_snapshot(path)?;
            // The last snapshot taken is the one returned, unless it is empty.
            canonical = path == self.current && state.is_some();
            Ok(state)
        })?);
        // Store only a canonical state whose file did not change while read.
        if let Some(version) = before
            && canonical
            && cache::fingerprint(&self.current) == Some(version)
        {
            self.cache.put(version, Arc::clone(&state));
        }
        Ok(state)
    }

    fn read_state_with(
        &self,
        mut snapshot: impl FnMut(&Path) -> Result<Option<State>, ApiKeyError>,
    ) -> Result<State, ApiKeyError> {
        if let Some(state) = snapshot(&self.current)? {
            return Ok(state);
        }
        let legacy = snapshot(&self.legacy);
        // First migration may have published the canonical state while the
        // legacy snapshot was being read. The canonical store now owns revocation.
        if let Some(state) = snapshot(&self.current)? {
            return Ok(state);
        }
        Ok(legacy?.unwrap_or_default())
    }

    fn legacy_state(&self) -> Result<(State, Option<StoreLock>), ApiKeyError> {
        let Some(root) = open_root(&self.legacy)? else {
            return Ok((State::default(), None));
        };
        let locked = lock(&root, LockMode::Shared)?;
        Ok((read(&root)?.unwrap_or_default(), Some(locked)))
    }

    fn transact<T>(
        &self,
        mutation: impl FnOnce(&mut State) -> Result<(T, bool), ApiKeyError>,
    ) -> Result<T, ApiKeyError> {
        create_current_root(&self.current)?;
        let root = open_root(&self.current)?.ok_or(ApiKeyError::Unavailable)?;
        let locked = lock(&root, LockMode::Exclusive)?;
        let (mut state, _legacy_lock) = match read(&root)? {
            Some(state) => (state, None),
            None => self.legacy_state()?,
        };
        let (result, changed) = mutation(&mut state)?;
        if changed {
            state.validate()?;
            let bytes = serde_json::to_vec(&state).map_err(|_| ApiKeyError::Corrupt)?;
            if bytes.len() as u64 > STORE_LIMIT {
                return Err(ApiKeyError::Capacity);
            }
            let reopened = open_root(&self.current)?.ok_or(ApiKeyError::Unavailable)?;
            if reopened.identity() != root.identity() {
                return Err(ApiKeyError::Unavailable);
            }
            locked.require_current(&root)?;
            root.write_atomic(FILE, &bytes, 0o600)
                .map_err(unavailable)?;
        }
        Ok(result)
    }
}

fn generate_token(
    mut fill: impl FnMut(&mut [u8; 32]) -> Result<(), ApiKeyError>,
) -> Result<Zeroizing<String>, ApiKeyError> {
    let mut random = Zeroizing::new([0; 32]);
    for _ in 0..MAX_TOKEN_GENERATION_ATTEMPTS {
        fill(&mut random)?;
        let mut token = Zeroizing::new(String::with_capacity(48));
        token.push_str("noko_");
        URL_SAFE_NO_PAD.encode_string(&random[..], &mut token);
        if valid_token(&token) {
            return Ok(token);
        }
    }
    Err(ApiKeyError::Unavailable)
}

fn valid_token(token: &str) -> bool {
    if token.starts_with(crate::PLUGIN_TOKEN_PREFIX) {
        return false;
    }
    token
        .strip_prefix("noko_")
        .or_else(|| token.strip_prefix("riela_"))
        .is_some_and(|payload| {
            payload.len() == 43
                && payload
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        })
}

fn hash(token: &str) -> Digest {
    let bytes = digest(&SHA256, token.as_bytes());
    let mut result = [0; 32];
    result.copy_from_slice(bytes.as_ref());
    Digest(result)
}

fn open_root(path: &Path) -> Result<Option<Root>, ApiKeyError> {
    let root = match Root::open(path, true, None) {
        Ok(root) => root,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(unavailable(error)),
    };
    let info = root.stat_at("").map_err(unavailable)?.info;
    check_owner_policy(&info, &PRIVATE_DIRECTORY, current_euid()).map_err(unavailable)?;
    Ok(Some(root))
}

fn create_current_root(path: &Path) -> Result<(), ApiKeyError> {
    for _ in 0..4 {
        match noko_fsafe::ensure_private_dir(path, &Default::default()) {
            Ok(()) => return Ok(()),
            Err(FsafeError::AlreadyExists) => {}
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::AlreadyExists => {
            }
            Err(error) => return Err(unavailable(error)),
        }
    }
    Err(ApiKeyError::Unavailable)
}

struct StoreLock {
    _held: LockFile,
    identity: Identity,
}

impl StoreLock {
    fn require_current(&self, root: &Root) -> Result<(), ApiKeyError> {
        let info = root.stat_at(LOCK).map_err(unavailable)?.info;
        check_owner_policy(&info, &PRIVATE_FILE, current_euid()).map_err(unavailable)?;
        if info.identity != self.identity {
            return Err(ApiKeyError::Unavailable);
        }
        Ok(())
    }
}

fn lock(root: &Root, mode: LockMode) -> Result<StoreLock, ApiKeyError> {
    for _ in 0..8 {
        let (file, info) = match root.open_lock_file(LOCK, 0o600) {
            Ok(opened) => opened,
            // A concurrent first creation can return ENOENT on Darwin.
            Err(error) if missing(&error) => continue,
            Err(error) => return Err(unavailable(error)),
        };
        check_owner_policy(&info, &PRIVATE_FILE, current_euid()).map_err(unavailable)?;
        return acquire_lock(root, file, info.identity, mode);
    }
    Err(ApiKeyError::Unavailable)
}

fn acquire_lock(
    root: &Root,
    file: std::fs::File,
    identity: Identity,
    mode: LockMode,
) -> Result<StoreLock, ApiKeyError> {
    let lock = LockFile::from_file(file);
    lock.lock(mode).map_err(|_| ApiKeyError::Unavailable)?;
    let lock = StoreLock {
        _held: lock,
        identity,
    };
    lock.require_current(root)?;
    Ok(lock)
}

fn read(root: &Root) -> Result<Option<State>, ApiKeyError> {
    let bytes = match root.read_file_checked(FILE, STORE_LIMIT, &PRIVATE_FILE) {
        Ok(bytes) => bytes,
        Err(error) if missing(&error) => return Ok(None),
        Err(FsafeError::TooLarge) => return Err(ApiKeyError::Capacity),
        Err(error) => return Err(unavailable(error)),
    };
    let mut state: State = serde_json::from_slice(&bytes).map_err(|_| ApiKeyError::Corrupt)?;
    state.validate()?;
    Ok(Some(state))
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == io::ErrorKind::NotFound)
}

fn unavailable(_: FsafeError) -> ApiKeyError {
    ApiKeyError::Unavailable
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn concurrent_first_migration_prefers_canonical_revocation_over_copied_legacy() {
        use chrono::Utc;
        use noko_graphql::Scope;

        let home = tempfile::tempdir().unwrap();
        let home = home.path().canonicalize().unwrap();
        let store = ApiKeyStore::new(&home).unwrap();
        let legacy = ApiKeyStore {
            current: store.legacy.clone(),
            legacy: home.join("absent"),
            cache: cache::StateCache::default(),
        };
        let now = "2026-05-18T03:04:05Z".parse::<DateTime<Utc>>().unwrap();
        let issued = legacy
            .issue(
                ApiKeyIssue {
                    name: "fixture".into(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope: Scope::Read,
                    expires_at: None,
                },
                now,
            )
            .unwrap();

        assert!(!store.current.exists());
        let state = store
            .read_state_with(|path| {
                let state = snapshot::read_snapshot(path)?;
                if path == store.legacy {
                    assert!(state.as_ref().unwrap().keys[0].record.usable_at(now));
                    // Interleave canonical publication after safely capturing the legacy snapshot.
                    store.revoke(&issued.record.id, now)?;
                }
                Ok(state)
            })
            .unwrap();
        assert_eq!(
            state.keys[0].record.effective_activation(),
            GrantActivation::Revoked
        );
        assert!(
            store
                .verify(&issued.token, KeyPurpose::Client, None, now)
                .unwrap()
                .is_none()
        );
    }

    #[test]
    fn ordinary_key_issuance_retries_and_never_crosses_the_plugin_namespace() {
        let prefix = URL_SAFE_NO_PAD.decode("plg_").unwrap();
        let mut attempts = 0;
        let token = generate_token(|buffer| {
            attempts += 1;
            buffer.fill(0);
            if attempts == 1 {
                buffer[..3].copy_from_slice(&prefix);
            }
            Ok(())
        })
        .unwrap();
        assert_eq!(attempts, 2);
        assert!(valid_token(&token));
        assert!(!token.starts_with(crate::PLUGIN_TOKEN_PREFIX));
        assert!(!valid_token(&format!("noko_plg_{}", "A".repeat(39))));

        let mut attempts = 0;
        let exhausted = generate_token(|buffer| {
            attempts += 1;
            buffer.fill(0);
            buffer[..3].copy_from_slice(&prefix);
            Ok(())
        });
        assert!(matches!(exhausted, Err(ApiKeyError::Unavailable)));
        assert_eq!(attempts, MAX_TOKEN_GENERATION_ATTEMPTS);
    }
}
