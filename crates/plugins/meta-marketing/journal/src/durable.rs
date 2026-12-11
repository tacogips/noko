use std::path::{Path, PathBuf};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{PrivateDirOptions, Root, ensure_private_dir};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};

use crate::{JournalEvent, MutationState, transition};

const MAX_RECORD: u64 = 1024 * 1024;

/// Journal operations reject corrupted records and invalid state transitions.
#[derive(Debug, thiserror::Error)]
pub enum JournalError {
    #[error("journal filesystem error: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("journal lock error: {0}")]
    Lock(#[from] noko_flock::FlockError),
    #[error("journal serialization error: {0}")]
    Serialization(#[from] serde_json::Error),
    #[error("record already exists")]
    AlreadyExists,
    #[error("journal record is invalid")]
    InvalidRecord,
    #[error("broker communication or state mismatch")]
    BrokerMismatch,
    #[error("journal transition is invalid")]
    InvalidTransition,
    #[error("journal namespace is retired or rotation is unsafe")]
    NamespaceDenied,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
#[derive(Clone)]
struct Entry {
    event: Option<JournalEvent>,
    state: MutationState,
    previous: String,
    hash: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
#[derive(Clone)]
struct Record {
    schema: u8,
    identity: String,
    entries: Vec<Entry>,
}

/// Private directory storing v3 mutation records. Broker synchronization is separate.
pub struct DurableJournal {
    directory: PathBuf,
    root: Root,
}

impl DurableJournal {
    /// Open or create a private journal directory.
    pub fn open(directory: &Path) -> Result<Self, JournalError> {
        #[cfg(target_os = "macos")]
        let options = PrivateDirOptions {
            allow_root_owned_symlinks: vec![PathBuf::from("/var"), PathBuf::from("/tmp")],
        };
        #[cfg(not(target_os = "macos"))]
        let options = PrivateDirOptions::default();
        ensure_private_dir(directory, &options)?;
        let canonical =
            std::fs::canonicalize(directory).map_err(|source| noko_fsafe::FsafeError::Io {
                op: "canonicalize journal directory",
                path: directory.display().to_string(),
                source,
            })?;
        let root = Root::open(&canonical, true, None)?;
        Ok(Self {
            directory: canonical,
            root,
        })
    }

    /// Persist a newly prepared record, refusing to replace an existing record.
    pub fn prepare(&self, identity: &str) -> Result<(), JournalError> {
        let _lock = self.lock()?;
        self.prepare_locked(identity)
    }

    pub(crate) fn prepare_locked(&self, identity: &str) -> Result<(), JournalError> {
        let (name, bytes, _) = self.proposed_prepare_locked(identity)?;
        self.root.write_atomic(&name, &bytes, 0o600)?;
        Ok(())
    }

    pub(crate) fn proposed_prepare_locked(
        &self,
        identity: &str,
    ) -> Result<(String, Vec<u8>, MutationState), JournalError> {
        let name = record_name(&self.namespace_locked()?, identity);
        match self.root.read_file(&name, MAX_RECORD) {
            Ok(_) => return Err(JournalError::AlreadyExists),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        let previous = String::new();
        let hash = entry_hash(&name, &previous, None, MutationState::Prepared)?;
        let record = Record {
            schema: 3,
            identity: name.clone(),
            entries: vec![Entry {
                event: None,
                state: MutationState::Prepared,
                previous,
                hash,
            }],
        };
        Ok((name, serde_json::to_vec(&record)?, MutationState::Prepared))
    }

    /// Advance a validated record by one event, persisting before returning.
    pub fn advance(
        &self,
        identity: &str,
        event: JournalEvent,
    ) -> Result<MutationState, JournalError> {
        let _lock = self.lock()?;
        self.advance_locked(identity, event)
    }

    pub(crate) fn advance_locked(
        &self,
        identity: &str,
        event: JournalEvent,
    ) -> Result<MutationState, JournalError> {
        let (name, bytes, state) = self.proposed_advance_locked(identity, event)?;
        self.root.write_atomic(&name, &bytes, 0o600)?;
        Ok(state)
    }

    pub(crate) fn proposed_advance_locked(
        &self,
        identity: &str,
        event: JournalEvent,
    ) -> Result<(String, Vec<u8>, MutationState), JournalError> {
        let name = record_name(&self.namespace_locked()?, identity);
        let mut record = self.load(&name)?;
        let last = record.entries.last().ok_or(JournalError::InvalidRecord)?;
        let state = transition(last.state, event);
        if state == last.state {
            return Err(JournalError::InvalidTransition);
        }
        let previous = last.hash.clone();
        let hash = entry_hash(&name, &previous, Some(event), state)?;
        record.entries.push(Entry {
            event: Some(event),
            state,
            previous,
            hash,
        });
        let bytes = serde_json::to_vec(&record)?;
        if bytes.len() as u64 > MAX_RECORD {
            return Err(JournalError::InvalidRecord);
        }
        Ok((name, bytes, state))
    }

    /// Verify the complete chain and return its current state.
    pub fn state(&self, identity: &str) -> Result<MutationState, JournalError> {
        let _lock = self.lock()?;
        self.state_locked(identity)
    }

    pub(crate) fn state_locked(&self, identity: &str) -> Result<MutationState, JournalError> {
        self.load(&record_name(&self.namespace_locked()?, identity))?
            .entries
            .last()
            .map(|e| e.state)
            .ok_or(JournalError::InvalidRecord)
    }

    /// Retire the active namespace only once every existing record is terminal.
    /// A crash between retirement and activation leaves the old namespace denied.
    pub fn rotate_namespace(&self) -> Result<String, JournalError> {
        self.rotate_with_checkpoint(|| Ok(()))
    }

    /// Rotate with a checkpoint after persisting retirement, for fault testing.
    pub fn rotate_with_checkpoint<F>(&self, checkpoint: F) -> Result<String, JournalError>
    where
        F: FnOnce() -> Result<(), JournalError>,
    {
        let _lock = self.lock()?;
        let current = self.namespace_locked()?;
        self.require_terminal_records()?;
        let mut retired = self.retired_locked()?;
        retired.push(current);
        self.root
            .write_atomic(".retired", &serde_json::to_vec(&retired)?, 0o600)?;
        checkpoint()?;
        let next = uuid::Uuid::new_v4().to_string();
        self.root
            .write_atomic(".namespace", next.as_bytes(), 0o600)?;
        Ok(next)
    }

    /// Recover an interrupted rotation after validating the retired namespace and records.
    pub fn recover_rotation(&self) -> Result<String, JournalError> {
        let _lock = self.lock()?;
        let bytes = self.root.read_file(".namespace", 64)?;
        let current = String::from_utf8(bytes).map_err(|_| JournalError::NamespaceDenied)?;
        if uuid::Uuid::parse_str(&current).is_err() || !self.retired_locked()?.contains(&current) {
            return Err(JournalError::NamespaceDenied);
        }
        self.require_terminal_records()?;
        let next = uuid::Uuid::new_v4().to_string();
        self.root
            .write_atomic(".namespace", next.as_bytes(), 0o600)?;
        Ok(next)
    }

    fn require_terminal_records(&self) -> Result<(), JournalError> {
        for item in
            std::fs::read_dir(&self.directory).map_err(|source| noko_fsafe::FsafeError::Io {
                op: "list journal",
                path: self.directory.display().to_string(),
                source,
            })?
        {
            let item = item.map_err(|source| noko_fsafe::FsafeError::Io {
                op: "list journal entry",
                path: self.directory.display().to_string(),
                source,
            })?;
            let name = item.file_name().to_string_lossy().into_owned();
            if name.len() == 64 && name.bytes().all(|c| c.is_ascii_hexdigit()) {
                let record = self.load(&name)?;
                if record.entries.last().map(|v| v.state) != Some(MutationState::Succeeded) {
                    return Err(JournalError::NamespaceDenied);
                }
            }
        }
        Ok(())
    }

    fn retired_locked(&self) -> Result<Vec<String>, JournalError> {
        match self.root.read_file(".retired", MAX_RECORD) {
            Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                Ok(Vec::new())
            }
            Err(error) => Err(error.into()),
        }
    }
    fn namespace_locked(&self) -> Result<String, JournalError> {
        let current = match self.root.read_file(".namespace", 64) {
            Ok(bytes) => String::from_utf8(bytes).map_err(|_| JournalError::NamespaceDenied)?,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                // A missing active namespace after retirement is an incomplete rotation.
                if !self.retired_locked()?.is_empty() {
                    return Err(JournalError::NamespaceDenied);
                }
                let value = uuid::Uuid::new_v4().to_string();
                self.root
                    .write_atomic(".namespace", value.as_bytes(), 0o600)?;
                value
            }
            Err(error) => return Err(error.into()),
        };
        if uuid::Uuid::parse_str(&current).is_err() || self.retired_locked()?.contains(&current) {
            return Err(JournalError::NamespaceDenied);
        }
        Ok(current)
    }

    #[cfg(unix)]
    fn open_lock(&self) -> Result<LockFile, JournalError> {
        use rustix::fs::{self, Mode, OFlags};
        use std::os::unix::fs::MetadataExt;
        let fs_error = |op, error: rustix::io::Errno| noko_fsafe::FsafeError::Io {
            op,
            path: self.directory.display().to_string(),
            source: error.into(),
        };
        let directory = fs::open(
            &self.directory,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::empty(),
        )
        .map_err(|e| fs_error("open journal directory", e))?;
        let stat = fs::fstat(&directory).map_err(|e| fs_error("stat journal directory", e))?;
        if stat.st_dev as u64 != self.root.identity().dev
            || stat.st_ino as u64 != self.root.identity().ino
        {
            return Err(noko_fsafe::FsafeError::IdentityChanged.into());
        }
        let fd = fs::openat(
            &directory,
            ".lock",
            OFlags::CREATE | OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(|e| fs_error("open journal lock", e))?;
        let file = std::fs::File::from(fd);
        let metadata = file
            .metadata()
            .map_err(|source| noko_fsafe::FsafeError::Io {
                op: "stat journal lock",
                path: self.directory.display().to_string(),
                source,
            })?;
        if !metadata.is_file() {
            return Err(noko_fsafe::FsafeError::NotRegular.into());
        }
        if metadata.uid() != rustix::process::geteuid().as_raw() {
            return Err(noko_fsafe::FsafeError::NotOwner.into());
        }
        if metadata.mode() & 0o7777 != 0o600 {
            return Err(noko_fsafe::FsafeError::PermissiveMode.into());
        }
        if metadata.nlink() != 1 {
            return Err(noko_fsafe::FsafeError::HardLinked.into());
        }
        Ok(LockFile::from_file(file))
    }

    #[cfg(not(unix))]
    fn open_lock(&self) -> Result<LockFile, JournalError> {
        Err(noko_fsafe::FsafeError::Unsupported.into())
    }

    pub(crate) fn lock(&self) -> Result<LockFile, JournalError> {
        self.root.require_identity()?;
        let lock = self.open_lock()?;
        lock.lock(LockMode::Exclusive)?;
        self.root.require_identity()?;
        Ok(lock)
    }

    pub(crate) fn try_lock(&self) -> Result<LockFile, JournalError> {
        self.root.require_identity()?;
        let lock = self.open_lock()?;
        if !lock.try_lock(LockMode::Exclusive)? {
            return Err(JournalError::BrokerMismatch);
        }
        self.root.require_identity()?;
        Ok(lock)
    }

    /// Digest the complete validated local namespace and all record snapshots.
    pub(crate) fn state_digest_locked(&self) -> Result<(String, bool), JournalError> {
        self.digest_override_locked(None)
    }

    pub(crate) fn digest_override_locked(
        &self,
        replacement: Option<(&str, &[u8])>,
    ) -> Result<(String, bool), JournalError> {
        let namespace = self.namespace_locked()?;
        let retired = serde_json::to_vec(&self.retired_locked()?)?;
        let mut names = Vec::new();
        for item in
            std::fs::read_dir(&self.directory).map_err(|source| noko_fsafe::FsafeError::Io {
                op: "list journal",
                path: self.directory.display().to_string(),
                source,
            })?
        {
            let item = item.map_err(|source| noko_fsafe::FsafeError::Io {
                op: "list journal entry",
                path: self.directory.display().to_string(),
                source,
            })?;
            let name = item.file_name().to_string_lossy().into_owned();
            if name.len() == 64 && name.bytes().all(|c| c.is_ascii_hexdigit()) {
                names.push(name);
            }
        }
        if let Some((name, _)) = replacement
            && !names.iter().any(|existing| existing == name)
        {
            names.push(name.to_owned());
        }
        names.sort();
        let mut ctx = ring::digest::Context::new(&SHA256);
        for value in [namespace.as_bytes(), retired.as_slice()] {
            ctx.update(&(value.len() as u64).to_be_bytes());
            ctx.update(value);
        }
        for name in &names {
            let bytes = if let Some((_, bytes)) =
                replacement.filter(|(replacement_name, _)| *replacement_name == name)
            {
                bytes.to_vec()
            } else {
                self.load(name)?;
                self.root.read_file(name, MAX_RECORD)?
            };
            ctx.update(&(name.len() as u64).to_be_bytes());
            ctx.update(name.as_bytes());
            ctx.update(&(bytes.len() as u64).to_be_bytes());
            ctx.update(&bytes);
        }
        Ok((
            hex(ctx.finish().as_ref()),
            names.is_empty() && retired == b"[]",
        ))
    }

    pub(crate) fn write_recovery_file(&self, name: &str, bytes: &[u8]) -> Result<(), JournalError> {
        self.root.write_atomic(name, bytes, 0o600)?;
        Ok(())
    }

    pub(crate) fn read_recovery_file(&self, name: &str) -> Result<Vec<u8>, JournalError> {
        Ok(self.root.read_file(name, MAX_RECORD * 5)?)
    }

    fn load(&self, name: &str) -> Result<Record, JournalError> {
        let bytes = self.root.read_file(name, MAX_RECORD)?;
        let record: Record = serde_json::from_slice(&bytes)?;
        if record.schema != 3 || record.identity != name || record.entries.is_empty() {
            return Err(JournalError::InvalidRecord);
        }
        let mut previous = "";
        let mut prior = None;
        for entry in &record.entries {
            if entry.previous != previous
                || entry.hash != entry_hash(name, previous, entry.event, entry.state)?
            {
                return Err(JournalError::InvalidRecord);
            }
            match (prior, entry.event) {
                (None, None) if entry.state == MutationState::Prepared => {}
                (Some(state), Some(event))
                    if transition(state, event) == entry.state && state != entry.state => {}
                _ => return Err(JournalError::InvalidRecord),
            }
            previous = &entry.hash;
            prior = Some(entry.state);
        }
        Ok(record)
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn record_name(namespace: &str, identity: &str) -> String {
    let mut bytes = (namespace.len() as u64).to_be_bytes().to_vec();
    bytes.extend_from_slice(namespace.as_bytes());
    bytes.extend_from_slice(&(identity.len() as u64).to_be_bytes());
    bytes.extend_from_slice(identity.as_bytes());
    hex(digest(&SHA256, &bytes).as_ref())
}
fn entry_hash(
    name: &str,
    previous: &str,
    event: Option<JournalEvent>,
    state: MutationState,
) -> Result<String, JournalError> {
    let bytes = serde_json::to_vec(&(name, previous, event, state))?;
    Ok(hex(digest(&SHA256, &bytes).as_ref()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[test]
    fn unsafe_lock_files_are_rejected() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        for kind in ["symlink", "mode", "hardlink"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("journal");
            let journal = DurableJournal::open(&path).unwrap();
            let target = dir.path().join("target");
            std::fs::write(&target, b"x").unwrap();
            std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).unwrap();
            let lock = path.join(".lock");
            match kind {
                "symlink" => symlink(&target, &lock).unwrap(),
                "mode" => {
                    std::fs::write(&lock, b"").unwrap();
                    std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o644))
                        .unwrap();
                }
                _ => std::fs::hard_link(&target, &lock).unwrap(),
            }
            assert!(
                journal.prepare("record").is_err(),
                "{kind} must be rejected"
            );
            assert_eq!(std::fs::read(&target).unwrap(), b"x");
        }
    }

    #[test]
    fn modified_record_is_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal");
        let journal = DurableJournal::open(&path).unwrap();
        journal.prepare("one").unwrap();
        let record = path.join(record_name(&journal.namespace_locked().unwrap(), "one"));
        let bytes = std::fs::read(&record).unwrap();
        let mut value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        value["entries"][0]["hash"] = "wrong".into();
        std::fs::write(record, serde_json::to_vec(&value).unwrap()).unwrap();
        assert!(matches!(
            journal.state("one"),
            Err(JournalError::InvalidRecord)
        ));
    }

    #[test]
    fn interrupted_rotation_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let journal = DurableJournal::open(&dir.path().join("journal")).unwrap();
        assert!(matches!(
            journal.rotate_with_checkpoint(|| Err(JournalError::NamespaceDenied)),
            Err(JournalError::NamespaceDenied)
        ));
        assert!(matches!(
            journal.prepare("new"),
            Err(JournalError::NamespaceDenied)
        ));
        journal.recover_rotation().unwrap();
        journal.prepare("new").unwrap();
        assert!(matches!(
            journal.recover_rotation(),
            Err(JournalError::NamespaceDenied)
        ));
    }

    #[test]
    fn rotation_refuses_unfinished_and_retires_prior_namespace() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal");
        let journal = DurableJournal::open(&path).unwrap();
        journal.prepare("one").unwrap();
        assert!(matches!(
            journal.rotate_namespace(),
            Err(JournalError::NamespaceDenied)
        ));
        journal.advance("one", JournalEvent::BeginSend).unwrap();
        journal.advance("one", JournalEvent::HttpSuccess).unwrap();
        let previous = journal.namespace_locked().unwrap();
        let next = journal.rotate_namespace().unwrap();
        assert_ne!(previous, next);
        assert!(journal.retired_locked().unwrap().contains(&previous));
        journal.prepare("one").unwrap();
    }

    #[test]
    fn persisted_chain_and_terminal_success() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal");
        let journal = DurableJournal::open(&path).unwrap();
        journal.prepare("one").unwrap();
        assert!(matches!(
            journal.prepare("one"),
            Err(JournalError::AlreadyExists)
        ));
        assert_eq!(
            journal.advance("one", JournalEvent::BeginSend).unwrap(),
            MutationState::InFlight
        );
        assert_eq!(
            journal.advance("one", JournalEvent::HttpSuccess).unwrap(),
            MutationState::Succeeded
        );
        assert!(matches!(
            journal.advance("one", JournalEvent::BeginSend),
            Err(JournalError::InvalidTransition)
        ));
        assert_eq!(
            DurableJournal::open(&path).unwrap().state("one").unwrap(),
            MutationState::Succeeded
        );
    }
}
