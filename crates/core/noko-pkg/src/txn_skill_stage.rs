//! Transfer verified pre-journal files and trees to their actual stage volumes.

use crate::{
    archive::{MAX_ENTRIES, MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES},
    checked_file::{CheckedFile, same_file},
    pkgtxn::TargetKind,
    txn_target_digest::{TargetDigestError, observe_target},
    txn_target_layout::{TargetLayout, TargetLayoutError},
};
use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::{
    fs::{File, OpenOptions, Permissions},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
};

pub(crate) const TEMP_PREFIX: &str = ".noko-target-transfer-";
const MAX_DEPTH: usize = 128;
const MAX_PATH_BYTES: usize = 4096;
const MAX_PATH_INVENTORY_BYTES: usize = 64 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub(crate) enum SkillStageError {
    #[error("staged input does not match its authorized source or target")]
    Mismatch,
    #[error(transparent)]
    Layout(#[from] TargetLayoutError),
    #[error(transparent)]
    Digest(#[from] TargetDigestError),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error("target staging I/O: {0}")]
    Io(#[from] io::Error),
    #[error("persist target staging ownership: {0}")]
    Checkpoint(Box<crate::store_txn::TransactionError>),
    #[error("target staging failed: {original}; cleanup: {cleanup}")]
    Cleanup {
        original: Box<SkillStageError>,
        cleanup: FsafeError,
    },
}

/// Stage an authorized package, receipt or skill without modifying source or live.
/// The caller holds the exclusive store guard and supplies the verified digest.
#[cfg(test)]
fn transfer(
    source: &Root,
    relative: &str,
    kind: FileKind,
    expected_digest: &str,
    target: &TargetLayout,
) -> Result<Identity, SkillStageError> {
    transfer_checked(source, relative, kind, expected_digest, target, || Ok(()))
}

pub(crate) fn transfer_registered(
    source: &Root,
    relative: &str,
    kind: FileKind,
    expected_digest: &str,
    target: &TargetLayout,
    register: impl FnOnce(&str, Identity) -> Result<(), crate::store_txn::TransactionError>,
) -> Result<Identity, SkillStageError> {
    transfer_owned(
        source,
        relative,
        kind,
        expected_digest,
        target,
        |scratch, inode| {
            register(scratch, inode).map_err(|error| SkillStageError::Checkpoint(Box::new(error)))
        },
        || Ok(()),
    )
}

#[cfg(test)]
fn transfer_checked(
    source: &Root,
    relative: &str,
    kind: FileKind,
    expected_digest: &str,
    target: &TargetLayout,
    captured: impl FnOnce() -> Result<(), SkillStageError>,
) -> Result<Identity, SkillStageError> {
    transfer_owned(
        source,
        relative,
        kind,
        expected_digest,
        target,
        |_, _| Ok(()),
        captured,
    )
}

fn transfer_owned(
    source: &Root,
    relative: &str,
    kind: FileKind,
    expected_digest: &str,
    target: &TargetLayout,
    register: impl FnOnce(&str, Identity) -> Result<(), SkillStageError>,
    captured: impl FnOnce() -> Result<(), SkillStageError>,
) -> Result<Identity, SkillStageError> {
    let (from_dir, from_leaf) = noko_fsafe::split_leaf(relative)?;
    if !matches!(kind, FileKind::Regular | FileKind::Directory) || kind != target.kind {
        return Err(SkillStageError::Mismatch);
    }
    target.require_current_parent()?;
    check_target_parent(&target.parent)?;
    let source_path = source.stable_path()?;
    if target.parent_path.starts_with(source_path.join(relative)) {
        return Err(SkillStageError::Mismatch);
    }
    let from = source.open_dir(&from_dir)?;
    require_private(&from)?;
    let expected = from.stat_at(&from_leaf)?;
    if expected.info.kind != kind
        || expected.info.uid != noko_fsafe::current_euid()
        || expected.info.identity.dev != source.identity().dev
        || (target.target_kind() == TargetKind::Receipt && expected.info.mode & 0o077 != 0)
    {
        return Err(SkillStageError::Mismatch);
    }
    let verify_source = || -> Result<(), SkillStageError> {
        source.require_identity()?;
        if source.stable_path()? != source_path
            || Root::open(&source_path, true, None)?.identity() != source.identity()
            || source.open_dir(&from_dir)?.identity() != from.identity()
            || from.stat_at(&from_leaf)? != expected
            || observe_target(source, relative)?.as_deref() != Some(expected_digest)
            || from.stat_at(&from_leaf)? != expected
        {
            return Err(SkillStageError::Mismatch);
        }
        Ok(())
    };
    verify_source()?;
    check_absent(&target.parent, &target.stage)?;
    let parent = &target.parent;
    let scratch = format!("{TEMP_PREFIX}{}", uuid::Uuid::new_v4());
    let mut owned_leaf = scratch.as_str();
    let mut owned_inode = None;
    let result = (|| {
        target.require_current_parent()?;
        let mut budget = Budget::default();
        let identity = if kind == FileKind::Directory {
            parent.mkdir_at(&scratch, 0o700)?;
            let dir = bind_directory(parent, &scratch, parent.stat_at(&scratch)?)?;
            owned_inode = Some(dir.identity());
            require_private(&dir)?;
            parent.sync_dir(SyncMode::FullBarrier)?;
            register(&scratch, dir.identity())?;
            budget.copy_directory(&from, &from_leaf, expected, &dir, 0, 0)?;
            dir.identity()
        } else {
            let (mut output, stat) = create_file(parent, &scratch)?;
            owned_inode = Some(stat.info.identity);
            parent.sync_dir(SyncMode::FullBarrier)?;
            register(&scratch, stat.info.identity)?;
            budget.push(0, expected.info.size, 0)?;
            copy_file(&from, &from_leaf, expected, &mut output)?;
            if !same_file(&output.metadata()?, parent.stat_at(&scratch)?) {
                return Err(FsafeError::IdentityChanged.into());
            }
            stat.info.identity
        };
        let after_copy = parent.stat_at(&scratch)?;
        if after_copy.info.identity != identity
            || observe_target(parent, &scratch)?.as_deref() != Some(expected_digest)
        {
            return Err(SkillStageError::Mismatch);
        }
        parent.sync_tree(&scratch, SyncMode::FullBarrier)?;
        captured()?;
        verify_source()?;
        target.require_current_parent()?;
        check_absent(parent, &target.stage)?;
        if parent.stat_at(&scratch)? != after_copy {
            return Err(FsafeError::IdentityChanged.into());
        }
        // These two names are literal siblings. Only the pinned parent is
        // duplicated by the exclusive rename; no child directory is reopened.
        parent.rename_exclusive(&scratch, &target.stage)?;
        owned_leaf = &target.stage;
        target.require_current_parent()?;
        if parent.stat_at(&target.stage)? != after_copy
            || observe_target(parent, &target.stage)?.as_deref() != Some(expected_digest)
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        parent.sync_dir(SyncMode::FullBarrier)?;
        target.require_current_parent()?;
        if parent.stat_at(&target.stage)? != after_copy {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(identity)
    })();
    cleanup_after_transfer(parent, owned_leaf, owned_inode, result)
}

/// Publish verified in-memory receipt bytes without an intermediate source tree.
pub(crate) fn transfer_receipt(
    bytes: &[u8],
    expected_digest: &str,
    target: &TargetLayout,
    register: impl FnOnce(&str, Identity) -> Result<(), crate::store_txn::TransactionError>,
) -> Result<Identity, SkillStageError> {
    if target.target_kind() != TargetKind::Receipt
        || target.kind != FileKind::Regular
        || crate::pkgtxn::digest(bytes) != expected_digest
    {
        return Err(SkillStageError::Mismatch);
    }
    target.require_current_parent()?;
    let parent = &target.parent;
    check_target_parent(parent)?;
    check_absent(parent, &target.stage)?;
    let scratch = format!("{TEMP_PREFIX}{}", uuid::Uuid::new_v4());
    let (mut output, initial) = create_file(parent, &scratch)?;
    let identity = initial.info.identity;
    let mut owned_leaf = scratch.as_str();
    let result = (|| {
        parent.sync_dir(SyncMode::FullBarrier)?;
        register(&scratch, identity)
            .map_err(|error| SkillStageError::Checkpoint(Box::new(error)))?;
        Budget::default().push(0, bytes.len() as u64, 0)?;
        output.write_all(bytes)?;
        let before_rename = parent.stat_at(&scratch)?;
        if !same_file(&output.metadata()?, before_rename)
            || before_rename.info.identity != identity
            || observe_target(parent, &scratch)?.as_deref() != Some(expected_digest)
        {
            return Err(SkillStageError::Mismatch);
        }
        parent.sync_tree(&scratch, SyncMode::FullBarrier)?;
        target.require_current_parent()?;
        check_absent(parent, &target.stage)?;
        if parent.stat_at(&scratch)? != before_rename {
            return Err(FsafeError::IdentityChanged.into());
        }
        parent.rename_exclusive(&scratch, &target.stage)?;
        owned_leaf = &target.stage;
        target.require_current_parent()?;
        if parent.stat_at(owned_leaf)? != before_rename
            || observe_target(parent, owned_leaf)?.as_deref() != Some(expected_digest)
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        parent.sync_dir(SyncMode::FullBarrier)?;
        target.require_current_parent()?;
        if parent.stat_at(owned_leaf)? != before_rename {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(identity)
    })();
    cleanup_after_transfer(parent, owned_leaf, Some(identity), result)
}

fn cleanup_after_transfer(
    parent: &Root,
    owned_leaf: &str,
    owned_inode: Option<Identity>,
    result: Result<Identity, SkillStageError>,
) -> Result<Identity, SkillStageError> {
    match (result, owned_inode) {
        (Err(original), Some(identity)) => match discard_owned(parent, owned_leaf, identity) {
            Ok(()) => Err(original),
            Err(cleanup) => Err(SkillStageError::Cleanup {
                original: Box::new(original),
                cleanup,
            }),
        },
        (result, _) => result,
    }
}

fn discard_owned(parent: &Root, leaf: &str, identity: Identity) -> Result<(), FsafeError> {
    parent.require_identity()?;
    if parent.stat_at(leaf)?.info.identity != identity
        || !parent.names_at("")?.iter().any(|name| name == leaf)
    {
        return Err(FsafeError::IdentityChanged);
    }
    parent.remove_sealed_tree(leaf)?;
    parent.sync_dir(SyncMode::FullBarrier)
}

fn check_absent(parent: &Root, name: &str) -> Result<(), FsafeError> {
    match parent.stat_at(name) {
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
        Ok(_) => Err(FsafeError::AlreadyExists),
    }
}

fn bind_directory(parent: &Root, name: &str, expected: StatInfo) -> Result<Root, FsafeError> {
    let opened = parent.open_dir(name)?;
    if opened.stat_at("")? != expected {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(opened)
}

fn directory_file(root: &Root) -> Result<File, FsafeError> {
    let stat = root.stat_at("")?.info;
    let path = root.stable_path()?;
    let flags =
        rustix::fs::OFlags::DIRECTORY | rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(flags.bits() as i32)
        .open(&path)
        .and_then(|file| {
            let actual = file.metadata()?;
            if !actual.is_dir()
                || actual.ino() != stat.identity.ino
                || actual.dev() != stat.identity.dev
                || actual.uid() != stat.uid
                || actual.mode() != stat.mode
            {
                return Err(io::Error::other("skill directory changed"));
            }
            Ok(file)
        })
        .map_err(|source| FsafeError::Io {
            op: "open checked skill directory",
            path: path.display().to_string(),
            source,
        })?;
    Ok(file)
}

fn require_private(root: &Root) -> Result<(), FsafeError> {
    let info = root.stat_at("")?.info;
    if info.mode & 0o077 != 0
        || info.uid != noko_fsafe::current_euid()
        || noko_fsafe::has_extended_acl(&directory_file(root)?)?
    {
        return Err(FsafeError::PermissiveMode);
    }
    Ok(())
}

fn check_target_parent(root: &Root) -> Result<(), FsafeError> {
    let info = root.stat_at("")?.info;
    let owner = info.uid == noko_fsafe::current_euid() || info.uid == 0;
    if !owner
        || (info.mode & 0o022 != 0 && info.mode & 0o1000 == 0)
        || !noko_fsafe::staging_parent_acl_safe(&directory_file(root)?)?
    {
        return Err(FsafeError::PermissiveMode);
    }
    Ok(())
}

#[derive(Default)]
struct Budget {
    entries: usize,
    bytes: u64,
    paths: usize,
}

impl Budget {
    fn push(&mut self, path_len: usize, size: u64, depth: usize) -> Result<(), FsafeError> {
        self.entries += usize::from(depth != 0);
        self.paths += path_len;
        self.bytes = self.bytes.checked_add(size).ok_or(FsafeError::TooLarge)?;
        if self.entries > MAX_ENTRIES
            || size > MAX_ENTRY_BYTES
            || self.bytes > MAX_EXPANDED_BYTES
            || path_len > MAX_PATH_BYTES
            || self.paths > MAX_PATH_INVENTORY_BYTES
            || depth > MAX_DEPTH
        {
            return Err(FsafeError::TooLarge);
        }
        Ok(())
    }

    fn copy(
        &mut self,
        from: &Root,
        leaf: &str,
        to: &Root,
        name: &str,
        depth: usize,
        path_len: usize,
    ) -> Result<(), SkillStageError> {
        let stat = from.stat_at(leaf)?;
        let info = stat.info;
        let kind = info.kind;
        if info.identity.dev != from.identity().dev || info.uid != noko_fsafe::current_euid() {
            return Err(SkillStageError::Mismatch);
        }
        self.push(
            path_len,
            if kind == FileKind::Regular {
                info.size
            } else {
                0
            },
            depth,
        )?;
        match kind {
            FileKind::Regular if info.nlink == 1 => {
                let (mut output, _) = create_file(to, name)?;
                copy_file(from, leaf, stat, &mut output)?;
                if !same_file(&output.metadata()?, to.stat_at(name)?) {
                    return Err(FsafeError::IdentityChanged.into());
                }
            }
            FileKind::Regular => return Err(FsafeError::HardLinked.into()),
            FileKind::Symlink => return Err(FsafeError::Symlink.into()),
            FileKind::Special => return Err(FsafeError::SpecialFile.into()),
            FileKind::Directory => {
                to.mkdir_at(name, 0o700)?;
                let directory = bind_directory(to, name, to.stat_at(name)?)?;
                self.copy_directory(from, leaf, stat, &directory, depth, path_len)?;
            }
        }
        if from.stat_at(leaf)? != stat {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }

    fn copy_directory(
        &mut self,
        parent: &Root,
        leaf: &str,
        stat: StatInfo,
        target: &Root,
        depth: usize,
        path_len: usize,
    ) -> Result<(), SkillStageError> {
        let from = bind_directory(parent, leaf, stat)?;
        for child in from.names_at("")? {
            let child_len = path_len + usize::from(path_len != 0) + child.len();
            self.copy(&from, &child, target, &child, depth + 1, child_len)?;
        }
        if from.stat_at("")? != stat || parent.stat_at(leaf)? != stat {
            return Err(FsafeError::IdentityChanged.into());
        }
        directory_file(target)?.set_permissions(Permissions::from_mode(stat.info.mode & 0o7777))?;
        Ok(())
    }
}

fn create_file(to: &Root, name: &str) -> Result<(File, StatInfo), SkillStageError> {
    to.require_identity()?;
    let flags = rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
    let output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(flags.bits() as i32)
        .open(to.stable_path()?.join(name))?;
    let stat = to.stat_at(name)?;
    if !same_file(&output.metadata()?, stat) {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok((output, stat))
}

fn copy_file(
    from: &Root,
    leaf: &str,
    stat: StatInfo,
    output: &mut File,
) -> Result<(), SkillStageError> {
    if stat.info.nlink != 1 || stat.info.uid != noko_fsafe::current_euid() {
        return Err(SkillStageError::Mismatch);
    }
    let mut input = CheckedFile::open(from, leaf, stat)?;
    let size = input.size();
    let written = io::copy(&mut (&mut input.file).take(size), output)?;
    if written != size {
        return Err(FsafeError::IdentityChanged.into());
    }
    input.verify(from, leaf)?;
    output.set_permissions(Permissions::from_mode(stat.info.mode & 0o7777))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        pkgtxn::{Target, TargetKind},
        skills::SkillScope,
        txn_target_layout::resolve_target,
    };
    use std::{collections::HashSet, fs, os::unix::fs::symlink, path::PathBuf};

    const ID: &str = "00000000-0000-4000-8000-000000000001";

    fn layout(store: &Root, logical: &str, scope: SkillScope<'_>) -> TargetLayout {
        layout_for(store, TargetKind::Skill, logical, Some(scope))
    }

    fn layout_for(
        store: &Root,
        kind: TargetKind,
        logical: &str,
        scope: Option<SkillScope<'_>>,
    ) -> TargetLayout {
        let (parent, leaf) = logical.rsplit_once('/').unwrap();
        let namespace = match kind {
            TargetKind::Package => "pkg",
            TargetKind::Receipt => "receipt",
            TargetKind::Skill => "skill",
        };
        let target = Target {
            kind,
            live_path: logical.into(),
            backup_path: format!("{parent}/.noko-{namespace}-backup-{ID}/{leaf}"),
            before_digest: None,
            after_digest: Some(format!("sha256:{}", "a".repeat(64))),
        };
        resolve_target(
            store,
            scope,
            ID,
            &target,
            &HashSet::from([target.live_path.clone()]),
        )
        .unwrap()
    }

    struct Fixture {
        _temp: tempfile::TempDir,
        base: PathBuf,
        store: Root,
        source: Root,
    }

    fn fixture() -> Fixture {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let top = Root::open(&base, true, None).unwrap();
        top.mkdir_at("store", 0o700).unwrap();
        let store = top.open_dir("store").unwrap();
        store.mkdir_at("source", 0o700).unwrap();
        let source = store.open_dir("source").unwrap();
        Fixture {
            _temp: temp,
            base,
            store,
            source,
        }
    }

    fn digest(root: &Root, leaf: &str) -> String {
        observe_target(root, leaf).unwrap().unwrap()
    }

    fn no_transfer_slots(parent: &Root) {
        assert!(
            parent
                .names_at("")
                .unwrap()
                .iter()
                .all(|name| !name.starts_with(TEMP_PREFIX))
        );
    }

    #[test]
    fn directory_projection_stages_on_the_resolved_external_codex_parent() {
        let f = fixture();
        f.source.mkdir_at("slot", 0o700).unwrap();
        f.source.mkdir_at("slot/projection", 0o750).unwrap();
        f.source.mkdir_at("slot/projection/nested", 0o700).unwrap();
        f.source
            .write_atomic("slot/projection/nested/run", b"example", 0o750)
            .unwrap();
        let home = f.base.join("home");
        let codex = f.base.join("external/codex");
        fs::create_dir(&home).unwrap();
        fs::create_dir_all(codex.join("skills/tool")).unwrap();
        fs::write(codex.join("skills/tool/live"), b"live").unwrap();
        let target = layout(
            &f.store,
            ".txn-skill/codex/tool",
            SkillScope::User {
                home_directory: &home,
                codex_home: Some(&codex),
            },
        );
        assert_eq!(target.parent_path, codex.join("skills"));
        let raw = digest(&f.source, "slot/projection");
        let id = transfer(
            &f.source,
            "slot/projection",
            FileKind::Directory,
            &raw,
            &target,
        )
        .unwrap();
        assert_eq!(id.dev, target.parent.identity().dev);
        assert_ne!(
            id,
            f.source.stat_at("slot/projection").unwrap().info.identity
        );
        assert_eq!(
            target.parent.stat_at(&target.stage).unwrap().info.identity,
            id
        );
        assert_eq!(digest(&target.parent, &target.stage), raw);
        assert_eq!(digest(&f.source, "slot/projection"), raw);
        assert_eq!(target.parent.read_file("tool/live", 10).unwrap(), b"live");
        let item = format!("{}/nested/run", target.stage);
        assert_eq!(
            target.parent.stat_at(&item).unwrap().info.mode & 0o7777,
            0o750
        );
        no_transfer_slots(&target.parent);
    }

    #[test]
    fn file_projection_preserves_live_and_existing_sibling_without_overwrite() {
        let f = fixture();
        f.source
            .write_atomic("prepared", b"new projection", 0o640)
            .unwrap();
        let work = f.base.join("project");
        fs::create_dir_all(work.join(".cursor/rules")).unwrap();
        let target = layout(
            &f.store,
            ".txn-skill/cursor/tool",
            SkillScope::Project {
                working_directory: &work,
            },
        );
        assert_eq!(target.live, "tool.mdc");
        assert!(noko_fsafe::valid_component(target.stage.as_bytes()));
        target
            .parent
            .write_atomic("another.mdc", b"unrelated", 0o600)
            .unwrap();
        target
            .parent
            .write_atomic(&target.live, b"live", 0o600)
            .unwrap();
        let raw = digest(&f.source, "prepared");
        let id = transfer(&f.source, "prepared", FileKind::Regular, &raw, &target).unwrap();
        assert_eq!(
            target.parent.read_file(&target.stage, 30).unwrap(),
            b"new projection"
        );
        assert_eq!(
            target.parent.stat_at(&target.stage).unwrap().info.mode & 0o777,
            0o640
        );
        assert!(matches!(
            transfer(&f.source, "prepared", FileKind::Regular, &raw, &target),
            Err(SkillStageError::Filesystem(FsafeError::AlreadyExists))
        ));
        assert_eq!(
            target.parent.stat_at(&target.stage).unwrap().info.identity,
            id
        );
        assert_eq!(target.parent.read_file(&target.live, 10).unwrap(), b"live");
        assert_eq!(
            target.parent.read_file("another.mdc", 10).unwrap(),
            b"unrelated"
        );
        no_transfer_slots(&target.parent);
    }

    #[test]
    fn package_and_receipt_from_nested_admitted_stages_use_flat_siblings() {
        let f = fixture();
        f.store.mkdir_at("packages", 0o700).unwrap();
        f.store.mkdir_at("packages/.pkg-admissions", 0o700).unwrap();
        f.source.mkdir_at("slot", 0o700).unwrap();
        f.source.mkdir_at("slot/bundle", 0o755).unwrap();
        f.source
            .write_atomic("slot/bundle/workflow.json", b"fixture", 0o644)
            .unwrap();
        f.source
            .write_atomic("slot/receipt", b"receipt", 0o600)
            .unwrap();

        for (input, logical, target_kind, kind) in [
            (
                "slot/bundle",
                "packages/fixture",
                TargetKind::Package,
                FileKind::Directory,
            ),
            (
                "slot/receipt",
                "packages/.pkg-admissions/fixture.json",
                TargetKind::Receipt,
                FileKind::Regular,
            ),
        ] {
            let target = layout_for(&f.store, target_kind, logical, None);
            let raw = digest(&f.source, input);
            let existing = f.source.stat_at(input).unwrap();
            let id = transfer(&f.source, input, kind, &raw, &target).unwrap();
            assert!(noko_fsafe::valid_component(target.stage.as_bytes()));
            assert_eq!(
                target.parent.stat_at(&target.stage).unwrap().info.identity,
                id
            );
            assert_ne!(id, existing.info.identity);
            assert_eq!(digest(&target.parent, &target.stage), raw);
            assert_eq!(f.source.stat_at(input).unwrap(), existing);
            assert!(target.parent.stat_at(&target.live).is_err());
            no_transfer_slots(&target.parent);
        }
    }

    #[test]
    fn transfer_rejects_invalid_source_and_cleans_an_interrupted_capture() {
        let f = fixture();
        let work = f.base.join("project");
        fs::create_dir_all(work.join(".agents/skills/rules")).unwrap();
        let target = layout(
            &f.store,
            ".txn-skill/agents/rules",
            SkillScope::Project {
                working_directory: &work,
            },
        );
        f.source
            .write_atomic("prepared", b"expected", 0o600)
            .unwrap();
        f.source.write_atomic("other", b"other", 0o600).unwrap();
        let raw = digest(&f.source, "prepared");
        let wrong = digest(&f.source, "other");
        symlink("prepared", f.source.stable_path().unwrap().join("link")).unwrap();
        assert!(transfer(&f.source, "link", FileKind::Regular, &raw, &target).is_err());
        assert!(transfer(&f.source, "prepared", FileKind::Regular, &wrong, &target).is_err());
        assert!(transfer(&f.source, "prepared", FileKind::Directory, &raw, &target).is_err());
        assert!(target.parent.names_at("").unwrap().is_empty());

        let err = transfer_checked(
            &f.source,
            "prepared",
            FileKind::Regular,
            &raw,
            &target,
            || {
                assert_eq!(target.parent.names_at("")?.len(), 1);
                f.source.write_atomic("prepared", b"changed", 0o600)?;
                Ok(())
            },
        );
        assert!(matches!(err, Err(SkillStageError::Mismatch)));
        assert!(target.parent.names_at("").unwrap().is_empty());
        assert_eq!(f.source.read_file("prepared", 20).unwrap(), b"changed");
    }

    #[test]
    fn late_unrelated_stage_is_preserved_and_only_owned_scratch_is_removed() {
        let f = fixture();
        let work = f.base.join("project");
        fs::create_dir_all(work.join(".agents/skills/rules")).unwrap();
        let target = layout(
            &f.store,
            ".txn-skill/agents/rules",
            SkillScope::Project {
                working_directory: &work,
            },
        );
        f.source
            .write_atomic("prepared", b"expected", 0o600)
            .unwrap();
        let raw = digest(&f.source, "prepared");
        let stage = target.stage.clone();
        let err = transfer_checked(
            &f.source,
            "prepared",
            FileKind::Regular,
            &raw,
            &target,
            || {
                target
                    .parent
                    .write_atomic(&target.stage, b"unrelated", 0o600)?;
                Ok(())
            },
        );
        assert!(matches!(
            err,
            Err(SkillStageError::Filesystem(FsafeError::AlreadyExists))
        ));
        assert_eq!(
            target.parent.read_file(&target.stage, 30).unwrap(),
            b"unrelated"
        );
        assert!(target.parent.stat_at(&target.live).is_err());
        assert_eq!(target.parent.names_at("").unwrap(), [stage]);
    }
}
