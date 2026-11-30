//! Durable two-slot write intents over the transactional KV store.
use crate::{
    digest::sha256_hex,
    kvstore::{KvError, KvStore},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

const KEY: &str = "write-intents-v1";
const MAX_PAYLOAD: usize = 16 * 1024 * 1024;
// Two serialized JSON strings can each double in size when escaped in the KV envelope.
const MAX_STORED_BYTES: usize = 4 * MAX_PAYLOAD + 16 * 1024;

/// Reference binding a staged value to its owner and content.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct IntentReference {
    pub version: u32,
    #[serde(rename = "ownerSHA256")]
    pub owner_sha256: String,
    pub slot: usize,
    pub key: String,
    pub sha256: String,
}

/// Write-intent failure.
#[derive(Debug, thiserror::Error)]
pub enum IntentError {
    #[error("invalid")]
    Invalid,
    #[error("changed")]
    Changed,
    #[error("contended")]
    Contended,
    #[error("storage: {0}")]
    Storage(#[from] KvError),
    #[error("filesystem: {0}")]
    Io(#[from] std::io::Error),
}

/// A store for a host-selected root, identifier, and scope.
pub struct WriteIntentStore {
    root: PathBuf,
    store_id: String,
    scope: String,
}
impl WriteIntentStore {
    /// Construct an owner binding; filesystem validation occurs on use.
    #[must_use]
    pub fn new(root: PathBuf, store_id: String, scope: String) -> Self {
        Self {
            root,
            store_id,
            scope,
        }
    }
    fn prepare(&self) -> Result<(KvStore, String), IntentError> {
        if !self.root.is_absolute() || self.scope.is_empty() || self.scope.len() > 512 {
            return Err(IntentError::Invalid);
        }
        secure_root(&self.root)?;
        if self.root.canonicalize()? != self.root {
            return Err(IntentError::Invalid);
        }
        let store = KvStore::new(&self.root, &self.store_id)?;
        create_database(&self.root.join(format!("{}.sqlite", self.store_id)))?;
        self.secure_files()?;
        let identity = serde_json::to_vec(&[
            self.root.to_str().ok_or(IntentError::Invalid)?,
            &self.store_id,
            &self.scope,
        ])
        .map_err(|_| IntentError::Invalid)?;
        Ok((store, sha256_hex(&identity)))
    }
    fn secure_files(&self) -> Result<(), IntentError> {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = self.root.join(format!("{}.sqlite{suffix}", self.store_id));
            secure_file(&path)?;
        }
        Ok(())
    }
    fn read(&self) -> Result<(KvStore, String, Option<Value>, [Value; 2]), IntentError> {
        let (store, owner) = self.prepare()?;
        let previous = store
            .get_entry_bounded(&self.scope, KEY, MAX_STORED_BYTES)?
            .map(|entry| entry.value);
        self.secure_files()?;
        let slots = if let Some(value) = &previous {
            let obj = value.as_object().ok_or(IntentError::Invalid)?;
            if obj.get("version") != Some(&json!(1)) {
                return Err(IntentError::Invalid);
            }
            let slots = obj
                .get("slots")
                .and_then(Value::as_array)
                .filter(|s| s.len() == 2)
                .ok_or(IntentError::Invalid)?;
            for slot in slots {
                if slot.is_null() {
                    continue;
                }
                let payload = slot
                    .get("serializedJSON")
                    .and_then(Value::as_str)
                    .ok_or(IntentError::Changed)?;
                let sha = slot
                    .get("sha256")
                    .and_then(Value::as_str)
                    .ok_or(IntentError::Changed)?;
                let key = slot
                    .get("key")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .ok_or(IntentError::Changed)?;
                if key.is_empty()
                    || payload.len() > MAX_PAYLOAD
                    || sha256_hex(payload.as_bytes()) != sha
                {
                    return Err(IntentError::Changed);
                }
            }
            [slots[0].clone(), slots[1].clone()]
        } else {
            [Value::Null, Value::Null]
        };
        Ok((store, owner, previous, slots))
    }
    fn validate(reference: &IntentReference, owner: &str) -> Result<(), IntentError> {
        if reference.version != 1
            || reference.owner_sha256 != owner
            || reference.slot > 1
            || reference.key.is_empty()
            || reference.key.len() > 1024
            || reference.sha256.len() != 64
            || !reference
                .sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(IntentError::Invalid);
        }
        Ok(())
    }
    fn matches(slot: &Value, reference: &IntentReference) -> bool {
        slot.get("key").and_then(Value::as_str) == Some(&reference.key)
            && slot.get("sha256").and_then(Value::as_str) == Some(&reference.sha256)
    }
    fn exchange(
        &self,
        store: &KvStore,
        previous: Option<&Value>,
        next: &Value,
    ) -> Result<bool, IntentError> {
        #[cfg(test)]
        if LOST_EXCHANGES.with(|count| {
            let n = count.get();
            if n > 0 {
                count.set(n - 1);
                true
            } else {
                false
            }
        }) {
            return Ok(false);
        }
        Ok(store.compare_exchange_bounded(
            &self.scope,
            KEY,
            previous,
            Some(next),
            MAX_STORED_BYTES,
        )?)
    }
    /// Stage valid serialized JSON, protecting a selected target if supplied.
    pub fn stage(
        &self,
        key: &str,
        serialized_json: &str,
        selected: Option<&IntentReference>,
    ) -> Result<IntentReference, IntentError> {
        if key.is_empty()
            || key.len() > 1024
            || key.chars().any(|c| c < ' ')
            || serialized_json.len() > MAX_PAYLOAD
            || serde_json::from_str::<Value>(serialized_json).is_err()
        {
            return Err(IntentError::Invalid);
        }
        let sha = sha256_hex(serialized_json.as_bytes());
        for _ in 0..8 {
            let (store, owner, previous, mut slots) = self.read()?;
            let slot = if let Some(selected) = selected {
                Self::validate(selected, &owner)?;
                if !Self::matches(&slots[selected.slot], selected) {
                    return Err(IntentError::Changed);
                }
                if selected.key == key && selected.sha256 == sha {
                    return Ok(selected.clone());
                }
                1 - selected.slot
            } else {
                0
            };
            slots[slot] = json!({"key":key,"sha256":sha,"serializedJSON":serialized_json});
            if self.exchange(
                &store,
                previous.as_ref(),
                &json!({"version":1,"slots":slots}),
            )? {
                self.secure_files()?;
                return Ok(IntentReference {
                    version: 1,
                    owner_sha256: owner,
                    slot,
                    key: key.into(),
                    sha256: sha,
                });
            }
        }
        Err(IntentError::Contended)
    }
    /// Load a staged target; an overwritten reference returns None.
    pub fn load(&self, reference: &IntentReference) -> Result<Option<String>, IntentError> {
        let (_, owner, _, slots) = self.read()?;
        Self::validate(reference, &owner)?;
        if !Self::matches(&slots[reference.slot], reference) {
            return Ok(None);
        }
        Ok(slots[reference.slot]
            .get("serializedJSON")
            .and_then(Value::as_str)
            .map(str::to_owned))
    }
    /// Clear both slots after the caller has durably released its pointer.
    pub fn clear(&self) -> Result<(), IntentError> {
        for _ in 0..8 {
            let (store, _, previous, _) = self.read()?;
            if previous.is_none() {
                return Ok(());
            }
            if self.exchange(
                &store,
                previous.as_ref(),
                &json!({"version":1,"slots":[null,null]}),
            )? {
                self.secure_files()?;
                return Ok(());
            }
        }
        Err(IntentError::Contended)
    }
}

#[cfg(unix)]
fn secure_root(root: &Path) -> Result<(), IntentError> {
    if noko_fsafe::realpath_longest_prefix(root).map_err(|_| IntentError::Invalid)? != root {
        return Err(IntentError::Invalid);
    }
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
    let options = noko_fsafe::PrivateDirOptions::default();
    match noko_fsafe::ensure_private_dir(root, &options) {
        Ok(()) => Ok(()),
        Err(noko_fsafe::FsafeError::PermissiveMode) => {
            let file = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(
                    (rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::DIRECTORY).bits() as i32,
                )
                .open(root)?;
            if file.metadata()?.uid() != rustix::process::geteuid().as_raw() {
                return Err(IntentError::Invalid);
            }
            file.set_permissions(std::fs::Permissions::from_mode(0o700))?;
            noko_fsafe::ensure_private_dir(root, &options).map_err(|_| IntentError::Invalid)
        }
        Err(_) => Err(IntentError::Invalid),
    }
}
#[cfg(unix)]
fn secure_file(path: &Path) -> Result<(), IntentError> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
    let file = match std::fs::OpenOptions::new()
        .read(true)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)
    {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(_) => return Err(IntentError::Invalid),
    };
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(IntentError::Invalid);
    }
    file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
    Ok(())
}
#[cfg(not(unix))]
fn secure_root(_: &Path) -> Result<(), IntentError> {
    Err(IntentError::Invalid)
}
#[cfg(not(unix))]
fn secure_file(_: &Path) -> Result<(), IntentError> {
    Err(IntentError::Invalid)
}

#[cfg(unix)]
fn create_database(path: &Path) -> Result<(), IntentError> {
    use std::os::unix::fs::OpenOptionsExt;
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32)
        .open(path)
    {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e.into()),
    }
}
#[cfg(not(unix))]
fn create_database(_: &Path) -> Result<(), IntentError> {
    Err(IntentError::Invalid)
}

#[cfg(test)]
thread_local! { static LOST_EXCHANGES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) }; }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn eight_lost_exchanges_are_bounded_for_stage_and_clear() {
        let temp = tempfile::tempdir().unwrap();
        let store = WriteIntentStore::new(
            temp.path().canonicalize().unwrap(),
            "state".into(),
            "scope".into(),
        );
        LOST_EXCHANGES.with(|count| count.set(8));
        assert!(matches!(
            store.stage("key", "true", None),
            Err(IntentError::Contended)
        ));
        LOST_EXCHANGES.with(|count| assert_eq!(count.get(), 0));
        let reference = store.stage("key", "true", None).unwrap();
        LOST_EXCHANGES.with(|count| count.set(8));
        assert!(matches!(store.clear(), Err(IntentError::Contended)));
        LOST_EXCHANGES.with(|count| assert_eq!(count.get(), 0));
        assert_eq!(store.load(&reference).unwrap().as_deref(), Some("true"));
        store.clear().unwrap();
    }
}
