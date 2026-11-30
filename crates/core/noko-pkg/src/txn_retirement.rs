//! Retire verified cleanup inputs without making partial cleanup a digest mismatch.
//!
//! Authority remains with the pending journal under the exclusive store lock.
//! The caller provides its exact authorized paths and verifies surviving inputs
//! independently before constructing a plan. Bucket names alone confer no
//! authority, and a retired entry is never used as a transaction preimage.

use crate::archive::MAX_ENTRIES;
use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt::Write as _,
    io::ErrorKind,
    path::PathBuf,
};

const BUCKET_PREFIX: &str = ".noko-retirement-";
const MAX_DEPTH: usize = 128;

pub(crate) fn bucket_name(transaction_id: &str) -> String {
    format!("{BUCKET_PREFIX}{transaction_id}")
}

#[derive(Clone, Copy)]
pub(crate) enum Role {
    Stage,
    Backup,
    Discard,
}

impl Role {
    fn label(self) -> &'static str {
        match self {
            Self::Stage => "stage",
            Self::Backup => "backup",
            Self::Discard => "discard",
        }
    }
}

pub(crate) struct Artifact<'a> {
    pub role: Role,
    /// Relative to the pinned physical target parent, optionally in a private artifact subdirectory.
    pub original: &'a str,
    pub kind: FileKind,
    /// The exact independently digest-verified original, or confirmed original absence.
    pub verified: Option<Identity>,
}

struct Planned {
    directory: String,
    directory_identity: Option<Identity>,
    leaf: String,
    slot: String,
    kind: FileKind,
    original: Option<StatInfo>,
    retired: Option<Identity>,
}

/// A read-only preflight result for one pinned physical target parent.
pub(crate) struct Retirement {
    parent: Identity,
    parent_path: PathBuf,
    bucket: String,
    bucket_identity: Option<Identity>,
    artifacts: Vec<Planned>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct EntrySeal {
    pub device: u64,
    pub inode: u64,
}

pub(crate) type EntrySeals = BTreeMap<String, EntrySeal>;

fn slot_binding(plan: &Retirement, artifact: &Planned) -> String {
    format!(
        "{:016x}-{:016x}-{}",
        plan.parent.dev, plan.parent.ino, artifact.slot
    )
}

fn seal_identity(identity: Identity) -> EntrySeal {
    EntrySeal {
        device: identity.dev,
        inode: identity.ino,
    }
}

/// Capture identities from original, independently verified artifacts only.
/// The caller persists the returned seal before any retirement rename.
pub(crate) fn capture_seals<'a>(
    plans: impl IntoIterator<Item = &'a Retirement>,
) -> Result<EntrySeals, FsafeError> {
    let mut seals = EntrySeals::new();
    for plan in plans {
        if plan.bucket_identity.is_some() {
            return Err(FsafeError::IdentityChanged);
        }
        for artifact in &plan.artifacts {
            if let Some(stat) = artifact.original
                && seals
                    .insert(
                        slot_binding(plan, artifact),
                        seal_identity(stat.info.identity),
                    )
                    .is_some()
            {
                return Err(FsafeError::InvalidPath);
            }
        }
    }
    Ok(seals)
}

/// Verify the original and partially swept residues against the durable proof.
/// A sealed entry may already be absent. A newly appearing entry is ambiguous.
pub(crate) fn require_seals<'a>(
    plans: impl IntoIterator<Item = &'a Retirement>,
    expected: &EntrySeals,
) -> Result<(), FsafeError> {
    let mut known = BTreeSet::new();
    for plan in plans {
        for artifact in &plan.artifacts {
            let key = slot_binding(plan, artifact);
            let observed = artifact
                .original
                .map(|stat| stat.info.identity)
                .or(artifact.retired);
            if observed
                .map(seal_identity)
                .is_some_and(|actual| expected.get(&key) != Some(&actual))
                || !known.insert(key)
            {
                return Err(FsafeError::IdentityChanged);
            }
        }
    }
    if expected.keys().any(|key| !known.contains(key)) {
        return Err(FsafeError::InvalidPath);
    }
    Ok(())
}

/// Preflight all authorized artifacts for this parent before mutating any of them.
/// The caller preflights all parents and supplies only journal-authorized artifacts,
/// including absent originals for which the journal independently authorized a digest.
pub(crate) fn preflight(
    parent: &Root,
    transaction_id: &str,
    artifacts: &[Artifact<'_>],
) -> Result<Retirement, FsafeError> {
    if !uuid::Uuid::parse_str(transaction_id).is_ok_and(|id| id.to_string() == transaction_id)
        || artifacts.len() > MAX_ENTRIES
    {
        return Err(FsafeError::InvalidPath);
    }
    let parent_path = parent.stable_path()?;
    let bucket = bucket_name(transaction_id);
    let mut plan = Retirement {
        parent: parent.identity(),
        parent_path,
        bucket,
        bucket_identity: None,
        artifacts: Vec::with_capacity(artifacts.len()),
    };
    plan.verify_parent(parent)?;
    let mut paths = BTreeSet::new();
    for artifact in artifacts {
        let (directory, leaf) = noko_fsafe::split_leaf(artifact.original)?;
        if !matches!(artifact.kind, FileKind::Directory | FileKind::Regular)
            || directory.contains('/')
            || directory.starts_with(BUCKET_PREFIX)
            || leaf.starts_with(BUCKET_PREFIX)
            || !paths.insert(artifact.original)
        {
            return Err(FsafeError::InvalidPath);
        }
        let source_parent = open_source_parent(parent, &directory)?;
        let original = source_parent
            .as_ref()
            .map(|source| exact_stat(source, &leaf))
            .transpose()?
            .flatten();
        if original.map(|stat| stat.info.identity) != artifact.verified {
            return Err(FsafeError::IdentityChanged);
        }
        if let Some(stat) = original {
            check_kind(stat, artifact.kind, plan.parent.dev)?;
        }
        plan.artifacts.push(Planned {
            directory,
            directory_identity: source_parent.as_ref().map(Root::identity),
            leaf,
            slot: slot_key(artifact),
            kind: artifact.kind,
            original,
            retired: None,
        });
    }
    if let Some(bucket) = open_private_directory(parent, &plan.bucket)? {
        plan.bucket_identity = Some(bucket.identity());
        let mut slots = BTreeMap::new();
        for artifact in &mut plan.artifacts {
            if slots.insert(artifact.slot.clone(), artifact).is_some() {
                return Err(FsafeError::InvalidPath);
            }
        }
        for entry in bucket.names_at("")? {
            let (slot, identity) = parse_entry(&entry).ok_or(FsafeError::InvalidPath)?;
            let artifact = slots.remove(slot).ok_or(FsafeError::InvalidPath)?;
            if artifact.original.is_some() {
                return Err(FsafeError::IdentityChanged);
            }
            checked_identity(&bucket, &entry, artifact.kind, identity)?;
            artifact.retired = Some(identity);
        }
    }
    plan.validate(parent, true)?;
    Ok(plan)
}

impl Retirement {
    fn verify_parent(&self, parent: &Root) -> Result<(), FsafeError> {
        parent.require_identity()?;
        let info = parent.stat_at("")?.info;
        let owner = info.uid == noko_fsafe::current_euid() || info.uid == 0;
        if !owner || (info.mode & 0o022 != 0 && info.mode & 0o1000 == 0) {
            return Err(FsafeError::PermissiveMode);
        }
        if parent.identity() != self.parent
            || parent.stable_path()? != self.parent_path
            || Root::open(&self.parent_path, true, None)?.identity() != self.parent
        {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    fn open_bucket(&self, parent: &Root) -> Result<Option<Root>, FsafeError> {
        let bucket = open_private_directory(parent, &self.bucket)?;
        if bucket.as_ref().map(Root::identity) != self.bucket_identity {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(bucket)
    }

    fn validate(&self, parent: &Root, check_tree: bool) -> Result<(), FsafeError> {
        self.verify_parent(parent)?;
        let bucket = self.open_bucket(parent)?;
        let mut expected = BTreeMap::new();
        for artifact in &self.artifacts {
            if let Some(identity) = artifact.retired {
                let entry = entry_name(&artifact.slot, identity);
                expected.insert(entry, (artifact.kind, identity));
            }
            let source = artifact.check_original(parent)?;
            if check_tree && let (Some(original), Some(source)) = (artifact.original, source) {
                check_retired(
                    &source,
                    &artifact.leaf,
                    artifact.kind,
                    original.info.identity,
                )?;
            }
        }
        if let Some(bucket) = bucket {
            let entries = bucket.names_at("")?;
            if entries.len() != expected.len() {
                return Err(FsafeError::IdentityChanged);
            }
            for entry in entries {
                let &(kind, identity) = expected.get(&entry).ok_or(FsafeError::InvalidPath)?;
                if check_tree {
                    check_retired(&bucket, &entry, kind, identity)?;
                } else {
                    checked_identity(&bucket, &entry, kind, identity)?;
                }
            }
        } else if !expected.is_empty() {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    /// Move original artifacts to the bucket, retaining the exact moved inode.
    /// Restart with a fresh preflight after any error. This never deletes an artifact.
    pub(crate) fn move_verified(&mut self, parent: &Root) -> Result<(), FsafeError> {
        self.validate(parent, true)?;
        if !self
            .artifacts
            .iter()
            .any(|artifact| artifact.original.is_some())
        {
            return Ok(());
        }
        if self.bucket_identity.is_none() {
            parent.mkdir_at(&self.bucket, 0o700)?;
            let bucket =
                open_private_directory(parent, &self.bucket)?.ok_or(FsafeError::IdentityChanged)?;
            if !bucket.names_at("")?.is_empty() {
                return Err(FsafeError::IdentityChanged);
            }
            self.bucket_identity = Some(bucket.identity());
            parent.sync_dir(SyncMode::StandardFsync)?;
        }
        let bucket = self
            .open_bucket(parent)?
            .ok_or(FsafeError::IdentityChanged)?;
        for index in 0..self.artifacts.len() {
            self.verify_parent(parent)?;
            let artifact = &mut self.artifacts[index];
            let Some(stat) = artifact.original else {
                continue;
            };
            let identity = stat.info.identity;
            let source = artifact
                .check_original(parent)?
                .ok_or(FsafeError::IdentityChanged)?;
            let entry = entry_name(&artifact.slot, identity);
            if exact_stat(&bucket, &entry)?.is_some()
                || open_private_directory(parent, &self.bucket)?
                    .as_ref()
                    .map(Root::identity)
                    != Some(bucket.identity())
            {
                return Err(FsafeError::IdentityChanged);
            }
            let from = if artifact.directory.is_empty() {
                artifact.leaf.clone()
            } else {
                format!("{}/{}", artifact.directory, artifact.leaf)
            };
            parent.rename_exclusive(&from, &format!("{}/{entry}", self.bucket))?;
            checked_identity(&bucket, &entry, artifact.kind, identity)?;
            artifact.original = None;
            artifact.retired = Some(identity);
            artifact.check_original(parent)?;
            source.sync_dir(SyncMode::StandardFsync)?;
            bucket.sync_dir(SyncMode::StandardFsync)?;
        }
        self.validate(parent, false)
    }

    /// Delete only the validated retired contents. A partially removed subtree
    /// remains bound to its original inode and can be swept on the next reopen.
    pub(crate) fn sweep(&self, parent: &Root) -> Result<(), FsafeError> {
        self.validate(parent, true)?;
        if self
            .artifacts
            .iter()
            .any(|artifact| artifact.original.is_some())
        {
            return Err(FsafeError::IdentityChanged);
        }
        let Some(bucket) = self.open_bucket(parent)? else {
            // A previous sweep may have removed the bucket and stopped before syncing.
            parent.sync_dir(SyncMode::FullBarrier)?;
            return Ok(());
        };
        // A previous attempt may have stopped immediately after a rename.
        // Reissue both durability barriers before any recursive deletion.
        for artifact in &self.artifacts {
            if artifact.retired.is_some()
                && let Some(source) = artifact.check_original(parent)?
            {
                source.sync_dir(SyncMode::StandardFsync)?;
            }
        }
        bucket.sync_dir(SyncMode::StandardFsync)?;
        parent.sync_dir(SyncMode::StandardFsync)?;
        for artifact in &self.artifacts {
            let Some(identity) = artifact.retired else {
                continue;
            };
            self.verify_parent(parent)?;
            self.open_bucket(parent)?;
            let leaf = entry_name(&artifact.slot, identity);
            checked_identity(&bucket, &leaf, artifact.kind, identity)?;
            bucket.remove_sealed_tree(&leaf)?;
        }
        bucket.sync_dir(SyncMode::StandardFsync)?;
        self.verify_parent(parent)?;
        self.open_bucket(parent)?;
        if !bucket.names_at("")?.is_empty() {
            return Err(FsafeError::IdentityChanged);
        }
        parent.remove_sealed_tree(&self.bucket)?;
        parent.sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }
}

impl Planned {
    fn check_original(&self, parent: &Root) -> Result<Option<Root>, FsafeError> {
        let source = open_source_parent(parent, &self.directory)?;
        if source.as_ref().map(Root::identity) != self.directory_identity {
            return Err(FsafeError::IdentityChanged);
        }
        let current = source
            .as_ref()
            .map(|root| exact_stat(root, &self.leaf))
            .transpose()?
            .flatten();
        if self.original != current {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(source)
    }
}

fn open_source_parent(parent: &Root, name: &str) -> Result<Option<Root>, FsafeError> {
    if name.is_empty() {
        return Ok(Some(parent.open_dir("")?));
    }
    open_private_directory(parent, name)
}

fn open_private_directory(parent: &Root, name: &str) -> Result<Option<Root>, FsafeError> {
    let Some(stat) = exact_stat(parent, name)? else {
        return Ok(None);
    };
    check_kind(stat, FileKind::Directory, parent.identity().dev)?;
    if stat.info.mode & 0o7777 != 0o700 {
        return Err(FsafeError::PermissiveMode);
    }
    let directory = parent.open_dir(name)?;
    if directory.stat_at("")? != stat {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(Some(directory))
}

fn exact_stat(parent: &Root, leaf: &str) -> Result<Option<StatInfo>, FsafeError> {
    match parent.stat_at(leaf) {
        Ok(stat)
            if parent
                .names_at("")?
                .binary_search_by(|name| name.as_str().cmp(leaf))
                .is_ok() =>
        {
            Ok(Some(stat))
        }
        Ok(_) => Err(FsafeError::IdentityChanged),
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn check_kind(stat: StatInfo, kind: FileKind, device: u64) -> Result<(), FsafeError> {
    if stat.info.kind != kind || stat.info.identity.dev != device {
        return Err(FsafeError::IdentityChanged);
    }
    if stat.info.uid != noko_fsafe::current_euid() {
        return Err(FsafeError::NotOwner);
    }
    if kind == FileKind::Regular && stat.info.nlink != 1 {
        return Err(FsafeError::HardLinked);
    }
    Ok(())
}

fn checked_identity(
    root: &Root,
    leaf: &str,
    kind: FileKind,
    identity: Identity,
) -> Result<StatInfo, FsafeError> {
    let stat = exact_stat(root, leaf)?.ok_or(FsafeError::IdentityChanged)?;
    check_kind(stat, kind, root.identity().dev)?;
    if stat.info.identity != identity {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(stat)
}

fn check_retired(
    root: &Root,
    leaf: &str,
    kind: FileKind,
    identity: Identity,
) -> Result<(), FsafeError> {
    let stat = checked_identity(root, leaf, kind, identity)?;
    if kind == FileKind::Directory {
        let directory = root.open_dir(leaf)?;
        check_tree(&directory, stat, 0, &mut 0)?;
    }
    if root.stat_at(leaf)? != stat {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(())
}

fn check_tree(
    root: &Root,
    expected: StatInfo,
    depth: usize,
    count: &mut usize,
) -> Result<(), FsafeError> {
    if root.stat_at("")? != expected {
        return Err(FsafeError::IdentityChanged);
    }
    let entries = root.names_at("")?;
    if depth > MAX_DEPTH || entries.len() > MAX_ENTRIES - *count {
        return Err(FsafeError::TooLarge);
    }
    *count += entries.len();
    for leaf in entries {
        let stat = root.stat_at(&leaf)?;
        let kind = stat.info.kind;
        match kind {
            FileKind::Directory | FileKind::Regular => check_kind(stat, kind, root.identity().dev)?,
            FileKind::Symlink => return Err(FsafeError::Symlink),
            FileKind::Special => return Err(FsafeError::SpecialFile),
        }
        if kind == FileKind::Directory {
            check_tree(&root.open_dir(&leaf)?, stat, depth + 1, count)?;
        }
    }
    if root.stat_at("")? != expected {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(())
}

fn slot_key(artifact: &Artifact<'_>) -> String {
    let kind = match artifact.kind {
        FileKind::Directory => "tree",
        FileKind::Regular => "file",
        _ => unreachable!("preflight validates artifact kind"),
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, artifact.original.as_bytes());
    let mut key = format!("{}-{kind}-", artifact.role.label());
    for byte in digest.as_ref() {
        write!(key, "{byte:02x}").expect("writing to String cannot fail");
    }
    key
}

fn entry_name(slot: &str, identity: Identity) -> String {
    format!("{slot}-{:016x}-{:016x}", identity.dev, identity.ino)
}

fn parse_entry(name: &str) -> Option<(&str, Identity)> {
    let (prefix, ino) = name.rsplit_once('-')?;
    let (slot, dev) = prefix.rsplit_once('-')?;
    let identity = Identity {
        dev: u64::from_str_radix(dev, 16).ok()?,
        ino: u64::from_str_radix(ino, 16).ok()?,
    };
    (entry_name(slot, identity) == name).then_some((slot, identity))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    const ID: &str = "00000000-0000-4000-8000-000000000001";
    const TREE: &str = ".noko-pkg-backup-00000000-0000-4000-8000-000000000001/package";
    const FILE: &str = ".noko-lock-stage-00000000-0000-4000-8000-000000000001.json";

    fn setup() -> (tempfile::TempDir, Root) {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        (temp, Root::open(&base, true, None).unwrap())
    }

    fn tree(parent: &Root) -> Identity {
        let (outer, _) = noko_fsafe::split_leaf(TREE).unwrap();
        parent.mkdir_at(&outer, 0o700).unwrap();
        parent.mkdir_at(TREE, 0o700).unwrap();
        parent.mkdir_at(&format!("{TREE}/nested"), 0o700).unwrap();
        parent
            .write_atomic(&format!("{TREE}/a"), b"a", 0o600)
            .unwrap();
        parent
            .write_atomic(&format!("{TREE}/nested/b"), b"b", 0o600)
            .unwrap();
        parent.stat_at(TREE).unwrap().info.identity
    }

    fn backup(verified: Option<Identity>) -> Artifact<'static> {
        Artifact {
            role: Role::Backup,
            original: TREE,
            kind: FileKind::Directory,
            verified,
        }
    }

    fn stage(verified: Option<Identity>) -> Artifact<'static> {
        Artifact {
            role: Role::Stage,
            original: FILE,
            kind: FileKind::Regular,
            verified,
        }
    }

    #[test]
    fn partial_recursive_delete_can_resume_after_reopen() {
        let (_temp, parent) = setup();
        let identity = tree(&parent);
        parent.write_atomic(FILE, b"lock", 0o600).unwrap();
        let file = parent.stat_at(FILE).unwrap().info.identity;
        let mut plan =
            preflight(&parent, ID, &[backup(Some(identity)), stage(Some(file))]).unwrap();
        let seals = capture_seals([&plan]).unwrap();
        assert!(plan.open_bucket(&parent).unwrap().is_none());
        assert!(plan.sweep(&parent).is_err());
        plan.move_verified(&parent).unwrap();
        assert!(exact_stat(&parent, FILE).unwrap().is_none());
        let bucket = plan.open_bucket(&parent).unwrap().unwrap();
        let info = bucket.stat_at("").unwrap().info;
        assert_eq!(info.mode & 0o7777, 0o700);
        assert_eq!(info.identity.dev, parent.identity().dev);
        let moved = entry_name(&slot_key(&backup(None)), identity);
        assert_eq!(bucket.stat_at(&moved).unwrap().info.identity, identity);
        assert!(
            exact_stat(&parent, &noko_fsafe::split_leaf(TREE).unwrap().0)
                .unwrap()
                .is_some()
        );
        assert!(parent.stat_at(TREE).is_err());

        // Simulate a process stopping after only one nested unlink. Identity
        // survives even though the original artifact digest cannot match.
        bucket.unlink_at(&format!("{moved}/nested/b")).unwrap();
        drop(bucket);
        drop(plan);
        let reopened = Root::open(&parent.stable_path().unwrap(), true, None).unwrap();
        let plan = preflight(&reopened, ID, &[backup(None), stage(None)]).unwrap();
        require_seals([&plan], &seals).unwrap();
        plan.sweep(&reopened).unwrap();
        assert!(
            exact_stat(&reopened, &format!("{BUCKET_PREFIX}{ID}"))
                .unwrap()
                .is_none()
        );
        assert!(
            preflight(&reopened, ID, &[backup(None), stage(None)])
                .unwrap()
                .sweep(&reopened)
                .is_ok()
        );
    }

    #[test]
    fn substituted_source_or_retired_inode_is_preserved() {
        let (temp, parent) = setup();
        let identity = tree(&parent);
        assert!(preflight(&parent, ID, &[backup(Some(parent.identity()))]).is_err());
        let mut plan = preflight(&parent, ID, &[backup(Some(identity))]).unwrap();
        fs::rename(temp.path().join(TREE), temp.path().join("original")).unwrap();
        fs::create_dir(temp.path().join(TREE)).unwrap();
        assert!(plan.move_verified(&parent).is_err());
        assert!(plan.open_bucket(&parent).unwrap().is_none());
        fs::remove_dir(temp.path().join(TREE)).unwrap();
        fs::rename(temp.path().join("original"), temp.path().join(TREE)).unwrap();

        let mut plan = preflight(&parent, ID, &[backup(Some(identity))]).unwrap();
        plan.move_verified(&parent).unwrap();
        let bucket = plan.open_bucket(&parent).unwrap().unwrap();
        let retired = entry_name(&slot_key(&backup(None)), identity);
        fs::rename(
            bucket.stable_path().unwrap().join(&retired),
            temp.path().join("verified"),
        )
        .unwrap();
        bucket.mkdir_at(&retired, 0o700).unwrap();
        bucket
            .write_atomic(&format!("{retired}/sentinel"), b"keep", 0o600)
            .unwrap();
        assert!(plan.sweep(&parent).is_err());
        assert!(preflight(&parent, ID, &[backup(None)]).is_err());
        assert_eq!(
            bucket
                .read_file(&format!("{retired}/sentinel"), 10)
                .unwrap(),
            b"keep"
        );
        assert_eq!(
            fs::read(temp.path().join("verified/nested/b")).unwrap(),
            b"b"
        );
    }

    #[test]
    fn self_encoded_retired_inode_does_not_match_the_sealed_original() {
        let (temp, parent) = setup();
        let original = tree(&parent);
        let mut plan = preflight(&parent, ID, &[backup(Some(original))]).unwrap();
        let seals = capture_seals([&plan]).unwrap();
        plan.move_verified(&parent).unwrap();
        let bucket = plan.open_bucket(&parent).unwrap().unwrap();
        let key = slot_key(&backup(None));
        fs::rename(
            bucket
                .stable_path()
                .unwrap()
                .join(entry_name(&key, original)),
            temp.path().join("verified"),
        )
        .unwrap();
        bucket.mkdir_at("foreign", 0o700).unwrap();
        bucket
            .write_atomic("foreign/sentinel", b"independent", 0o600)
            .unwrap();
        let foreign = bucket.open_dir("foreign").unwrap().identity();
        let forged = entry_name(&key, foreign);
        bucket.rename_exclusive("foreign", &forged).unwrap();

        let reopened = preflight(&parent, ID, &[backup(None)]).unwrap();
        assert!(capture_seals([&reopened]).is_err());
        assert!(matches!(
            require_seals([&reopened], &seals),
            Err(FsafeError::IdentityChanged)
        ));
        assert_eq!(
            bucket.read_file(&format!("{forged}/sentinel"), 32).unwrap(),
            b"independent"
        );
        assert_eq!(
            fs::read(temp.path().join("verified/nested/b")).unwrap(),
            b"b"
        );
    }

    #[test]
    fn preflight_rejects_unknown_children_and_unsafe_topology_before_mutation() {
        let (temp, parent) = setup();
        let identity = tree(&parent);
        parent.write_atomic(FILE, b"lock", 0o600).unwrap();
        let file = parent.stat_at(FILE).unwrap().info.identity;
        let artifacts = [backup(Some(identity)), stage(Some(file))];
        let bucket_name = format!("{BUCKET_PREFIX}{ID}");
        parent.mkdir_at(&bucket_name, 0o700).unwrap();
        let bucket = parent.open_dir(&bucket_name).unwrap();
        let unknown = Artifact {
            role: Role::Discard,
            ..backup(None)
        };
        let bogus = entry_name(&slot_key(&unknown), identity);
        bucket.mkdir_at(&bogus, 0o700).unwrap();
        assert!(preflight(&parent, ID, &artifacts).is_err());
        assert!(bucket.stat_at(&bogus).is_ok());
        assert_eq!(parent.stat_at(FILE).unwrap().info.identity, file);
        assert_eq!(parent.stat_at(TREE).unwrap().info.identity, identity);
        bucket.remove_sealed_tree(&bogus).unwrap();

        symlink(
            temp.path().join(FILE),
            temp.path().join(TREE).join("outside"),
        )
        .unwrap();
        assert!(matches!(
            preflight(&parent, ID, &artifacts),
            Err(FsafeError::Symlink)
        ));
        fs::remove_file(temp.path().join(TREE).join("outside")).unwrap();
        fs::set_permissions(
            temp.path().join(&bucket_name),
            fs::Permissions::from_mode(0o755),
        )
        .unwrap();
        assert!(matches!(
            preflight(&parent, ID, &artifacts),
            Err(FsafeError::PermissiveMode)
        ));
        assert_eq!(parent.read_file(FILE, 10).unwrap(), b"lock");
    }

    #[test]
    fn substituted_bucket_and_unrelated_artifact_are_not_swept() {
        let (temp, parent) = setup();
        let identity = tree(&parent);
        let mut plan = preflight(&parent, ID, &[backup(Some(identity))]).unwrap();
        plan.move_verified(&parent).unwrap();
        let path = temp.path().join(format!("{BUCKET_PREFIX}{ID}"));
        fs::rename(&path, temp.path().join("moved")).unwrap();
        parent
            .mkdir_at(&format!("{BUCKET_PREFIX}{ID}"), 0o700)
            .unwrap();
        fs::write(path.join("unrelated"), b"keep").unwrap();
        assert!(plan.sweep(&parent).is_err());
        assert!(preflight(&parent, ID, &[backup(None)]).is_err());
        assert_eq!(fs::read(path.join("unrelated")).unwrap(), b"keep");
        assert_eq!(fs::read_dir(temp.path().join("moved")).unwrap().count(), 1);
    }
}
