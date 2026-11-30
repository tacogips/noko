//! Placement of independently authorized package transaction targets.

use crate::{
    index::package_filesystem_key,
    manifest::valid_package_name,
    pkgtxn::{Target, TargetKind},
    skills::{ProjectionKind, SkillScope},
    txn_skill_paths::{SkillPathError, resolve_skill_path},
};
use noko_fsafe::{FileInfo, FileKind, FsafeError, Root};
use std::{
    collections::HashSet,
    fmt::Write as _,
    io::ErrorKind,
    path::{Path, PathBuf},
};

#[derive(Debug, thiserror::Error)]
pub(crate) enum TargetLayoutError {
    #[error("unauthorized package transaction target")]
    Unauthorized,
    #[error("invalid package transaction target layout")]
    InvalidLayout,
    #[error("missing package transaction target parent {0:?}")]
    MissingParent(PathBuf),
    #[error("unsafe or changed package transaction path {0:?}")]
    UnsafePath(PathBuf),
    #[error(transparent)]
    Skill(#[from] SkillPathError),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
}

/// All names are relative to the same pinned physical target parent.
pub(crate) struct TargetLayout {
    pub parent: Root,
    pub parent_path: PathBuf,
    pub live: String,
    pub stage: String,
    pub backup: String,
    pub discard: String,
    pub kind: FileKind,
    target_kind: TargetKind,
    artifact_key: String,
    original_live: String,
}

impl TargetLayout {
    pub(crate) fn target_kind(&self) -> TargetKind {
        self.target_kind
    }

    fn require_flat_names(&self) -> Result<(), TargetLayoutError> {
        let namespace = namespace(self.target_kind);
        if self.live != self.original_live
            || !noko_fsafe::valid_component(self.live.as_bytes())
            || self.stage != artifact_name(namespace, "stage", &self.artifact_key)
            || self.backup != artifact_name(namespace, "backup", &self.artifact_key)
            || self.discard != artifact_name(namespace, "discard", &self.artifact_key)
        {
            return Err(TargetLayoutError::InvalidLayout);
        }
        Ok(())
    }

    /// Reject a parent moved or substituted after resolution. The engine
    /// must hold its transaction guard and verify each expected payload
    /// independently before mutating any name.
    pub(crate) fn require_current_parent(&self) -> Result<(), TargetLayoutError> {
        self.require_flat_names()?;
        let current = pin_absolute(&self.parent_path)?;
        if current.identity() != self.parent.identity()
            || self.parent.stable_path()?.as_os_str() != self.parent_path.as_os_str()
        {
            return Err(TargetLayoutError::UnsafePath(self.parent_path.clone()));
        }
        Ok(())
    }
}

/// Resolve a journal target to its physical parent and sibling artifacts.
/// No parents, names, or files are created by this function.
pub(crate) fn resolve_target(
    scope: &Root,
    skill_scope: Option<SkillScope<'_>>,
    transaction_id: &str,
    target: &Target,
    authorized: &HashSet<String>,
) -> Result<TargetLayout, TargetLayoutError> {
    if !authorized.contains(&target.live_path) {
        return Err(TargetLayoutError::Unauthorized);
    }
    let id = uuid::Uuid::parse_str(transaction_id).map_err(|_| TargetLayoutError::InvalidLayout)?;
    if id.to_string() != transaction_id {
        return Err(TargetLayoutError::InvalidLayout);
    }
    let (logical_parent, logical_leaf) = target
        .live_path
        .rsplit_once('/')
        .ok_or(TargetLayoutError::InvalidLayout)?;
    let prefix = namespace(target.kind);
    let backup_directory = format!(".noko-{prefix}-backup-{transaction_id}");
    if target.backup_path != format!("{logical_parent}/{backup_directory}/{logical_leaf}") {
        return Err(TargetLayoutError::InvalidLayout);
    }

    let scope_path = scope.stable_path()?;
    let (parent, parent_path, live, kind) = match target.kind {
        TargetKind::Package if logical_parent == "packages" && valid_package_key(logical_leaf) => {
            let (parent, path) = pin_chain(scope.open_dir("")?, scope_path.clone(), ["packages"])?;
            (parent, path, logical_leaf.to_owned(), FileKind::Directory)
        }
        TargetKind::Receipt
            if logical_parent == "packages/.pkg-admissions"
                && logical_leaf
                    .strip_suffix(".json")
                    .is_some_and(valid_package_key) =>
        {
            let (parent, path) = pin_chain(
                scope.open_dir("")?,
                scope_path.clone(),
                ["packages", ".pkg-admissions"],
            )?;
            require_private(&path, parent.stat_at("")?.info)?;
            (parent, path, logical_leaf.to_owned(), FileKind::Regular)
        }
        TargetKind::Skill => {
            let (absolute, kind) = resolve_skill_path(
                skill_scope.ok_or(TargetLayoutError::InvalidLayout)?,
                &target.live_path,
            )?;
            let (parent_path, leaf) = absolute_parts(&absolute)?;
            let parent = pin_absolute(parent_path)?;
            let kind = match kind {
                ProjectionKind::Directory => FileKind::Directory,
                ProjectionKind::File => FileKind::Regular,
            };
            (parent, parent_path.into(), leaf.to_owned(), kind)
        }
        _ => return Err(TargetLayoutError::InvalidLayout),
    };

    if scope.stable_path()?.as_os_str() != scope_path.as_os_str()
        || Root::open(&scope_path, true, None)?.identity() != scope.identity()
    {
        return Err(TargetLayoutError::UnsafePath(scope_path));
    }
    check_optional(&parent, &parent_path, &live, kind)?;
    let artifact_key = artifact_key(transaction_id, &target.live_path);
    let stage = artifact_name(prefix, "stage", &artifact_key);
    let backup = artifact_name(prefix, "backup", &artifact_key);
    let discard = artifact_name(prefix, "discard", &artifact_key);
    for name in [&stage, &backup, &discard] {
        if let Some(info) = check_optional(&parent, &parent_path, name, kind)? {
            if info.uid != noko_fsafe::current_euid() || info.identity.dev != parent.identity().dev
            {
                return Err(TargetLayoutError::UnsafePath(parent_path.join(name)));
            }
            if target.kind == TargetKind::Receipt {
                require_private(&parent_path.join(name), info)?;
            }
        }
    }
    let layout = TargetLayout {
        parent,
        parent_path,
        stage,
        backup,
        discard,
        original_live: live.clone(),
        live,
        kind,
        target_kind: target.kind,
        artifact_key,
    };
    layout.require_current_parent()?;
    Ok(layout)
}

fn namespace(kind: TargetKind) -> &'static str {
    match kind {
        TargetKind::Package => "pkg",
        TargetKind::Receipt => "receipt",
        TargetKind::Skill => "skill",
    }
}

fn artifact_key(transaction_id: &str, logical: &str) -> String {
    let digest = ring::digest::digest(&ring::digest::SHA256, logical.as_bytes());
    let mut key = format!("{transaction_id}-");
    for byte in digest.as_ref() {
        write!(key, "{byte:02x}").expect("writing to String cannot fail");
    }
    key
}

fn artifact_name(namespace: &str, role: &str, key: &str) -> String {
    format!(".noko-{namespace}-{role}-{key}")
}

fn valid_package_key(key: &str) -> bool {
    let name = match key.strip_prefix("%40") {
        Some(scoped) => match scoped.split_once("%2F") {
            Some((scope, name)) => format!("@{scope}/{name}"),
            None => return false,
        },
        None => key.into(),
    };
    valid_package_name(&name) && package_filesystem_key(&name) == key
}

fn absolute_parts(path: &Path) -> Result<(&Path, &str), TargetLayoutError> {
    let parent = path.parent().ok_or(TargetLayoutError::InvalidLayout)?;
    let leaf = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(TargetLayoutError::InvalidLayout)?;
    Ok((parent, leaf))
}

fn pin_absolute(parent: &Path) -> Result<Root, TargetLayoutError> {
    let relative = parent
        .to_str()
        .and_then(|path| path.strip_prefix('/'))
        .ok_or(TargetLayoutError::InvalidLayout)?;
    let parts = relative
        .split('/')
        .filter(|component| !component.is_empty());
    let root = Root::open(Path::new("/"), true, None)?;
    let (root, walked) = pin_chain(root, PathBuf::from("/"), parts)?;
    if walked.as_os_str() != parent.as_os_str() {
        return Err(TargetLayoutError::InvalidLayout);
    }
    Ok(root)
}

fn pin_chain<'a>(
    mut root: Root,
    mut path: PathBuf,
    parts: impl IntoIterator<Item = &'a str>,
) -> Result<(Root, PathBuf), TargetLayoutError> {
    for name in parts {
        let expected = path.join(name);
        let Some(stat) = check_optional(&root, &path, name, FileKind::Directory)? else {
            return Err(TargetLayoutError::MissingParent(expected));
        };
        let next = root.open_dir(name)?;
        if next.identity() != stat.identity
            || next.stable_path()?.as_os_str() != expected.as_os_str()
        {
            return Err(TargetLayoutError::UnsafePath(expected));
        }
        root = next;
        path = expected;
    }
    Ok((root, path))
}

fn check_optional(
    root: &Root,
    path: &Path,
    name: &str,
    kind: FileKind,
) -> Result<Option<FileInfo>, TargetLayoutError> {
    if !noko_fsafe::valid_component(name.as_bytes()) {
        return Err(TargetLayoutError::InvalidLayout);
    }
    match root.stat_at(name) {
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
        Ok(stat) => {
            if stat.info.kind != kind || !root.names_at("")?.iter().any(|entry| entry == name) {
                return Err(TargetLayoutError::UnsafePath(path.join(name)));
            }
            Ok(Some(stat.info))
        }
    }
}

fn require_private(path: &Path, info: FileInfo) -> Result<(), TargetLayoutError> {
    if info.uid != noko_fsafe::current_euid() || info.mode & 0o077 != 0 {
        return Err(TargetLayoutError::UnsafePath(path.into()));
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    const ID: &str = "00000000-0000-4000-8000-000000000001";

    fn entry(kind: TargetKind, live: &str) -> Target {
        let (parent, leaf) = live.rsplit_once('/').unwrap();
        let prefix = match kind {
            TargetKind::Package => "pkg",
            TargetKind::Receipt => "receipt",
            TargetKind::Skill => "skill",
        };
        Target {
            kind,
            live_path: live.into(),
            backup_path: format!("{parent}/.noko-{prefix}-backup-{ID}/{leaf}"),
            before_digest: None,
            after_digest: Some(format!("sha256:{}", "a".repeat(64))),
        }
    }

    fn allowed(target: &Target) -> HashSet<String> {
        HashSet::from([target.live_path.clone()])
    }

    #[test]
    fn target_layout_maps_scoped_package_and_private_receipt_under_store() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        let package = path.join("packages");
        let receipts = package.join(".pkg-admissions");
        fs::create_dir_all(&receipts).unwrap();
        fs::set_permissions(&receipts, fs::Permissions::from_mode(0o700)).unwrap();
        let root = Root::open(&path, true, None).unwrap();
        let package_target = entry(TargetKind::Package, "packages/%40team%2Fwork");
        let receipt_target = entry(
            TargetKind::Receipt,
            "packages/.pkg-admissions/%40team%2Fwork.json",
        );

        let pkg =
            resolve_target(&root, None, ID, &package_target, &allowed(&package_target)).unwrap();
        assert_eq!(pkg.parent_path, package);
        assert_eq!(pkg.kind, FileKind::Directory);
        assert_eq!(pkg.live, "%40team%2Fwork");
        let digest = "14acbe9b8c578614f028a49499adaefe38f31703c87df1f8ae098af609d57471";
        assert_eq!(pkg.stage, format!(".noko-pkg-stage-{ID}-{digest}"));
        assert_eq!(pkg.backup, format!(".noko-pkg-backup-{ID}-{digest}"));
        assert_eq!(pkg.discard, format!(".noko-pkg-discard-{ID}-{digest}"));
        assert_eq!(
            package_target.backup_path,
            format!("packages/.noko-pkg-backup-{ID}/%40team%2Fwork")
        );
        for artifact in [&pkg.stage, &pkg.backup, &pkg.discard] {
            assert!(noko_fsafe::valid_component(artifact.as_bytes()));
        }
        let other = entry(TargetKind::Package, "packages/%40team%2Fmore");
        let other = resolve_target(&root, None, ID, &other, &allowed(&other)).unwrap();
        assert_ne!(other.stage, pkg.stage);
        let receipt =
            resolve_target(&root, None, ID, &receipt_target, &allowed(&receipt_target)).unwrap();
        assert_eq!(receipt.parent_path, receipts);
        assert_eq!(receipt.kind, FileKind::Regular);
        let digest = "05d24e76ad8b9d8528f5cd1b4cb7886706fe26217a6e598f849187c6cc420c54";
        assert_eq!(receipt.stage, format!(".noko-receipt-stage-{ID}-{digest}"));
        assert_eq!(
            receipt.backup,
            format!(".noko-receipt-backup-{ID}-{digest}")
        );
        assert_eq!(fs::read_dir(receipts).unwrap().count(), 0);
    }

    #[test]
    fn target_layout_resolves_external_codex_and_physical_cursor_suffix() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let scope = base.join("store");
        let home = base.join("home");
        let codex = base.join("external/codex");
        let project = base.join("project");
        for directory in [
            &scope,
            &home,
            &codex.join("skills"),
            &project.join(".cursor/rules"),
        ] {
            fs::create_dir_all(directory).unwrap();
        }
        let root = Root::open(&scope, true, None).unwrap();
        let user = SkillScope::User {
            home_directory: &home,
            codex_home: Some(&codex),
        };
        let target = entry(TargetKind::Skill, ".txn-skill/codex/tool");
        let codex_layout =
            resolve_target(&root, Some(user), ID, &target, &allowed(&target)).unwrap();
        assert_eq!(codex_layout.parent_path, codex.join("skills"));
        assert_eq!(codex_layout.kind, FileKind::Directory);
        assert!(!codex_layout.parent_path.starts_with(scope));

        let project_scope = SkillScope::Project {
            working_directory: &project,
        };
        let target = entry(TargetKind::Skill, ".txn-skill/cursor/tool");
        let layout =
            resolve_target(&root, Some(project_scope), ID, &target, &allowed(&target)).unwrap();
        assert_eq!(layout.live, "tool.mdc");
        assert_eq!(layout.kind, FileKind::Regular);
        let digest = "4a283d624f55fec522beaf670c73704bf274e465b0dc853dac7c50d2f289d2eb";
        assert_eq!(layout.stage, format!(".noko-skill-stage-{ID}-{digest}"));
        assert_eq!(layout.backup, format!(".noko-skill-backup-{ID}-{digest}"));
        assert_eq!(layout.discard, format!(".noko-skill-discard-{ID}-{digest}"));
        assert_eq!(layout.parent_path, project.join(".cursor/rules"));
        assert_eq!(fs::read_dir(layout.parent_path).unwrap().count(), 0);
    }

    #[test]
    fn target_layout_rejects_unauthorized_unsafe_and_missing_parents_without_effect() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let outside = base.join("outside");
        fs::create_dir(&outside).unwrap();
        let root = Root::open(&base, true, None).unwrap();
        let mut target = entry(TargetKind::Package, "packages/work");
        assert!(matches!(
            resolve_target(&root, None, ID, &target, &HashSet::new()),
            Err(TargetLayoutError::Unauthorized)
        ));
        assert!(
            matches!(resolve_target(&root, None, ID, &target, &allowed(&target)), Err(TargetLayoutError::MissingParent(path)) if path == base.join("packages"))
        );
        assert!(!base.join("packages").exists());
        target.backup_path = format!("packages//.noko-pkg-backup-{ID}/work");
        assert!(matches!(
            resolve_target(&root, None, ID, &target, &allowed(&target)),
            Err(TargetLayoutError::InvalidLayout)
        ));

        let target = entry(TargetKind::Package, "packages/work");
        symlink(&outside, base.join("packages")).unwrap();
        assert!(
            matches!(resolve_target(&root, None, ID, &target, &allowed(&target)), Err(TargetLayoutError::UnsafePath(path)) if path == base.join("packages"))
        );
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        fs::remove_file(base.join("packages")).unwrap();
        fs::create_dir(base.join("packages")).unwrap();
        let alias = base.join("packages/WORK");
        fs::create_dir(&alias).unwrap();
        if base.join("packages/work").exists() {
            assert!(
                matches!(resolve_target(&root, None, ID, &target, &allowed(&target)), Err(TargetLayoutError::UnsafePath(path)) if path == base.join("packages/work"))
            );
        }
        fs::remove_dir(&alias).unwrap();
        let layout = resolve_target(&root, None, ID, &target, &allowed(&target)).unwrap();
        let artifact = layout.parent_path.join(layout.backup);
        symlink(&outside, &artifact).unwrap();
        assert!(resolve_target(&root, None, ID, &target, &allowed(&target)).is_err());
        assert!(artifact.is_symlink());
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
    }

    #[test]
    fn target_layout_rechecks_pinned_parent_after_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let path = base.join("packages");
        fs::create_dir(&path).unwrap();
        let root = Root::open(&base, true, None).unwrap();
        let target = entry(TargetKind::Package, "packages/work");
        let layout = resolve_target(&root, None, ID, &target, &allowed(&target)).unwrap();
        fs::rename(&path, base.join("old")).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(
            matches!(layout.require_current_parent(), Err(TargetLayoutError::UnsafePath(found)) if found == path)
        );
        assert_eq!(fs::read_dir(path).unwrap().count(), 0);
    }
}
