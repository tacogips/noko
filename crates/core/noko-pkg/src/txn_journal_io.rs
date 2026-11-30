//! Private staging and atomic publication of the package transaction journal.
//!
//! The caller must validate any existing authoritative journal before calling
//! `sweep`; orphan bytes are never interpreted as an authoritative record.
use crate::checked_file::CheckedFile;
use crate::store_lock::{StoreGuard, StoreLockError};
use noko_fsafe::{FileInfo, FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::io::{self, Read as _};

const JOURNAL: &str = ".pkg-txn.json";
const STAGE: &str = ".pkg-txn-stage-";
const PREPARED: &str = ".pkg-txn-prepared-";
const CONTENT: &str = "journal";
const MAX_JOURNAL_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub(crate) enum JournalIoError {
    #[error(transparent)]
    Lock(#[from] StoreLockError),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error("unsafe package journal artifact")]
    Unsafe,
}

fn checked_guard(guard: &StoreGuard) -> Result<&Root, JournalIoError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let root = guard.root();
    root.require_identity()?;
    let info = root.stat_at("")?.info;
    if info.kind != FileKind::Directory
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o022 != 0
    {
        return Err(JournalIoError::Unsafe);
    }
    Ok(root)
}

fn safe(info: FileInfo, dir: bool) -> Result<(), JournalIoError> {
    let expected = if dir {
        FileKind::Directory
    } else {
        FileKind::Regular
    };
    if info.kind != expected
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o7777 != if dir { 0o700 } else { 0o600 }
        || (!dir && info.nlink != 1)
    {
        return Err(JournalIoError::Unsafe);
    }
    Ok(())
}

fn optional(root: &Root, path: &str) -> Result<Option<FileInfo>, JournalIoError> {
    match root.stat_at(path) {
        Ok(stat) => Ok(Some(stat.info)),
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn canonical(name: &str, prefix: &str) -> bool {
    name.strip_prefix(prefix)
        .and_then(|s| uuid::Uuid::parse_str(s).ok().map(|id| (s, id)))
        .is_some_and(|(s, id)| id.to_string() == s)
}

fn stage_checked(root: &Root, name: &str) -> Result<Root, JournalIoError> {
    let info = root.stat_at(name)?.info;
    safe(info, true)?;
    let stage = root.open_dir(name)?;
    if stage.identity() != info.identity {
        return Err(JournalIoError::Unsafe);
    }
    Ok(stage)
}

fn check_stage_contents(stage: &Root) -> Result<Vec<String>, JournalIoError> {
    let names = stage.names_at("")?;
    for name in &names {
        if name != CONTENT && !canonical(name, ".noko-") {
            return Err(JournalIoError::Unsafe);
        }
        safe(stage.stat_at(name)?.info, false)?;
    }
    Ok(names)
}

/// Persist bytes with a single atomic publication point while retaining the guard.
pub(crate) fn persist(guard: &StoreGuard, bytes: &[u8]) -> Result<(), JournalIoError> {
    let root = checked_guard(guard)?;
    if let Some(info) = optional(root, JOURNAL)? {
        safe(info, false)?;
    }
    let id = uuid::Uuid::new_v4();
    let stage_name = format!("{STAGE}{id}");
    let prepared = format!("{PREPARED}{id}");
    root.mkdir_at(&stage_name, 0o700)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    let stage = stage_checked(root, &stage_name)?;
    stage.write_atomic(CONTENT, bytes, 0o600)?;
    safe(stage.stat_at(CONTENT)?.info, false)?;
    stage.sync_dir(SyncMode::StandardFsync)?;
    checked_guard(guard)?;
    if stage_checked(root, &stage_name)?.identity() != stage.identity() {
        return Err(JournalIoError::Unsafe);
    }
    root.rename_exclusive(&format!("{stage_name}/{CONTENT}"), &prepared)?;
    stage.sync_dir(SyncMode::StandardFsync)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    checked_guard(guard)?;
    safe(root.stat_at(&prepared)?.info, false)?;
    if let Some(info) = optional(root, JOURNAL)? {
        safe(info, false)?;
    }
    root.rename_at(&prepared, JOURNAL)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    // Remove only the empty, pinned directory created above.
    if stage_checked(root, &stage_name)?.identity() != stage.identity()
        || !stage.names_at("")?.is_empty()
    {
        return Err(JournalIoError::Unsafe);
    }
    root.remove_sealed_tree(&stage_name)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}

/// Remove only recognized, validated journal staging artifacts.
/// The integrating engine must first parse and validate any authoritative journal.
pub(crate) fn sweep(guard: &StoreGuard) -> Result<(), JournalIoError> {
    let root = checked_guard(guard)?;
    if let Some(info) = optional(root, JOURNAL)? {
        safe(info, false)?;
    }
    let mut stages = Vec::new();
    let mut prepared = Vec::new();
    for name in root.names_at("")? {
        if canonical(&name, STAGE) {
            let stage = stage_checked(root, &name)?;
            let entries = check_stage_contents(&stage)?;
            stages.push((name, stage, entries));
        } else if canonical(&name, PREPARED) {
            safe(root.stat_at(&name)?.info, false)?;
            prepared.push(name);
        }
    }
    // Preflight all candidates before mutating any of them.
    for (name, stage, entries) in stages {
        checked_guard(guard)?;
        if stage_checked(root, &name)?.identity() != stage.identity()
            || check_stage_contents(&stage)? != entries
        {
            return Err(JournalIoError::Unsafe);
        }
        for entry in entries {
            stage.unlink_at(&entry)?;
        }
        stage.sync_dir(SyncMode::StandardFsync)?;
        if stage_checked(root, &name)?.identity() != stage.identity()
            || !stage.names_at("")?.is_empty()
        {
            return Err(JournalIoError::Unsafe);
        }
        root.remove_sealed_tree(&name)?;
    }
    for name in prepared {
        checked_guard(guard)?;
        safe(root.stat_at(&name)?.info, false)?;
        root.unlink_at(&name)?;
    }
    root.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum PreparingSource {
    Prepared {
        name: String,
        stat: StatInfo,
    },
    Staged {
        stage_name: String,
        stage_identity: Identity,
        stat: StatInfo,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PreparingCandidate {
    pub(crate) source: PreparingSource,
    pub(crate) bytes: Vec<u8>,
}

fn read_checked_journal(parent: &Root, leaf: &str) -> Result<(StatInfo, Vec<u8>), JournalIoError> {
    if !parent.names_at("")?.iter().any(|name| name == leaf) {
        return Err(JournalIoError::Unsafe);
    }
    let stat = parent.stat_at(leaf)?;
    safe(stat.info, false)?;
    if stat.info.size > MAX_JOURNAL_BYTES {
        return Err(JournalIoError::Unsafe);
    }
    let mut checked = CheckedFile::open(parent, leaf, stat)?;
    let mut bytes = Vec::with_capacity(checked.size() as usize);
    (&mut checked.file)
        .take(MAX_JOURNAL_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|source| FsafeError::Io {
            op: "read preparing journal",
            path: leaf.to_owned(),
            source,
        })?;
    checked.verify(parent, leaf)?;
    if bytes.len() as u64 != checked.size() {
        return Err(JournalIoError::Unsafe);
    }
    Ok((stat, bytes))
}

/// Inspect a single canonical preparing journal candidate when `.pkg-txn.json` is absent.
/// Returns `Ok(None)` if no preparing journal file exists (including an empty stage dir).
/// Fails closed on ambiguous, non-canonical, or unsafe journal temp topologies.
pub(crate) fn inspect_preparing_candidate(
    guard: &StoreGuard,
) -> Result<Option<PreparingCandidate>, JournalIoError> {
    let root = checked_guard(guard)?;
    if optional(root, JOURNAL)?.is_some() {
        return Err(JournalIoError::Unsafe);
    }
    let mut prepared = Vec::new();
    let mut stages = Vec::new();
    for name in root.names_at("")? {
        let lower = name.to_ascii_lowercase();
        if lower == JOURNAL {
            return Err(JournalIoError::Unsafe);
        }
        if lower.starts_with(PREPARED) {
            if !canonical(&name, PREPARED) {
                return Err(JournalIoError::Unsafe);
            }
            prepared.push(name);
        } else if lower.starts_with(STAGE) {
            if !canonical(&name, STAGE) {
                return Err(JournalIoError::Unsafe);
            }
            stages.push(name);
        }
    }
    match (prepared.as_slice(), stages.as_slice()) {
        ([], []) => Ok(None),
        ([prep_name], []) => {
            let (stat, bytes) = read_checked_journal(root, prep_name)?;
            Ok(Some(PreparingCandidate {
                source: PreparingSource::Prepared {
                    name: prep_name.clone(),
                    stat,
                },
                bytes,
            }))
        }
        ([prep_name], [stage_name]) => {
            let Some(id) = prep_name.strip_prefix(PREPARED) else {
                return Err(JournalIoError::Unsafe);
            };
            if stage_name.strip_prefix(STAGE) != Some(id) {
                return Err(JournalIoError::Unsafe);
            }
            let stage = stage_checked(root, stage_name)?;
            if !stage.names_at("")?.is_empty() {
                return Err(JournalIoError::Unsafe);
            }
            let (stat, bytes) = read_checked_journal(root, prep_name)?;
            Ok(Some(PreparingCandidate {
                source: PreparingSource::Prepared {
                    name: prep_name.clone(),
                    stat,
                },
                bytes,
            }))
        }
        ([], [stage_name]) => {
            let stage = stage_checked(root, stage_name)?;
            let entries = check_stage_contents(&stage)?;
            if !entries.iter().any(|entry| entry == CONTENT) {
                return Ok(None);
            }
            let (stat, bytes) = read_checked_journal(&stage, CONTENT)?;
            Ok(Some(PreparingCandidate {
                source: PreparingSource::Staged {
                    stage_name: stage_name.clone(),
                    stage_identity: stage.identity(),
                    stat,
                },
                bytes,
            }))
        }
        _ => Err(JournalIoError::Unsafe),
    }
}

/// Re-verify that the inspected preparing candidate is still the exact, unmodified
/// backing file and that `.pkg-txn.json` is still absent.
pub(crate) fn verify_preparing_candidate(
    guard: &StoreGuard,
    candidate: &PreparingCandidate,
) -> Result<(), JournalIoError> {
    let current = inspect_preparing_candidate(guard)?;
    if current.as_ref() != Some(candidate) {
        return Err(JournalIoError::Unsafe);
    }
    Ok(())
}

/// Atomically promote a previously verified preparing journal candidate into `.pkg-txn.json`
/// without overwriting any existing journal.
pub(crate) fn promote_preparing_candidate(
    guard: &StoreGuard,
    candidate: &PreparingCandidate,
) -> Result<(), JournalIoError> {
    verify_preparing_candidate(guard, candidate)?;
    let root = checked_guard(guard)?;
    let expected_identity = match &candidate.source {
        PreparingSource::Prepared { name, stat } => {
            root.rename_exclusive(name, JOURNAL)?;
            stat.info.identity
        }
        PreparingSource::Staged {
            stage_name,
            stage_identity,
            stat,
        } => {
            if stage_checked(root, stage_name)?.identity() != *stage_identity {
                return Err(JournalIoError::Unsafe);
            }
            root.rename_exclusive(&format!("{stage_name}/{CONTENT}"), JOURNAL)?;
            stat.info.identity
        }
    };
    root.sync_dir(SyncMode::FullBarrier)?;
    let (promoted_stat, promoted_bytes) = read_checked_journal(root, JOURNAL)?;
    if promoted_stat.info.identity != expected_identity || promoted_bytes != candidate.bytes {
        return Err(JournalIoError::Unsafe);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    fn setup() -> (tempfile::TempDir, StoreGuard) {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let guard = StoreGuard::exclusive(root).unwrap();
        (dir, guard)
    }

    #[test]
    fn replaces_authority_and_preserves_unrelated_generic_files() {
        let (dir, guard) = setup();
        let unrelated = format!(".noko-{}", uuid::Uuid::new_v4());
        std::fs::write(dir.path().join(&unrelated), b"keep").unwrap();
        persist(&guard, b"first").unwrap();
        persist(&guard, b"second").unwrap();
        sweep(&guard).unwrap();
        assert_eq!(std::fs::read(dir.path().join(JOURNAL)).unwrap(), b"second");
        assert_eq!(std::fs::read(dir.path().join(unrelated)).unwrap(), b"keep");
    }

    #[test]
    fn corrupt_orphans_are_removed_but_unsafe_topology_is_refused() {
        let (dir, guard) = setup();
        let stage = format!("{STAGE}{}", uuid::Uuid::new_v4());
        std::fs::create_dir(dir.path().join(&stage)).unwrap();
        std::fs::set_permissions(
            dir.path().join(&stage),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        let content = dir.path().join(&stage).join(CONTENT);
        std::fs::write(&content, b"corrupt").unwrap();
        std::fs::set_permissions(&content, std::fs::Permissions::from_mode(0o600)).unwrap();
        sweep(&guard).unwrap();
        assert!(!dir.path().join(&stage).exists());
        symlink(
            "missing",
            dir.path()
                .join(format!("{PREPARED}{}", uuid::Uuid::new_v4())),
        )
        .unwrap();
        assert!(sweep(&guard).is_err());
    }

    #[test]
    fn interrupted_publication_preserves_old_or_new_authority() {
        use noko_fsafe::{FaultHooks, FaultPoint};
        use std::sync::Arc;

        struct FailAt(FaultPoint);
        impl FaultHooks for FailAt {
            fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
                let matched = match point {
                    FaultPoint::BeforeRename => path.starts_with(PREPARED),
                    FaultPoint::AfterRename => path == JOURNAL,
                    _ => false,
                };
                if point == self.0 && matched {
                    return Err(FsafeError::FaultInjected(point, path.into()));
                }
                Ok(())
            }
        }

        for (point, expected) in [
            (FaultPoint::BeforeRename, b"old".as_slice()),
            (FaultPoint::AfterRename, b"new".as_slice()),
        ] {
            let (dir, guard) = setup();
            persist(&guard, b"old").unwrap();
            drop(guard);
            let path = dir.path().canonicalize().unwrap();
            let root = Root::open(&path, true, Some(Arc::new(FailAt(point)))).unwrap();
            let guard = StoreGuard::exclusive(root).unwrap();
            assert!(persist(&guard, b"new").is_err());
            assert_eq!(std::fs::read(path.join(JOURNAL)).unwrap(), expected);
            drop(guard);
            let guard = StoreGuard::exclusive(Root::open(&path, true, None).unwrap()).unwrap();
            sweep(&guard).unwrap();
            assert_eq!(std::fs::read(path.join(JOURNAL)).unwrap(), expected);
            assert!(
                guard
                    .root()
                    .names_at("")
                    .unwrap()
                    .iter()
                    .all(|name| !canonical(name, STAGE) && !canonical(name, PREPARED))
            );
        }
    }

    #[test]
    fn shared_guard_and_symlink_authority_fail_closed() {
        let (dir, guard) = setup();
        symlink("missing", dir.path().join(JOURNAL)).unwrap();
        assert!(persist(&guard, b"new").is_err());
        std::fs::remove_file(dir.path().join(JOURNAL)).unwrap();
        drop(guard);
        let shared = StoreGuard::shared(
            Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap(),
        )
        .unwrap();
        assert!(persist(&shared, b"new").is_err());
        assert!(sweep(&shared).is_err());
    }
}
