//! Checked archive I/O and owner-private publication.

use super::{ArchiveError, MAX_EXPANDED_BYTES, reader};
use crate::{
    checked_file::{CheckedFile, same_file},
    integrity::{PackageInspection, inspect_pinned_package},
};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{Container, FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::{
    collections::{HashMap, HashSet},
    fs::{File, OpenOptions, Permissions},
    io,
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

struct Location {
    parent: PinnedRoot,
    configured: PathBuf,
    name: String,
}

impl Location {
    fn open(path: &Path) -> Result<Self, ArchiveError> {
        let parent = path.parent().ok_or(ArchiveError::InvalidArchive)?;
        let parent = if parent.as_os_str().is_empty() {
            Path::new(".")
        } else {
            parent
        };
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(ArchiveError::InvalidArchive)?;
        let pinned = PinnedRoot::open_from_slash(parent, false, None)?;
        Ok(Self {
            parent: pinned,
            configured: parent.to_owned(),
            name: name.to_owned(),
        })
    }

    fn verify(&self) -> Result<(), ArchiveError> {
        self.parent.require_configured_path_identity()?;
        let actual = PinnedRoot::open_from_slash(&self.configured, false, None)?;
        if actual.root().identity() != self.parent.root().identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }
}

pub(super) fn open_authored_root(source: &Path) -> Result<Root, ArchiveError> {
    if source.file_name().is_none() {
        return Ok(Root::open(source, true, None)?);
    }
    let location = Location::open(source)?;
    let root = location.parent.root().open_dir(&location.name)?;
    location.verify()?;
    Ok(root)
}

fn open_directory(root: &Root) -> Result<File, ArchiveError> {
    let flags =
        rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::DIRECTORY | rustix::fs::OFlags::NONBLOCK;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(flags.bits() as i32)
        .open(root.stable_path()?)?;
    let metadata = file.metadata()?;
    let expected = root.stat_at("")?;
    if !metadata.is_dir()
        || metadata.dev() != expected.info.identity.dev
        || metadata.ino() != expected.info.identity.ino
        || metadata.mode() != expected.info.mode
        || metadata.uid() != expected.info.uid
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(file)
}

pub(super) struct Stage {
    location: Location,
    container: Option<Container>,
    tree: Option<Identity>,
}

impl Stage {
    pub(super) fn new(destination: &Path) -> Result<Self, ArchiveError> {
        let location = Location::open(destination)?;
        location.verify()?;
        let parent_root = location.parent.root();
        let parent_info = parent_root.stat_at("")?.info;
        let parent_writable_by_others = parent_info.mode & 0o022 != 0;
        let trusted_owner = parent_info.uid == 0 || parent_info.uid == noko_fsafe::current_euid();
        if !trusted_owner
            || (parent_writable_by_others && parent_info.mode & 0o1000 == 0)
            || !noko_fsafe::staging_parent_acl_safe(&open_directory(parent_root)?)?
        {
            return Err(FsafeError::PermissiveMode.into());
        }
        let parent = parent_root.stable_path()?;
        let container = Container::create(&parent, "noko-pkg-stage-")?;
        let stage = Self {
            location,
            container: Some(container),
            tree: None,
        };
        stage.verify()?;
        if noko_fsafe::has_extended_acl(&open_directory(stage.root())?)? {
            return Err(FsafeError::PermissiveMode.into());
        }
        Ok(stage)
    }

    fn container(&self) -> &Container {
        self.container
            .as_ref()
            .expect("staging container held until publication")
    }

    pub(super) fn root(&self) -> &Root {
        self.container().root()
    }

    fn name(&self) -> Result<&str, ArchiveError> {
        self.container()
            .path()
            .file_name()
            .and_then(|part| part.to_str())
            .ok_or(ArchiveError::InvalidArchive)
    }

    fn verify(&self) -> Result<(), ArchiveError> {
        self.location.verify()?;
        self.container().require_identity()?;
        let entry = self.location.parent.root().stat_at(self.name()?)?;
        if entry.info.identity != self.root().identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }

    fn create_tree(&mut self) -> Result<Root, ArchiveError> {
        self.root().mkdir_at("tree", 0o700)?;
        let tree = self.root().open_dir("tree")?;
        self.tree = Some(tree.identity());
        Ok(tree)
    }

    fn discard_tree(&mut self) -> Result<(), ArchiveError> {
        self.verify()?;
        let stat = self.root().stat_at("tree")?;
        if Some(stat.info.identity) != self.tree {
            return Err(FsafeError::IdentityChanged.into());
        }
        self.root().remove_sealed_tree("tree")?;
        self.tree = None;
        Ok(())
    }

    pub(super) fn create_file(&self, relative: &str) -> Result<File, ArchiveError> {
        self.verify()?;
        // Seed inside the pinned stage, then use an exclusive relative rename.
        // The following pathname open neither creates nor truncates anything.
        let seed = format!("file-seed-{}", uuid::Uuid::new_v4().simple());
        self.root().write_atomic(&seed, &[], 0o600)?;
        self.root().rename_exclusive(&seed, relative)?;
        let expected = self.root().stat_at(relative)?;
        let (directory, name) = noko_fsafe::split_leaf(relative)?;
        let parent = self.root().open_dir(&directory)?;
        let path = parent.stable_path()?.join(name);
        let flags = rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(flags.bits() as i32)
            .open(path)?;
        if !same_file(&file.metadata()?, expected) || self.verify_file(relative, &file)? != expected
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(file)
    }

    pub(super) fn verify_file(
        &self,
        relative: &str,
        file: &File,
    ) -> Result<StatInfo, ArchiveError> {
        let expected = self.root().stat_at(relative)?;
        if !same_file(&file.metadata()?, expected) {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(expected)
    }

    pub(super) fn publish(
        mut self,
        relative: &str,
        expected: StatInfo,
    ) -> Result<PathBuf, ArchiveError> {
        self.verify()?;
        if self.root().stat_at(relative)? != expected {
            return Err(FsafeError::IdentityChanged.into());
        }
        self.root().sync_dir(SyncMode::StandardFsync)?;
        let parent = self.location.parent.root();
        let destination = parent.stable_path()?.join(&self.location.name);
        let from = format!("{}/{relative}", self.name()?);
        parent.rename_exclusive(&from, &self.location.name)?;
        let cleanup = self
            .container
            .take()
            .expect("staging container held until publication")
            .destroy();
        let sync = parent.sync_dir(SyncMode::StandardFsync);
        cleanup.and(sync).map_err(ArchiveError::Published)?;
        Ok(destination)
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if let Some(container) = self.container.take() {
            if let Some(identity) = self.tree
                && container.require_identity().is_ok()
                && container
                    .root()
                    .stat_at("tree")
                    .is_ok_and(|stat| stat.info.identity == identity)
            {
                let _ = container.root().remove_sealed_tree("tree");
            }
            let _ = container.destroy();
        }
    }
}

pub(super) fn extract(
    archive: &Path,
    destination: &Path,
    budget: u64,
    select_package_root: bool,
) -> Result<PathBuf, ArchiveError> {
    let location = Location::open(archive)?;
    location.verify()?;
    let parent = location.parent.root();
    let mut input = CheckedFile::open(parent, &location.name, parent.stat_at(&location.name)?)?;
    let file_size = input.size();
    let entries = reader::entries(&mut input.file, file_size)?;
    reader::validate_declared_budget(&entries, budget)?;
    let mut stage = Stage::new(destination)?;
    let tree = unpack_tree(&mut stage, &mut input.file, &entries, budget)?;
    input.verify(parent, &location.name)?;
    location.verify()?;
    let verified = stage.root().stat_at("tree")?;
    if verified.info.identity != tree.identity() {
        return Err(FsafeError::IdentityChanged.into());
    }
    let wrapper = if select_package_root {
        inspect_tree_package(&tree)?.0
    } else {
        None
    };
    let destination = stage.publish("tree", verified)?;
    Ok(match wrapper {
        Some(name) => destination.join(name),
        None => destination,
    })
}

pub(super) fn inspect_staged_archive(
    stage: &mut Stage,
    input: &mut CheckedFile,
) -> Result<PackageInspection, ArchiveError> {
    let file_size = input.size();
    let entries = reader::entries(&mut input.file, file_size)?;
    reader::validate_declared_budget(&entries, MAX_EXPANDED_BYTES)?;
    let tree = unpack_tree(stage, &mut input.file, &entries, MAX_EXPANDED_BYTES)?;
    let (_, inspection) = inspect_tree_package(&tree)?;
    input.verify(stage.root(), "archive")?;
    drop(tree);
    stage.discard_tree()?;
    Ok(inspection)
}

fn unpack_tree(
    stage: &mut Stage,
    input: &mut File,
    entries: &[reader::Entry],
    budget: u64,
) -> Result<Root, ArchiveError> {
    let tree = stage.create_tree()?;
    let mut directories = HashSet::new();
    let mut modes = HashMap::new();
    let mut remaining = budget;
    for entry in entries {
        let ignored = entry
            .name
            .split('/')
            .next()
            .is_some_and(|name| matches!(name, "__MACOSX" | ".DS_Store"));
        let count = if ignored || entry.directory {
            reader::decode(input, entry, &mut io::sink(), remaining)?
        } else {
            make_parents(&tree, &entry.name, false, &mut directories)?;
            let mut output = stage.create_file(&format!("tree/{}", entry.name))?;
            let count = reader::decode(input, entry, &mut output, remaining)?;
            // Keep the owner able to verify or clean this staged file.
            output.set_permissions(Permissions::from_mode(entry.mode | 0o400))?;
            output.sync_all()?;
            stage.verify_file(&format!("tree/{}", entry.name), &output)?;
            count
        };
        remaining -= count;
        if entry.directory && !ignored {
            make_parents(&tree, &entry.name, true, &mut directories)?;
            modes.insert(entry.name.as_str(), entry.mode);
        }
    }
    tree.inventory()?;
    for name in directories {
        let expected = tree.stat_at(&name)?;
        let pinned = tree.open_dir(&name)?;
        let file = open_directory(&pinned)?;
        if pinned.identity() != expected.info.identity {
            return Err(FsafeError::IdentityChanged.into());
        }
        // Owner traversal and cleanup remain available until publication.
        let mode = modes.get(name.as_str()).copied().unwrap_or(0o755) | 0o500;
        file.set_permissions(Permissions::from_mode(mode))?;
    }
    tree.sync_tree("", SyncMode::StandardFsync)?;
    Ok(tree)
}

fn inspect_tree_package(tree: &Root) -> Result<(Option<String>, PackageInspection), ArchiveError> {
    let wrapper = package_wrapper(tree)?;
    let relative = wrapper.as_deref().unwrap_or("");
    let root = tree.open_dir(relative)?;
    let inspection = inspect_pinned_package(&root)?;
    if tree.open_dir(relative)?.identity() != root.identity() {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok((wrapper, inspection))
}

fn package_wrapper(tree: &Root) -> Result<Option<String>, ArchiveError> {
    let names = tree.names_at("")?;
    if manifest_marker(tree, &names)? {
        return Ok(None);
    }
    let mut wrapper = None;
    for name in names {
        if tree.stat_at(&name)?.info.kind == FileKind::Directory && wrapper.replace(name).is_some()
        {
            return Err(ArchiveError::AmbiguousPackageRoot);
        }
    }
    let name = wrapper.ok_or(ArchiveError::MissingPackageRoot)?;
    let wrapped = tree.open_dir(&name)?;
    if !manifest_marker(&wrapped, &wrapped.names_at("")?)? {
        return Err(ArchiveError::MissingPackageRoot);
    }
    Ok(Some(name))
}

fn manifest_marker(root: &Root, names: &[String]) -> Result<bool, ArchiveError> {
    let mut found = false;
    for name in names {
        if matches!(
            name.as_str(),
            "noko-package.json" | "riela-package.json" | "noko-plugin.toml"
        ) {
            if root.stat_at(name)?.info.kind != FileKind::Regular {
                return Err(ArchiveError::InvalidArchive);
            }
            found = true;
        }
    }
    Ok(found)
}

fn make_parents(
    root: &Root,
    path: &str,
    include_leaf: bool,
    created: &mut HashSet<String>,
) -> Result<(), ArchiveError> {
    for name in path
        .match_indices('/')
        .map(|(index, _)| &path[..index])
        .chain(include_leaf.then_some(path))
    {
        if created.insert(name.to_owned()) {
            root.mkdir_at(name, 0o700)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::archive::pack_archive;
    use std::fs;

    #[test]
    fn checked_input_detects_same_size_leaf_substitution() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        fs::write(base.join("input"), b"one").unwrap();
        let root = Root::open(&base, true, None).unwrap();
        let input = CheckedFile::open(&root, "input", root.stat_at("input").unwrap()).unwrap();
        fs::rename(base.join("input"), base.join("previous")).unwrap();
        fs::write(base.join("input"), b"two").unwrap();
        assert!(matches!(
            input.verify(&root, "input"),
            Err(FsafeError::IdentityChanged)
        ));
    }

    #[test]
    fn declared_cumulative_budget_precedes_staging_and_allows_exact_limit() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let source = base.join("source");
        fs::create_dir(&source).unwrap();
        fs::write(source.join("first"), b"abcd").unwrap();
        fs::write(source.join("second"), b"efgh").unwrap();
        let archive = base.join("archive.zip");
        pack_archive(&source, &archive).unwrap();
        // Opening a stage below this missing parent would fail with a
        // filesystem error instead of the declared-size error.
        let missing_parent = base.join("missing").join("output");
        assert!(matches!(
            extract(&archive, &missing_parent, 7, false),
            Err(ArchiveError::LimitExceeded)
        ));
        let destination = base.join("output");
        assert!(matches!(
            extract(&archive, &destination, 7, false),
            Err(ArchiveError::LimitExceeded)
        ));
        assert_eq!(
            Root::open(&base, true, None).unwrap().names_at("").unwrap(),
            ["archive.zip", "source"]
        );
        extract(&archive, &destination, 8, false).unwrap();
        assert_eq!(fs::read(destination.join("first")).unwrap(), b"abcd");
        assert_eq!(fs::read(destination.join("second")).unwrap(), b"efgh");
    }
}
