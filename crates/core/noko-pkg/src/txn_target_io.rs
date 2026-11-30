//! Typed, exact transaction target observations and individual rename steps.
//!
//! Authorization, whole-transaction preflight, and transaction serialization are
//! the engine's responsibility. This module never removes transaction artifacts.

use crate::{
    pkgtxn::TargetKind,
    txn_target_digest::{TargetDigestError, observe_target},
    txn_target_layout::{TargetLayout, TargetLayoutError},
};
use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::io::ErrorKind;

#[derive(Debug, thiserror::Error)]
pub(crate) enum TargetIoError {
    #[error("transaction artifact differs from its expected state")]
    UnexpectedState,
    #[error("unsafe transaction artifact")]
    Unsafe,
    #[error(transparent)]
    Layout(#[from] TargetLayoutError),
    #[error(transparent)]
    Digest(#[from] TargetDigestError),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Artifact {
    Live,
    Stage,
    Backup,
    Discard,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TargetType {
    Package,
    Receipt,
    SkillDirectory,
    SkillFile,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Evidence {
    pub artifact: Artifact,
    pub digest: String,
    pub identity: Identity,
}

fn name(layout: &TargetLayout, artifact: Artifact) -> &str {
    match artifact {
        Artifact::Live => &layout.live,
        Artifact::Stage => &layout.stage,
        Artifact::Backup => &layout.backup,
        Artifact::Discard => &layout.discard,
    }
}

fn kind(target: TargetType) -> FileKind {
    match target {
        TargetType::Package | TargetType::SkillDirectory => FileKind::Directory,
        TargetType::Receipt | TargetType::SkillFile => FileKind::Regular,
    }
}

fn exact_stat(root: &Root, leaf: &str) -> Result<Option<StatInfo>, TargetIoError> {
    if !noko_fsafe::valid_component(leaf.as_bytes()) {
        return Err(TargetIoError::Unsafe);
    }
    let spelled = root.names_at("")?.iter().any(|entry| entry == leaf);
    match root.stat_at(leaf) {
        Ok(stat) if spelled => Ok(Some(stat)),
        Err(FsafeError::Io { source, .. }) if !spelled && source.kind() == ErrorKind::NotFound => {
            Ok(None)
        }
        Ok(_) => Err(TargetIoError::Unsafe),
        Err(error) => Err(error.into()),
    }
}

/// Read-only observation, including an expected absence if `expected` is None.
/// The caller must authorize the target and supply the independently known digest.
pub(crate) fn observe(
    layout: &TargetLayout,
    target: TargetType,
    artifact: Artifact,
    expected: Option<&str>,
) -> Result<Option<Evidence>, TargetIoError> {
    layout.require_current_parent()?;
    require_type(layout, target)?;
    let leaf = name(layout, artifact);
    let initial = exact_stat(&layout.parent, leaf)?;
    let digest = observe_target(&layout.parent, leaf)?;
    let final_stat = exact_stat(&layout.parent, leaf)?;
    layout.require_current_parent()?;
    if initial != final_stat {
        return Err(TargetIoError::Unsafe);
    }
    match (initial, digest, expected) {
        (None, None, None) => Ok(None),
        (Some(stat), Some(actual), Some(wanted)) if actual == wanted => {
            if stat.info.kind != kind(target)
                || stat.info.identity.dev != layout.parent.identity().dev
                || stat.info.uid != noko_fsafe::current_euid()
                || (target == TargetType::Receipt && stat.info.mode & 0o077 != 0)
            {
                return Err(TargetIoError::Unsafe);
            }
            Ok(Some(Evidence {
                artifact,
                digest: actual,
                identity: stat.info.identity,
            }))
        }
        _ => Err(TargetIoError::UnexpectedState),
    }
}

/// Read-only complete per-target state check. The caller preflights all targets
/// before invoking any mutation and retains the returned inode identities.
pub(crate) fn preflight(
    layout: &TargetLayout,
    target: TargetType,
    expected: [Option<&str>; 4],
) -> Result<[Option<Evidence>; 4], TargetIoError> {
    Ok([
        observe(layout, target, Artifact::Live, expected[0])?,
        observe(layout, target, Artifact::Stage, expected[1])?,
        observe(layout, target, Artifact::Backup, expected[2])?,
        observe(layout, target, Artifact::Discard, expected[3])?,
    ])
}

/// Perform one authorized transition under the caller's exclusive StoreGuard.
/// Both names are direct children of the pinned physical parent, so the rename
/// has no intermediate child directory to reopen. The destination remains
/// exclusive, and a detected change leaves the evidence for recovery.
pub(crate) fn transition(
    layout: &TargetLayout,
    target: TargetType,
    source: &Evidence,
    destination: Artifact,
) -> Result<Evidence, TargetIoError> {
    if !matches!(
        (source.artifact, destination),
        (Artifact::Live, Artifact::Backup)
            | (Artifact::Stage, Artifact::Live)
            | (Artifact::Live, Artifact::Discard)
            | (Artifact::Backup, Artifact::Live)
    ) {
        return Err(TargetIoError::Unsafe);
    }
    layout.require_current_parent()?;
    require_type(layout, target)?;
    let parent = &layout.parent;
    let from = name(layout, source.artifact);
    let to = name(layout, destination);
    if observe(layout, target, source.artifact, Some(&source.digest))?.as_ref() != Some(source) {
        return Err(TargetIoError::UnexpectedState);
    }
    let before = exact_stat(parent, from)?.ok_or(TargetIoError::UnexpectedState)?;
    layout.require_current_parent()?;
    if before.info.identity != source.identity
        || exact_stat(parent, from)? != Some(before)
        || exact_stat(parent, to)?.is_some()
    {
        return Err(TargetIoError::UnexpectedState);
    }
    parent.rename_exclusive(from, to)?;
    let verify_moved = || -> Result<(), TargetIoError> {
        layout.require_current_parent()?;
        if exact_stat(parent, from)?.is_some() || exact_stat(parent, to)? != Some(before) {
            return Err(TargetIoError::Unsafe);
        }
        Ok(())
    };
    verify_moved()?;
    let retained = observe(layout, target, destination, Some(&source.digest))?
        .filter(|evidence| evidence.identity == source.identity)
        .ok_or(TargetIoError::Unsafe)?;
    verify_moved()?;
    parent.sync_dir(SyncMode::StandardFsync)?;
    verify_moved()?;
    Ok(retained)
}

fn require_type(layout: &TargetLayout, target: TargetType) -> Result<(), TargetIoError> {
    let target_kind = match target {
        TargetType::Package => TargetKind::Package,
        TargetType::Receipt => TargetKind::Receipt,
        TargetType::SkillDirectory | TargetType::SkillFile => TargetKind::Skill,
    };
    if layout.kind != kind(target) || layout.target_kind() != target_kind {
        return Err(TargetIoError::Unsafe);
    }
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

    struct Fixture {
        _temp: tempfile::TempDir,
        path: PathBuf,
        store: Root,
    }

    fn setup() -> Fixture {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        root.mkdir_at("store", 0o700).unwrap();
        let store = root.open_dir("store").unwrap();
        store.mkdir_at("packages", 0o700).unwrap();
        store.mkdir_at("packages/.pkg-admissions", 0o700).unwrap();
        Fixture {
            _temp: temp,
            path,
            store,
        }
    }

    fn layout(
        f: &Fixture,
        target: TargetKind,
        logical: &str,
        scope: Option<SkillScope<'_>>,
    ) -> TargetLayout {
        let (parent, leaf) = logical.rsplit_once('/').unwrap();
        let namespace = match target {
            TargetKind::Package => "pkg",
            TargetKind::Receipt => "receipt",
            TargetKind::Skill => "skill",
        };
        let record = Target {
            kind: target,
            live_path: logical.into(),
            backup_path: format!("{parent}/.noko-{namespace}-backup-{ID}/{leaf}"),
            before_digest: None,
            after_digest: Some(format!("sha256:{}", "a".repeat(64))),
        };
        resolve_target(
            &f.store,
            scope,
            ID,
            &record,
            &HashSet::from([record.live_path.clone()]),
        )
        .unwrap()
    }

    fn seed(layout: &TargetLayout, role: Artifact, bytes: &[u8]) -> String {
        let path = name(layout, role);
        if layout.kind == FileKind::Directory {
            layout.parent.mkdir_at(path, 0o700).unwrap();
            layout
                .parent
                .write_atomic(&format!("{path}/payload"), bytes, 0o600)
                .unwrap();
        } else {
            layout.parent.write_atomic(path, bytes, 0o600).unwrap();
        }
        observe_target(&layout.parent, path).unwrap().unwrap()
    }

    #[test]
    fn package_moves_exact_preimage_and_stage_then_reverses_them() {
        let fixture = setup();
        let layout = layout(&fixture, TargetKind::Package, "packages/fixture", None);
        for artifact in [&layout.stage, &layout.backup, &layout.discard] {
            assert!(noko_fsafe::valid_component(artifact.as_bytes()));
        }
        let before = seed(&layout, Artifact::Live, b"old");
        let after = seed(&layout, Artifact::Stage, b"new");
        let [live, stage, None, None] = preflight(
            &layout,
            TargetType::Package,
            [Some(&before), Some(&after), None, None],
        )
        .unwrap() else {
            panic!("expected live and stage evidence")
        };
        let live = live.unwrap();
        let stage = stage.unwrap();
        let backup = transition(&layout, TargetType::Package, &live, Artifact::Backup).unwrap();
        assert_eq!(backup.identity, live.identity);
        let installed = transition(&layout, TargetType::Package, &stage, Artifact::Live).unwrap();
        assert_eq!(installed.identity, stage.identity);
        let discard =
            transition(&layout, TargetType::Package, &installed, Artifact::Discard).unwrap();
        assert_eq!(discard.identity, stage.identity);
        let restored = transition(&layout, TargetType::Package, &backup, Artifact::Live).unwrap();
        assert_eq!(restored, live);
        assert_eq!(
            layout.parent.read_file("fixture/payload", 10).unwrap(),
            b"old"
        );
        assert_eq!(
            layout
                .parent
                .read_file(&format!("{}/payload", layout.discard), 10)
                .unwrap(),
            b"new",
        );
    }

    #[test]
    fn receipt_and_both_skill_types_move_on_their_physical_parents() {
        let fixture = setup();
        let receipt = layout(
            &fixture,
            TargetKind::Receipt,
            "packages/.pkg-admissions/fixture.json",
            None,
        );
        let work = fixture.path.join("project");
        let home = fixture.path.join("home");
        let codex = fixture.path.join("external/codex");
        fs::create_dir_all(work.join(".cursor/rules")).unwrap();
        fs::create_dir_all(codex.join("skills")).unwrap();
        fs::create_dir(&home).unwrap();
        let file = layout(
            &fixture,
            TargetKind::Skill,
            ".txn-skill/cursor/tool",
            Some(SkillScope::Project {
                working_directory: &work,
            }),
        );
        let directory = layout(
            &fixture,
            TargetKind::Skill,
            ".txn-skill/codex/tool",
            Some(SkillScope::User {
                home_directory: &home,
                codex_home: Some(&codex),
            }),
        );
        assert_eq!(directory.parent_path, codex.join("skills"));
        assert_eq!(file.live, "tool.mdc");

        for (target, kind) in [
            (receipt, TargetType::Receipt),
            (file, TargetType::SkillFile),
            (directory, TargetType::SkillDirectory),
        ] {
            let digest = seed(&target, Artifact::Stage, b"payload");
            let stage = observe(&target, kind, Artifact::Stage, Some(&digest))
                .unwrap()
                .unwrap();
            let moved = transition(&target, kind, &stage, Artifact::Live).unwrap();
            assert_eq!(moved.identity, stage.identity);
            assert_eq!(moved.identity.dev, target.parent.identity().dev);
            assert_eq!(moved.digest, digest);
            assert!(
                observe(&target, kind, Artifact::Stage, None)
                    .unwrap()
                    .is_none()
            );
        }
    }

    #[test]
    fn occupied_destination_and_stale_source_do_not_move_either_entry() {
        let fixture = setup();
        let layout = layout(
            &fixture,
            TargetKind::Receipt,
            "packages/.pkg-admissions/fixture.json",
            None,
        );
        let digest = seed(&layout, Artifact::Stage, b"expected");
        let original = observe(&layout, TargetType::Receipt, Artifact::Stage, Some(&digest))
            .unwrap()
            .unwrap();
        let existing = seed(&layout, Artifact::Live, b"sentinel");
        assert!(matches!(
            transition(&layout, TargetType::Receipt, &original, Artifact::Live),
            Err(TargetIoError::UnexpectedState)
        ));
        assert_eq!(
            observe_target(&layout.parent, &layout.live)
                .unwrap()
                .as_deref(),
            Some(existing.as_str())
        );
        layout.parent.unlink_at(&layout.live).unwrap();
        // Byte-identical evidence at a newly substituted inode is still stale.
        layout
            .parent
            .rename_exclusive(&layout.stage, "old-stage")
            .unwrap();
        seed(&layout, Artifact::Stage, b"expected");
        assert!(matches!(
            transition(&layout, TargetType::Receipt, &original, Artifact::Live),
            Err(TargetIoError::UnexpectedState)
        ));
        assert!(layout.parent.stat_at(&layout.live).is_err());
        assert_eq!(
            layout.parent.read_file("old-stage", 20).unwrap(),
            b"expected"
        );
        assert_eq!(
            layout.parent.read_file(&layout.stage, 20).unwrap(),
            b"expected"
        );
    }

    #[test]
    fn unsafe_sibling_and_nested_or_wrong_role_layout_fail_before_move() {
        let fixture = setup();
        let mut layout = layout(&fixture, TargetKind::Package, "packages/fixture", None);
        let digest = seed(&layout, Artifact::Live, b"keep");
        let evidence = observe(&layout, TargetType::Package, Artifact::Live, Some(&digest))
            .unwrap()
            .unwrap();
        let backup = layout.backup.clone();
        symlink("fixture", layout.parent_path.join(&backup)).unwrap();
        assert!(matches!(
            transition(&layout, TargetType::Package, &evidence, Artifact::Backup),
            Err(TargetIoError::UnexpectedState)
        ));
        for forged in [
            format!("{backup}/fixture"),
            backup.replace("-backup-", "-discard-"),
        ] {
            layout.backup = forged;
            assert!(matches!(
                transition(&layout, TargetType::Package, &evidence, Artifact::Backup),
                Err(TargetIoError::Layout(TargetLayoutError::InvalidLayout))
            ));
        }
        layout.backup.clone_from(&backup);
        assert!(matches!(
            transition(&layout, TargetType::Package, &evidence, Artifact::Stage),
            Err(TargetIoError::Unsafe)
        ));
        assert!(matches!(
            transition(
                &layout,
                TargetType::SkillDirectory,
                &evidence,
                Artifact::Backup
            ),
            Err(TargetIoError::Unsafe)
        ));
        assert_eq!(
            layout.parent.read_file("fixture/payload", 10).unwrap(),
            b"keep"
        );
        assert!(layout.parent_path.join(&backup).is_symlink());
    }
}
