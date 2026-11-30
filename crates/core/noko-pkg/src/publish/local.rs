pub(super) mod replace;

use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FileKind, FsafeError, Identity, Root, split_leaf};

use super::{PublishError, PublishRequest};
use crate::{
    archive::{
        ArchiveMethod, extract_archive, extract_package_archive, pack_archive_with_method,
        pack_package_archive,
    },
    index::{IndexMode, PublicationRecord, package_filesystem_key, update_index},
    integrity::inspect_pinned_package,
    manifest::{NOKO_MANIFEST, PLUGIN_MANIFEST, RIELA_MANIFEST},
    registries::{INDEX_NAME, stat_optional},
    store_lock::StoreGuard,
    txn_target_digest::{OwnedTree, observe_owned_tree},
};

struct FilePreimage {
    path: String,
    bytes: Option<(Vec<u8>, u32)>,
    published: noko_fsafe::Identity,
    parent: noko_fsafe::Identity,
    after: Option<(Vec<u8>, u32)>,
}

/// A directory observed immediately after a successful publication mkdir.
pub(super) struct CreatedDirectory {
    path: String,
    parent: Identity,
    identity: Identity,
}

impl CreatedDirectory {
    pub(super) fn create(root: &Root, path: &str, mode: u32) -> Result<Self, PublishError> {
        let (directory, leaf) = split_leaf(path)?;
        let parent = root.open_dir(&directory)?;
        parent.mkdir_at(&leaf, mode)?;
        let identity = parent.open_dir(&leaf)?.identity();
        if root.open_dir(&directory)?.identity() != parent.identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(Self {
            path: path.to_owned(),
            parent: parent.identity(),
            identity,
        })
    }

    #[cfg(unix)]
    pub(super) fn remove_if_empty(&self, root: &Root) -> Result<(), PublishError> {
        use rustix::fs::{self, AtFlags, FileType};

        let (directory, leaf) = split_leaf(&self.path)?;
        let parent = root.open_dir(&directory)?;
        if parent.identity() != self.parent {
            return Err(FsafeError::IdentityChanged.into());
        }
        let Some(stat) = stat_optional(&parent, &leaf)? else {
            return Ok(());
        };
        let child = parent.open_dir(&leaf)?;
        if stat.info.identity != self.identity || child.identity() != self.identity {
            return Err(FsafeError::IdentityChanged.into());
        }
        // A directory that is already in use is outside the empty cleanup.
        if !child.names_at("")?.is_empty() {
            return Ok(());
        }
        let fd = crate::store_lock::pinned_directory(&parent)?;
        let filesystem_error = |op, errno| FsafeError::Io {
            op,
            path: self.path.clone(),
            source: std::io::Error::from(errno),
        };

        if root.open_dir(&directory)?.identity() != self.parent {
            return Err(FsafeError::IdentityChanged.into());
        }
        let current = fs::statat(&fd, leaf.as_str(), AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|error| filesystem_error("stat created directory", error))?;
        if current.st_dev as u64 != self.identity.dev
            || current.st_ino as u64 != self.identity.ino
            || FileType::from_raw_mode(current.st_mode) != FileType::Directory
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        #[cfg(test)]
        late_record_tests::before_rollback_empty_remove(&self.path);

        // The kernel rechecks emptiness at unlink. An uncooperating process can
        // still exchange an empty leaf after statat; unlinkat cannot compare inodes.
        fs::unlinkat(&fd, leaf.as_str(), AtFlags::REMOVEDIR)
            .map_err(|error| filesystem_error("remove empty created directory", error))?;
        fs::fsync(&fd).map_err(|error| filesystem_error("sync created directory parent", error))?;
        if root.open_dir(&directory)?.identity() != self.parent {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }

    #[cfg(not(unix))]
    pub(super) fn remove_if_empty(&self, _root: &Root) -> Result<(), PublishError> {
        Err(FsafeError::Unsupported.into())
    }
}

/// Keeps the writer lock and prior package until the Git handoff is decided.
pub(super) struct LocalPublication {
    registry: PinnedRoot,
    working: PinnedRoot,
    guard: StoreGuard,
    packages: Root,
    records: Root,
    staging: Root,
    registry_projection: Root,
    key: String,
    backup: String,
    original: Option<OwnedTree>,
    published: OwnedTree,
    files: Vec<FilePreimage>,
    created_registry_dirs: Vec<CreatedDirectory>,
    created_projection_dirs: Vec<CreatedDirectory>,
}

impl LocalPublication {
    pub(super) fn finalize_projection(&self, bytes: &[u8]) -> Result<(), PublishError> {
        self.require_current()?;
        let leaf = format!("{}.json", self.key);
        let path = format!("package-registry/{leaf}");
        let file = self
            .files
            .iter()
            .find(|file| file.path == path)
            .ok_or(noko_fsafe::FsafeError::IdentityChanged)?;
        let parent = &self.registry_projection;
        require_directory_child(&self.staging, "package-registry", parent)?;
        let stat = parent.stat_at(&leaf)?;
        if stat.info.identity != file.published {
            return Err(noko_fsafe::FsafeError::IdentityChanged.into());
        }
        replace::publish_file(parent, &leaf, Some(stat), file.after.as_ref(), bytes, 0o644)?;
        require_directory_child(&self.staging, "package-registry", parent)
    }

    pub(super) fn require_current(&self) -> Result<(), PublishError> {
        self.guard.require_current_lock()?;
        self.registry.require_configured_path_identity()?;
        self.working.require_configured_path_identity()?;
        require_directory_child(self.registry.root(), "packages", &self.packages)?;
        require_directory_child(self.registry.root(), "registry", &self.records)?;
        require_directory_child(self.working.root(), ".noko", &self.staging)?;
        Ok(())
    }

    pub(super) fn git_package_paths(&self) -> Result<Vec<String>, PublishError> {
        self.require_current()?;
        require_tree(&self.packages, &self.key, Some(&self.published))?;
        require_tree(&self.packages, &self.backup, self.original.as_ref())?;
        for file in self.files.iter().filter(|file| file.path.starts_with('@')) {
            let (root, name) = self.file_location(file);
            require_published_file(root, name, file)?;
        }
        let mut paths: Vec<_> = self
            .published
            .files
            .iter()
            .chain(self.original.iter().flat_map(|original| &original.files))
            .map(|path| format!("packages/{}/{path}", self.key))
            .collect();
        paths.extend([format!("registry/{}.json", self.key), INDEX_NAME.into()]);
        paths.sort_unstable();
        paths.dedup();
        Ok(paths)
    }

    pub(super) fn finish(self) -> Result<(), PublishError> {
        self.require_current()?;
        if let Some(original) = &self.original {
            remove_owned_tree(&self.packages, &self.backup, original)?;
        }
        Ok(())
    }

    pub(super) fn rollback(self) -> Result<(), PublishError> {
        self.require_current()?;
        let staging_guard = StoreGuard::exclusive_existing(self.staging.open_dir("")?)?;
        self.require_current()?;
        require_tree(&self.packages, &self.key, Some(&self.published))?;
        require_tree(&self.packages, &self.backup, self.original.as_ref())?;
        for file in &self.files {
            let (root, name) = self.file_location(file);
            require_published_file(root, name, file)?;
        }
        self.require_current()?;
        require_tree(&self.packages, &self.key, Some(&self.published))?;
        require_tree(&self.packages, &self.backup, self.original.as_ref())?;
        let discard = format!(".noko-publish-discard-{}", uuid::Uuid::new_v4());
        self.packages.rename_exclusive(&self.key, &discard)?;
        require_tree(&self.packages, &discard, Some(&self.published))?;
        if let Some(original) = &self.original {
            require_tree(&self.packages, &self.backup, Some(original))?;
            self.packages.rename_exclusive(&self.backup, &self.key)?;
            require_tree(&self.packages, &self.key, Some(original))?;
        }
        for file in self.files.iter().rev() {
            let (root, name) = self.file_location(file);
            self.require_current()?;
            require_published_file(root, name, file)?;
            restore_file(
                root,
                name,
                file.parent,
                file.published,
                file.after.as_ref(),
                file.bytes.as_ref(),
            )?;
        }
        remove_owned_tree(&self.packages, &discard, &self.published)?;
        for directory in self.created_projection_dirs.iter().rev() {
            staging_guard.require_current_lock()?;
            self.working.require_configured_path_identity()?;
            require_directory_child(self.working.root(), ".noko", &self.staging)?;
            directory.remove_if_empty(&self.staging)?;
        }
        for directory in self.created_registry_dirs.iter().rev() {
            self.guard.require_current_lock()?;
            self.registry.require_configured_path_identity()?;
            directory.remove_if_empty(self.registry.root())?;
        }
        Ok(())
    }

    fn file_location<'a>(&'a self, file: &'a FilePreimage) -> (&'a Root, &'a str) {
        match file.path.as_str() {
            "@index" => (self.registry.root(), INDEX_NAME),
            path => match path.strip_prefix("@record/") {
                Some(name) => (&self.records, name),
                None => (&self.staging, path),
            },
        }
    }
}

fn require_published_file(
    root: &Root,
    name: &str,
    file: &FilePreimage,
) -> Result<(), PublishError> {
    let (directory, leaf) = noko_fsafe::split_leaf(name)?;
    let parent = root.open_dir(&directory)?;
    if parent.identity() != file.parent
        || parent.stat_at(&leaf)?.info.identity != file.published
        || old_file(&parent, &leaf)? != file.after
        || root.open_dir(&directory)?.identity() != file.parent
    {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(())
}

fn require_directory_child(root: &Root, name: &str, expected: &Root) -> Result<(), PublishError> {
    if !root.names_at("")?.iter().any(|entry| entry == name)
        || root.open_dir(name)?.identity() != expected.identity()
    {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    expected.require_identity()?;
    Ok(())
}

fn owned_tree(root: &Root, name: &str) -> Result<Option<OwnedTree>, PublishError> {
    observe_owned_tree(root, name).map_err(|error| match error {
        crate::txn_target_digest::TargetDigestError::Filesystem(source) => source.into(),
        _ => noko_fsafe::FsafeError::IdentityChanged.into(),
    })
}

fn require_tree(root: &Root, name: &str, expected: Option<&OwnedTree>) -> Result<(), PublishError> {
    if owned_tree(root, name)?.as_ref() != expected {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(())
}

fn remove_owned_tree(root: &Root, name: &str, expected: &OwnedTree) -> Result<(), PublishError> {
    require_tree(root, name, Some(expected))?;
    root.remove_sealed_tree(name)?;
    Ok(())
}

fn remove_tree(
    root: &Root,
    name: &str,
    identity: noko_fsafe::Identity,
) -> Result<(), PublishError> {
    if root.stat_at(name)?.info.identity != identity {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    root.remove_sealed_tree(name)?;
    Ok(())
}

fn old_file(root: &Root, name: &str) -> Result<Option<(Vec<u8>, u32)>, PublishError> {
    let Some(stat) = stat_optional(root, name)? else {
        return Ok(None);
    };
    if stat.info.kind != FileKind::Regular {
        return Err(noko_fsafe::FsafeError::NotRegular.into());
    }
    let data = root.read_file(name, 16 * 1024 * 1024)?;
    if stat_optional(root, name)? != Some(stat) {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(Some((data, stat.info.mode & 0o777)))
}

fn restore_file(
    root: &Root,
    name: &str,
    parent_identity: noko_fsafe::Identity,
    published: noko_fsafe::Identity,
    after: Option<&(Vec<u8>, u32)>,
    before: Option<&(Vec<u8>, u32)>,
) -> Result<(), PublishError> {
    let (directory, leaf) = noko_fsafe::split_leaf(name)?;
    let parent = root.open_dir(&directory)?;
    if parent.identity() != parent_identity {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    super::projections::rollback::restore(
        &parent,
        &leaf,
        published,
        after.ok_or(noko_fsafe::FsafeError::IdentityChanged)?,
        before,
    )?;
    if root.open_dir(&directory)?.identity() != parent_identity {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(())
}

pub(super) fn publish_local(
    request: &PublishRequest,
    source: &PinnedRoot,
    registry: PinnedRoot,
    record: &PublicationRecord,
    projections: &std::collections::BTreeMap<String, Vec<u8>>,
    synthesized: Option<&super::synthesize::Synthesized>,
) -> Result<LocalPublication, PublishError> {
    registry.require_configured_path_identity()?;
    let root = registry.root();
    // Keep the persistent writer lock in Git's administrative directory so
    // a successful publication leaves no untracked lock in the checkout.
    let lock_root = match stat_optional(root, ".git")? {
        Some(info) if info.info.kind == FileKind::Directory => root.open_dir(".git")?,
        Some(_) => return Err(noko_fsafe::FsafeError::NotDirectory.into()),
        None => Root::open(&root.stable_path()?, false, None)?,
    };
    let guard = StoreGuard::exclusive(lock_root)?;
    let mut created_registry_dirs = Vec::new();
    for path in ["packages", "registry"] {
        if stat_optional(root, path)?.is_none() {
            created_registry_dirs.push(CreatedDirectory::create(root, path, 0o755)?);
        }
    }
    let packages = root.open_dir("packages")?;
    let packages = &packages;
    let records = root.open_dir("registry")?;
    let key = package_filesystem_key(&record.package_name);
    let record_name = format!("{key}.json");
    let nonce = uuid::Uuid::new_v4();
    let stage = format!(".noko-publish-stage-{nonce}");
    let backup = format!(".noko-publish-backup-{nonce}");
    let old_record = old_file(&records, &record_name)?;
    let old_record_stat = stat_optional(&records, &record_name)?;
    let old_index = old_file(root, INDEX_NAME)?;
    let old_index_stat = stat_optional(root, INDEX_NAME)?;
    let occupied = stat_optional(packages, &key)?.is_some();
    if (occupied || old_record.is_some()) && !request.force {
        return Err(noko_fsafe::FsafeError::AlreadyExists.into());
    }
    let original = owned_tree(packages, &key)?;
    if original.is_some() != occupied {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    let working = PinnedRoot::open_from_slash(&request.working_directory, false, None)?;
    let working_root = working.root();
    if stat_optional(working_root, ".noko")?.is_none() {
        working_root.mkdir_at(".noko", 0o700)?;
    }
    let staging = working_root.open_dir(".noko")?;
    let projection_preimages = projections
        .keys()
        .map(|path| -> Result<_, PublishError> {
            let before = stat_optional(&staging, path)?;
            let bytes = old_file(&staging, path)?;
            if stat_optional(&staging, path)? != before {
                return Err(noko_fsafe::FsafeError::IdentityChanged.into());
            }
            Ok((path.clone(), before, bytes))
        })
        .collect::<Result<Vec<_>, _>>()?;
    if !request.force
        && projection_preimages
            .iter()
            .any(|(_, stat, _)| stat.is_some())
    {
        return Err(noko_fsafe::FsafeError::AlreadyExists.into());
    }
    staging.mkdir_at(&stage, 0o700)?;
    let temporary = staging.open_dir(&stage)?;
    let archive = temporary.stable_path()?.join("package.zip");
    let workflow = temporary.stable_path()?.join("workflow");
    let prepare = (|| {
        if let Some(manifest) = synthesized {
            let authored = temporary.stable_path()?.join("authored");
            pack_archive_with_method(&request.source, &archive, ArchiveMethod::Store)?;
            extract_archive(&archive, &authored)?;
            temporary.unlink_at("package.zip")?;
            let captured = temporary.open_dir("authored")?;
            for name in [NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST] {
                if stat_optional(&captured, name)?.is_some() {
                    return Err(PublishError::DigestMismatch);
                }
            }
            captured.write_atomic(NOKO_MANIFEST, &manifest.bytes, 0o644)?;
            pack_package_archive(
                &authored,
                &archive,
                ArchiveMethod::Store,
                Some(&record.checksum),
            )?;
            remove_tree(&temporary, "authored", captured.identity())?;
        } else {
            pack_package_archive(
                &request.source,
                &archive,
                ArchiveMethod::Store,
                Some(&record.checksum),
            )?;
        }
        extract_package_archive(&archive, &workflow)?;
        if inspect_pinned_package(&temporary.open_dir("workflow")?)?.digest() != record.checksum {
            return Err(PublishError::DigestMismatch);
        }
        temporary.copy_tree("workflow", packages, &stage)?;
        working.require_configured_path_identity()?;
        Ok::<(), PublishError>(())
    })();
    let cleanup = remove_tree(&staging, &stage, temporary.identity());
    if let Err(error) = prepare {
        // A failed copy does not expose the created directory's identity.
        // Leave it for recovery rather than removing an unverified entry.
        cleanup?;
        return Err(error);
    }
    cleanup?;
    // The registry layout wraps each package under a workflow directory.
    let wrapper = format!(".noko-publish-wrapper-{nonce}");
    packages.mkdir_at(&wrapper, 0o700)?;
    packages.rename_exclusive(&stage, &format!("{wrapper}/workflow"))?;
    packages.rename_exclusive(&wrapper, &stage)?;
    let staged = packages.open_dir(&stage)?;
    let staged_tree =
        owned_tree(packages, &stage)?.ok_or(noko_fsafe::FsafeError::IdentityChanged)?;
    require_directory_child(packages, &stage, &staged)?;
    let mut published_projections = super::projections::PublishedProjections::default();
    let result = (|| {
        let copy = staged.open_dir("workflow")?;
        if inspect_pinned_package(&copy)?.digest() != record.checksum {
            return Err(PublishError::DigestMismatch);
        }
        source.require_configured_path_identity()?;
        guard.require_current_lock()?;
        registry.require_configured_path_identity()?;
        require_directory_child(root, "packages", packages)?;
        require_directory_child(root, "registry", &records)?;
        require_directory_child(working_root, ".noko", &staging)?;
        require_tree(packages, &stage, Some(&staged_tree))?;
        require_tree(packages, &key, original.as_ref())?;
        if let Some(original) = &original {
            packages.rename_exclusive(&key, &backup)?;
            require_tree(packages, &backup, Some(original))?;
        }
        if let Err(e) = packages.rename_exclusive(&stage, &key) {
            if let Some(original) = &original {
                require_tree(packages, &backup, Some(original))?;
                packages.rename_exclusive(&backup, &key)?;
            }
            return Err(e.into());
        }
        require_tree(packages, &key, Some(&staged_tree))?;
        let mut published_record = None;
        let mut record_not_published = true;
        let mut published_index = None;
        let mut projection_failed = false;
        let apply = (|| {
            let mut bytes = serde_json::to_vec_pretty(record)?;
            bytes.push(b'\n');
            if stat_optional(&records, &record_name)? != old_record_stat
                || old_file(&records, &record_name)? != old_record
            {
                return Err(noko_fsafe::FsafeError::IdentityChanged.into());
            }
            let outcome = replace::publish_file_observed(
                &records,
                &record_name,
                old_record_stat,
                old_record.as_ref(),
                &bytes,
                0o644,
                || {
                    guard.require_current_lock()?;
                    registry.require_configured_path_identity()?;
                    require_directory_child(root, "registry", &records)
                },
            );
            let (identity, mode) = match outcome {
                Ok(value) => value,
                Err(replace::RecordWriteFailure::NotPublished(error)) => return Err(error),
                Err(replace::RecordWriteFailure::Uncertain(error)) => {
                    record_not_published = false;
                    return Err(PublishError::RecordPublicationUncertain(Box::new(error)));
                }
            };
            published_record = Some((identity, (bytes, mode)));
            update_index(
                &request.registry_root,
                &request.registry_id,
                request.registry_url.as_deref(),
                IndexMode::Write,
            )?;
            published_index = Some((
                root.stat_at(INDEX_NAME)?.info.identity,
                old_file(root, INDEX_NAME)?,
            ));
            published_projections = match super::projections::write(
                &staging,
                projections,
                &projection_preimages,
                request.force,
            ) {
                Ok(written) => written,
                Err(super::projections::WriteFailure::Restored(error)) => {
                    projection_failed = true;
                    return Err(error);
                }
                Err(super::projections::WriteFailure::Uncertain { source, rollback }) => {
                    return Err(PublishError::ProjectionRollbackUncertain { source, rollback });
                }
            };
            Ok::<(), PublishError>(())
        })();
        if let Err(error) = apply {
            // A failed record write can leave valuable evidence. Restore
            // the package only with proof that our trust record never went live.
            let Some((record_identity, record_bytes)) = published_record else {
                if record_not_published {
                    let restore = (|| {
                        guard.require_current_lock()?;
                        registry.require_configured_path_identity()?;
                        working.require_configured_path_identity()?;
                        require_directory_child(root, "packages", packages)?;
                        require_directory_child(root, "registry", &records)?;
                        require_tree(packages, &key, Some(&staged_tree))?;
                        require_tree(packages, &backup, original.as_ref())?;
                        packages.rename_exclusive(&key, &stage)?;
                        require_tree(packages, &stage, Some(&staged_tree))?;
                        if let Some(original) = &original {
                            packages.rename_exclusive(&backup, &key)?;
                            require_tree(packages, &key, Some(original))?;
                        }
                        packages.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
                        Ok::<(), PublishError>(())
                    })();
                    if let Err(rollback) = restore {
                        return Err(PublishError::RecordPackageRollbackFailed {
                            source: Box::new(error),
                            rollback: Box::new(rollback),
                        });
                    }
                }
                return Err(error);
            };
            if matches!(error, PublishError::ProjectionRollbackUncertain { .. }) {
                return Err(error);
            }
            let restore_registry = (|| -> Result<(), PublishError> {
                let require_bindings = || -> Result<(), PublishError> {
                    guard.require_current_lock()?;
                    registry.require_configured_path_identity()?;
                    working.require_configured_path_identity()?;
                    require_directory_child(root, "packages", packages)?;
                    require_directory_child(root, "registry", &records)?;
                    require_directory_child(working_root, ".noko", &staging)
                };
                let require_record_publication = || -> Result<(), PublishError> {
                    if records.stat_at(&record_name)?.info.identity != record_identity
                        || old_file(&records, &record_name)?.as_ref() != Some(&record_bytes)
                    {
                        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
                    }
                    Ok(())
                };
                let require_index_publication = || -> Result<(), PublishError> {
                    let unchanged = if let Some((identity, bytes)) = &published_index {
                        root.stat_at(INDEX_NAME)?.info.identity == *identity
                            && old_file(root, INDEX_NAME)? == *bytes
                    } else {
                        stat_optional(root, INDEX_NAME)? == old_index_stat
                            && old_file(root, INDEX_NAME)? == old_index
                    };
                    if !unchanged {
                        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
                    }
                    Ok(())
                };
                require_bindings()?;
                require_tree(packages, &key, Some(&staged_tree))?;
                require_tree(packages, &backup, original.as_ref())?;
                require_record_publication()?;
                require_index_publication()?;
                packages.rename_exclusive(&key, &stage)?;
                require_tree(packages, &stage, Some(&staged_tree))?;
                if let Some(original) = &original {
                    require_tree(packages, &backup, Some(original))?;
                    packages.rename_exclusive(&backup, &key)?;
                }
                packages.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
                let require_restored_package = || -> Result<(), PublishError> {
                    require_tree(packages, &key, original.as_ref())?;
                    require_tree(packages, &backup, None)?;
                    require_tree(packages, &stage, Some(&staged_tree))
                };
                require_bindings()?;
                require_restored_package()?;
                require_record_publication()?;
                require_index_publication()?;
                restore_file(
                    &records,
                    &record_name,
                    records.identity(),
                    record_identity,
                    Some(&record_bytes),
                    old_record.as_ref(),
                )?;
                let restored_record = stat_optional(&records, &record_name)?;
                let require_restored_record = || -> Result<(), PublishError> {
                    if stat_optional(&records, &record_name)? != restored_record
                        || old_file(&records, &record_name)? != old_record
                        || stat_optional(&records, &record_name)? != restored_record
                    {
                        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
                    }
                    Ok(())
                };
                if let Some((identity, bytes)) = &published_index {
                    require_bindings()?;
                    require_restored_package()?;
                    require_restored_record()?;
                    require_index_publication()?;
                    restore_file(
                        root,
                        INDEX_NAME,
                        root.identity(),
                        *identity,
                        bytes.as_ref(),
                        old_index.as_ref(),
                    )?;
                }
                require_bindings()?;
                require_restored_package()?;
                require_restored_record()?;
                if old_file(root, INDEX_NAME)? != old_index {
                    return Err(noko_fsafe::FsafeError::IdentityChanged.into());
                }
                Ok(())
            })();
            if let Err(rollback) = restore_registry {
                return Err(if projection_failed {
                    PublishError::ProjectionRollbackUncertain {
                        source: Box::new(error),
                        rollback: Some(Box::new(rollback)),
                    }
                } else {
                    rollback
                });
            }
            return Err(error);
        }
        Ok(())
    })();
    if result.is_ok() && stat_optional(packages, &stage)?.is_some() {
        remove_owned_tree(packages, &stage, &staged_tree)?;
    }
    result?;
    let mut files = vec![
        FilePreimage {
            path: "@index".into(),
            bytes: old_index,
            published: root.stat_at(INDEX_NAME)?.info.identity,
            parent: root.identity(),
            after: old_file(root, INDEX_NAME)?,
        },
        FilePreimage {
            path: format!("@record/{record_name}"),
            bytes: old_record,
            published: records.stat_at(&record_name)?.info.identity,
            parent: records.identity(),
            after: old_file(&records, &record_name)?,
        },
    ];
    for postimage in published_projections.files {
        let bytes = projection_preimages
            .iter()
            .find(|(name, _, _)| name == &postimage.path)
            .ok_or(noko_fsafe::FsafeError::IdentityChanged)?
            .2
            .clone();
        files.push(FilePreimage {
            path: postimage.path,
            bytes,
            published: postimage.identity,
            parent: postimage.parent,
            after: Some(postimage.data),
        });
    }
    let registry_projection = staging.open_dir("package-registry")?;
    let retained_packages = root.open_dir("packages")?;
    Ok(LocalPublication {
        registry,
        working,
        guard,
        packages: retained_packages,
        records,
        staging,
        registry_projection,
        key,
        backup,
        original,
        published: staged_tree,
        files,
        created_registry_dirs,
        created_projection_dirs: published_projections.created_dirs,
    })
}

#[cfg(all(test, unix))]
mod late_record_tests;
