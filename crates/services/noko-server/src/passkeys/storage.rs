//! Private credential state and interprocess publication.

use std::{
    collections::{BTreeMap, HashSet},
    io,
    path::{Component, Path, PathBuf},
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, OwnerCheck, Root, check_owner_policy, current_euid};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use webauthn_rs::prelude::Passkey;

use super::{
    PasskeyError, PasskeyUser,
    invitations::{self, Invitation},
};

pub(super) const CREDENTIALS: &str = "credentials.json";
pub(super) const LOCK: &str = "store.lock";
const VERSION: u8 = 2;
pub(super) const FILE_LIMIT: u64 = 4 * 1024 * 1024;
pub(super) const MAX_USERS: usize = 1024;
pub(super) const MAX_CREDENTIALS: usize = 32;

const DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};
pub(super) const FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

pub(super) struct Store {
    path: PathBuf,
    legacy: PathBuf,
    origin: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct State {
    version: u8,
    origin: String,
    pub(super) users: Vec<User>,
    #[serde(default)]
    pub(super) invitations: BTreeMap<String, Invitation>,
}

#[derive(Deserialize)]
struct Header {
    version: u8,
    origin: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct User {
    pub(super) id: Uuid,
    pub(super) name: String,
    pub(super) enabled: bool,
    pub(super) credentials: Vec<Credential>,
}

impl User {
    pub(super) fn public(&self) -> PasskeyUser {
        PasskeyUser {
            id: self.id,
            name: self.name.clone(),
            enabled: self.enabled,
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Credential {
    pub(super) id: String,
    pub(super) key: Passkey,
    pub(super) revoked: bool,
    pub(super) sign_count: u32,
    pub(super) backup_eligible: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) legacy_user_handle: Option<[u8; 32]>,
}

impl State {
    fn encode(&self) -> Result<Vec<u8>, PasskeyError> {
        self.validate()?;
        let bytes = serde_json::to_vec(self).map_err(|_| PasskeyError::StoreUnavailable)?;
        if bytes.len() as u64 > FILE_LIMIT {
            return Err(PasskeyError::Capacity);
        }
        Ok(bytes)
    }

    pub(super) fn enabled_user(&self, id: Uuid) -> Result<&User, PasskeyError> {
        self.users
            .iter()
            .find(|user| user.id == id && user.enabled)
            .ok_or(PasskeyError::Unauthorized)
    }

    pub(super) fn enabled_user_mut(&mut self, id: Uuid) -> Result<&mut User, PasskeyError> {
        self.users
            .iter_mut()
            .find(|user| user.id == id && user.enabled)
            .ok_or(PasskeyError::Unauthorized)
    }

    pub(super) fn provision(&mut self, name: &str) -> Result<&User, PasskeyError> {
        if let Some(index) = self.users.iter().position(|user| user.name == name) {
            let user = &self.users[index];
            return if user.enabled {
                Ok(user)
            } else {
                Err(PasskeyError::Unauthorized)
            };
        }
        let index = self.users.len();
        if index >= MAX_USERS {
            return Err(PasskeyError::Capacity);
        }
        self.users.push(User {
            id: Uuid::new_v4(),
            name: name.to_owned(),
            enabled: true,
            credentials: Vec::new(),
        });
        Ok(&self.users[index])
    }

    fn validate(&self) -> Result<(), PasskeyError> {
        let mut users = HashSet::new();
        let mut names = HashSet::new();
        let mut keys = HashSet::new();
        let mut legacy_handles = HashSet::new();
        if self.users.len() > MAX_USERS {
            return Err(PasskeyError::Capacity);
        }
        for user in &self.users {
            if user.id.is_nil()
                || !valid_name(&user.name)
                || !users.insert(user.id)
                || !names.insert(&user.name)
                || user.credentials.len() > MAX_CREDENTIALS
            {
                return Err(PasskeyError::StoreUnavailable);
            }
            let mut legacy_handle = None;
            for credential in &user.credentials {
                if credential.id != URL_SAFE_NO_PAD.encode(credential.key.cred_id().as_slice())
                    || !keys.insert(&credential.id)
                {
                    return Err(PasskeyError::StoreUnavailable);
                }
                if let Some(handle) = credential.legacy_user_handle {
                    match legacy_handle {
                        Some(expected) if expected == handle => {}
                        None if legacy_handles.insert(handle) => legacy_handle = Some(handle),
                        _ => return Err(PasskeyError::StoreUnavailable),
                    }
                }
            }
        }
        invitations::validate(&self.invitations, &self.users)
    }
}

impl Store {
    pub(super) fn new(home: &Path, origin: &str) -> Result<Self, PasskeyError> {
        if !home.is_absolute()
            || home == Path::new("/")
            || home.components().any(|part| part == Component::ParentDir)
        {
            return Err(PasskeyError::StoreUnavailable);
        }
        Ok(Self {
            path: home.join(".noko/web-auth"),
            legacy: home.join(".riela/web-auth"),
            origin: origin.to_owned(),
        })
    }

    pub(super) fn read(&self) -> Result<State, PasskeyError> {
        if let Some(state) = self.read_path(&self.path)? {
            return Ok(state);
        }
        let legacy = self.read_path(&self.legacy);
        if let Some(state) = self.read_path(&self.path)? {
            return Ok(state);
        }
        Ok(legacy?.unwrap_or_else(|| self.empty()))
    }

    pub(super) fn change<T>(
        &self,
        change: impl FnOnce(&mut State) -> Result<(T, bool), PasskeyError>,
    ) -> Result<T, PasskeyError> {
        create_root(&self.path)?;
        let root = open_root(&self.path)?.ok_or(PasskeyError::StoreUnavailable)?;
        let (file, info) = open_lock(&root)?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive)
            .map_err(|_| PasskeyError::StoreUnavailable)?;
        require_lock(&root, info.identity)?;

        let mut state = match self.read_root(&root)? {
            Some(state) => state,
            None => self
                .read_path(&self.legacy)?
                .unwrap_or_else(|| self.empty()),
        };
        let (result, changed) = change(&mut state)?;
        if changed {
            self.publish(&root, info.identity, &state.encode()?)?;
        }
        Ok(result)
    }

    pub(super) fn migrate_legacy(&self) -> Result<super::LegacyMigration, PasskeyError> {
        use super::migration;

        let legacy = open_root(&self.legacy)?.ok_or(PasskeyError::NotFound)?;
        let (_legacy_lock, legacy_identity) = migration::lock_legacy(&legacy)?;
        let bytes = legacy
            .read_file_checked(CREDENTIALS, FILE_LIMIT, &FILE)
            .map_err(unavailable)?;
        let (users, summary) = migration::decode(&bytes, &self.origin)?;
        let mut state = self.empty();
        state.users = users;
        let bytes = state.encode()?;

        create_root(&self.path)?;
        let root = open_root(&self.path)?.ok_or(PasskeyError::StoreUnavailable)?;
        let (file, info) = open_lock(&root)?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive)
            .map_err(|_| PasskeyError::StoreUnavailable)?;
        require_lock(&root, info.identity)?;
        match root.stat_at(CREDENTIALS) {
            Ok(_) => return Err(PasskeyError::MigrationConflict),
            Err(error) if missing(&error) => {}
            Err(error) => return Err(unavailable(error)),
        }
        require_root(&self.legacy, &legacy)?;
        require_lock(&legacy, legacy_identity)?;
        self.publish(&root, info.identity, &bytes)?;
        Ok(summary)
    }

    fn publish(
        &self,
        root: &Root,
        lock: noko_fsafe::Identity,
        bytes: &[u8],
    ) -> Result<(), PasskeyError> {
        require_root(&self.path, root)?;
        require_lock(root, lock)?;
        root.write_atomic(CREDENTIALS, bytes, 0o600)
            .map_err(unavailable)
    }

    fn empty(&self) -> State {
        State {
            version: VERSION,
            origin: self.origin.clone(),
            users: Vec::new(),
            invitations: BTreeMap::new(),
        }
    }

    fn read_path(&self, path: &Path) -> Result<Option<State>, PasskeyError> {
        let Some(root) = open_root(path)? else {
            return Ok(None);
        };
        let state = self.read_root(&root)?;
        require_root(path, &root)?;
        Ok(state)
    }

    fn read_root(&self, root: &Root) -> Result<Option<State>, PasskeyError> {
        let bytes = match root.read_file_checked(CREDENTIALS, FILE_LIMIT, &FILE) {
            Ok(bytes) => bytes,
            Err(error) if missing(&error) => return Ok(None),
            Err(error) => return Err(unavailable(error)),
        };
        let header: Header =
            serde_json::from_slice(&bytes).map_err(|_| PasskeyError::StoreUnavailable)?;
        if header.origin != self.origin {
            return Err(PasskeyError::OriginMismatch);
        }
        if header.version != VERSION {
            return Err(PasskeyError::MigrationRequired);
        }
        let state: State =
            serde_json::from_slice(&bytes).map_err(|_| PasskeyError::StoreUnavailable)?;
        state.validate()?;
        Ok(Some(state))
    }
}

pub(super) fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name == name.trim()
        && name.len() <= 100
        && !name.chars().any(char::is_control)
}

fn open_root(path: &Path) -> Result<Option<Root>, PasskeyError> {
    let root = match Root::open(path, true, None) {
        Ok(root) => root,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(unavailable(error)),
    };
    let info = root.stat_at("").map_err(unavailable)?.info;
    check_owner_policy(&info, &DIRECTORY, current_euid()).map_err(unavailable)?;
    Ok(Some(root))
}

fn require_root(path: &Path, root: &Root) -> Result<(), PasskeyError> {
    let current = open_root(path)?.ok_or(PasskeyError::StoreUnavailable)?;
    if current.identity() != root.identity() {
        return Err(PasskeyError::StoreUnavailable);
    }
    Ok(())
}

fn create_root(path: &Path) -> Result<(), PasskeyError> {
    for _ in 0..8 {
        match noko_fsafe::ensure_private_dir(path, &Default::default()) {
            Ok(()) => return Ok(()),
            Err(FsafeError::AlreadyExists) => {}
            Err(error) => return Err(unavailable(error)),
        }
    }
    Err(PasskeyError::StoreUnavailable)
}

fn open_lock(root: &Root) -> Result<(std::fs::File, noko_fsafe::FileInfo), PasskeyError> {
    for _ in 0..8 {
        match root.open_lock_file(LOCK, 0o600) {
            Ok((file, info)) => {
                check_owner_policy(&info, &FILE, current_euid()).map_err(unavailable)?;
                return Ok((file, info));
            }
            Err(error) if missing(&error) => {}
            Err(error) => return Err(unavailable(error)),
        }
    }
    Err(PasskeyError::StoreUnavailable)
}

pub(super) fn require_lock(
    root: &Root,
    identity: noko_fsafe::Identity,
) -> Result<(), PasskeyError> {
    let info = root.stat_at(LOCK).map_err(unavailable)?.info;
    check_owner_policy(&info, &FILE, current_euid()).map_err(unavailable)?;
    if info.identity != identity {
        return Err(PasskeyError::StoreUnavailable);
    }
    Ok(())
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == io::ErrorKind::NotFound)
}

fn unavailable(_: FsafeError) -> PasskeyError {
    PasskeyError::StoreUnavailable
}
