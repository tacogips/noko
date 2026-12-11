//! Read-only materialization into a private, automatically removed staging tree.
pub mod registry;
use crate::{
    archive::{self, ArchiveError},
    github::{self, GitHubError, GitHubSource},
    integrity::{self, IntegrityError, PackageInspection},
    lockfile::{LockEntry, LockSource, LockfileError},
    manifest::PackageKind,
};
use noko_procrun::ProcessRunner;
use std::{
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
};

/// Materialization failed before a tree could be returned.
#[derive(Debug, thiserror::Error)]
pub enum MaterializeError {
    #[error(transparent)]
    Fsafe(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Installed(#[from] crate::installed::InstalledError),
    #[error("staging I/O: {0}")]
    Io(#[from] io::Error),
    #[error(transparent)]
    Archive(#[from] ArchiveError),
    #[error(transparent)]
    Integrity(#[from] IntegrityError),
    #[error(transparent)]
    Lock(#[from] LockfileError),
    #[error(transparent)]
    GitHub(#[from] GitHubError),
    #[error(transparent)]
    Index(#[from] crate::index::IndexError),
    #[error(transparent)]
    Download(#[from] registry::DownloadError),
    #[error("package ci lock mismatch")]
    LockMismatch,
    #[error("package checksum mismatch or uncovered action")]
    InvalidPackage,
    #[error("archive digest mismatch")]
    ArchiveDigestMismatch,
}

/// Owns the private staging directory for the lifetime of its inspection.
#[derive(Debug)]
pub struct Materialized {
    stage: Stage,
    root: PathBuf,
    inspection: PackageInspection,
    source: LockSource,
    registry_id: Option<String>,
}
impl Materialized {
    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn inspection(&self) -> &PackageInspection {
        &self.inspection
    }
    pub fn registry_id(&self) -> Option<&str> {
        self.registry_id.as_deref()
    }
    /// Attach the selected registry identity to an archive downloaded from that registry.
    pub fn with_registry_id(mut self, registry_id: &str) -> Result<Self, MaterializeError> {
        if self.source.kind != "Registry" || !crate::registries::valid_registry_id(registry_id) {
            return Err(MaterializeError::LockMismatch);
        }
        self.registry_id = Some(registry_id.to_owned());
        Ok(self)
    }
    pub fn source(&self) -> &LockSource {
        &self.source
    }
    /// The directory that owns the tree, useful for monitoring cleanup.
    pub fn staging_directory(&self) -> &Path {
        self.stage.path()
    }
}
struct Stage(Option<noko_fsafe::Container>);
impl std::fmt::Debug for Stage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Stage").field(&self.path()).finish()
    }
}
impl Stage {
    fn new(parent: &Path) -> Result<Self, MaterializeError> {
        Ok(Self(Some(noko_fsafe::Container::create(
            parent,
            "noko-materialize-",
        )?)))
    }
    fn path(&self) -> &Path {
        self.container().path()
    }
    fn container(&self) -> &noko_fsafe::Container {
        self.0.as_ref().expect("stage exists until drop")
    }
}
impl Drop for Stage {
    fn drop(&mut self) {
        if let Some(container) = self.0.take() {
            let _ = container.destroy();
        }
    }
}
fn provenance(kind: &str, reference: Option<String>) -> LockSource {
    LockSource {
        kind: kind.into(),
        reference,
        git_revision: None,
        archive_digest_algorithm: None,
        archive_digest: None,
    }
}
fn finish(
    stage: Stage,
    root: PathBuf,
    source: LockSource,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    let inspection = integrity::inspect_package(&root)?;
    if inspection.declared_checksum_matches() == Some(false)
        || !inspection.action_payloads_covered()
    {
        return Err(MaterializeError::InvalidPackage);
    }
    if let Some(entry) = expected {
        let manifests = inspection.manifests();
        let (name, version, kind) = if let Some((_, workflow)) = &manifests.workflow {
            (
                workflow.name.as_str(),
                workflow.version.as_deref(),
                workflow.kind,
            )
        } else if let Some(plugin) = &manifests.plugin {
            (
                plugin.id.as_str(),
                Some(plugin.version.as_str()),
                PackageKind::Plugin,
            )
        } else {
            return Err(MaterializeError::LockMismatch);
        };
        if entry.name != name || entry.version.as_deref() != version || entry.kind != kind {
            return Err(MaterializeError::LockMismatch);
        }
        entry.verify_digest(inspection.digest())?;
    }
    Ok(Materialized {
        registry_id: None,
        stage,
        root,
        inspection,
        source,
    })
}
/// The `Source` lock reference from a lockfile root to a source directory.
/// Both paths must be canonical.
pub(crate) fn relative_reference(base: &Path, target: &Path) -> PathBuf {
    let mut from = base.components().peekable();
    let mut to = target.components().peekable();
    while from.peek().is_some() && from.peek() == to.peek() {
        from.next();
        to.next();
    }
    let mut relative = PathBuf::new();
    for _ in from {
        relative.push("..");
    }
    relative.extend(to);
    if relative.as_os_str().is_empty() {
        relative.push(".");
    }
    relative
}
/// Copy a local source via the bounded checked archive implementation.
pub fn source(
    source: &Path,
    staging_parent: &Path,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    let source_path = source.canonicalize()?;
    let base = staging_parent.canonicalize()?;
    let reference = relative_reference(&base, &source_path)
        .to_str()
        .ok_or(MaterializeError::LockMismatch)?
        .to_owned();
    if let Some(entry) = expected
        && (entry.source.kind != "Source" || entry.source.reference.as_deref() != Some(&reference))
    {
        return Err(MaterializeError::LockMismatch);
    }
    let original = integrity::inspect_package(source)?;
    let stage = Stage::new(staging_parent)?;
    let archive_path = stage.path().join("source.zip");
    archive::pack_archive(source, &archive_path)?;
    let root = archive::extract_package_archive(&archive_path, &stage.path().join("tree"))?;
    let result = finish(stage, root, provenance("Source", Some(reference)), expected)?;
    if original.digest() != result.inspection.digest() {
        return Err(MaterializeError::InvalidPackage);
    }
    Ok(result)
}
/// Materialize a directory selected from a named local registry, preserving its provenance.
pub fn registry_directory(
    source_path: &Path,
    registry_root: &Path,
    staging_parent: &Path,
    registry_id: &str,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    let relative = source_path
        .strip_prefix(registry_root)
        .map_err(|_| MaterializeError::LockMismatch)?;
    if relative.as_os_str().is_empty()
        || relative
            .components()
            .any(|c| !matches!(c, std::path::Component::Normal(_)))
    {
        return Err(MaterializeError::LockMismatch);
    }
    let reference = relative.to_str().ok_or(MaterializeError::LockMismatch)?;
    if let Some(entry) = expected
        && (entry.registry.as_deref() != Some(registry_id)
            || entry.source.kind != "Registry"
            || entry.source.reference.as_deref() != Some(reference)
            || entry.source.archive_digest.is_some())
    {
        return Err(MaterializeError::LockMismatch);
    }
    let mut result = source(source_path, staging_parent, None)?;
    if let Some(entry) = expected {
        entry.verify_digest(result.inspection.digest())?;
    }
    result.source = provenance("Registry", Some(reference.into()));
    result.registry_id = Some(registry_id.into());
    Ok(result)
}

/// Expand a caller-sealed archive, checking its exact bytes independently of its tree digest.
pub fn archive(
    archive_path: &Path,
    staging_parent: &Path,
    expected_archive_digest: Option<&str>,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    let stage = Stage::new(staging_parent)?;
    let reference = archive_path.to_string_lossy().into_owned();
    if let Some(entry) = expected
        && (entry.source.kind != "Archive"
            || entry.source.reference.as_deref() != Some(&reference)
            || entry.source.archive_digest_algorithm.as_deref() != Some("sha256")
            || entry.source.archive_digest.is_none())
    {
        return Err(MaterializeError::LockMismatch);
    }
    let staged_archive = stage.path().join("input.zip");
    let digest = copy_archive(archive_path, &staged_archive)?;
    if expected_archive_digest.is_some_and(|value| value != digest)
        || expected.is_some_and(|entry| entry.source.archive_digest.as_deref() != Some(&digest))
    {
        return Err(MaterializeError::ArchiveDigestMismatch);
    }
    let root = archive::extract_package_archive(&staged_archive, &stage.path().join("tree"))?;
    let mut source = provenance("Archive", Some(reference));
    source.archive_digest_algorithm = Some("sha256".into());
    source.archive_digest = Some(digest);
    finish(stage, root, source, expected)
}
#[cfg(unix)]
fn copy_archive(path: &Path, destination: &Path) -> Result<String, MaterializeError> {
    use crate::checked_file::CheckedFile;
    use std::fmt::Write as _;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or(MaterializeError::InvalidPackage)?;
    let root = noko_fsafe::Root::open(parent, false, None)?;
    let mut input = CheckedFile::open(&root, name, root.stat_at(name)?)?;
    let mut output = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(destination)?;
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let mut bytes = [0; 65536];
    loop {
        let n = input.file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        hash.update(&bytes[..n]);
        output.write_all(&bytes[..n])?;
    }
    input.verify(&root, name)?;
    let mut digest = String::from("sha256:");
    for byte in hash.finish().as_ref() {
        let _ = write!(digest, "{byte:02x}");
    }
    Ok(digest)
}
#[cfg(not(unix))]
fn copy_archive(_: &Path, _: &Path) -> Result<String, MaterializeError> {
    Err(MaterializeError::InvalidPackage)
}
/// Download a selected package from a caller-trusted registry index.
/// The index bytes must come from the already selected registry's trusted read seam.
pub async fn registry(
    index_bytes: &[u8],
    package_name: &str,
    staging_parent: &Path,
    downloader: &dyn registry::ArchiveDownloader,
    cancel: &tokio_util::sync::CancellationToken,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    let index = crate::index::read_subset(index_bytes)?;
    let selected = index
        .archive_entry(package_name)?
        .ok_or(MaterializeError::LockMismatch)?;
    let reference = selected.archive_url.as_str();
    if let Some(entry) = expected
        && (entry.name != package_name
            || entry.source.kind != "Registry"
            || entry.source.reference.as_deref() != Some(reference)
            || entry.source.archive_digest_algorithm.as_deref() != Some("sha256")
            || entry.source.archive_digest.as_deref() != Some(&selected.archive_sha256))
    {
        return Err(MaterializeError::LockMismatch);
    }
    let (stage, root, digest) = download_registry_archive(
        staging_parent,
        downloader,
        &selected.archive_url,
        &selected.archive_sha256,
        cancel,
    )
    .await?;
    let mut source = provenance("Registry", Some(reference.into()));
    source.archive_digest_algorithm = Some("sha256".into());
    source.archive_digest = Some(digest);
    let mut result = finish(stage, root, source, expected)?;
    let manifests = result.inspection.manifests();
    let actual_name = manifests
        .workflow
        .as_ref()
        .map(|(_, m)| m.name.as_str())
        .or_else(|| manifests.plugin.as_ref().map(|m| m.id.as_str()));
    if actual_name != Some(package_name) {
        return Err(MaterializeError::LockMismatch);
    }
    if let Some(registry_id) = expected.and_then(|entry| entry.registry.as_deref()) {
        result = result.with_registry_id(registry_id)?;
    }
    Ok(result)
}

#[cfg(unix)]
async fn download_registry_archive(
    parent: &Path,
    downloader: &dyn registry::ArchiveDownloader,
    url: &url::Url,
    expected: &str,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(Stage, PathBuf, String), MaterializeError> {
    use crate::checked_file::{CheckedFile, same_file};
    use noko_dirtxn::pinfs::PinnedRoot;
    use noko_fsafe::FsafeError;
    use std::{fmt::Write as _, os::unix::fs::OpenOptionsExt};

    const DOWNLOAD: &str = "download.zip";
    let pinned = PinnedRoot::open_from_slash(parent, false, None)?;
    let parent_root = pinned.root();
    let info = parent_root.stat_at("")?.info;
    if !(info.uid == 0 || info.uid == noko_fsafe::current_euid())
        || (info.mode & 0o022 != 0 && info.mode & 0o1000 == 0)
        || !noko_fsafe::staging_parent_acl_safe(&open_pinned_directory(parent_root)?)?
    {
        return Err(FsafeError::PermissiveMode.into());
    }
    let stage = Stage::new(&parent_root.stable_path()?)?;
    let container = stage.container();
    let stage_root = container.root();
    let name = stage
        .path()
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(FsafeError::InvalidPath)?;
    let verify_stage = || -> Result<(), FsafeError> {
        pinned.require_configured_path_identity()?;
        container.require_identity()?;
        if PinnedRoot::open_from_slash(parent, false, None)?
            .root()
            .identity()
            != parent_root.identity()
            || parent_root.stat_at(name)?.info.identity != stage_root.identity()
        {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    };
    verify_stage()?;
    if noko_fsafe::has_extended_acl(&open_pinned_directory(stage_root)?)? {
        return Err(FsafeError::PermissiveMode.into());
    }
    stage_root.write_atomic(DOWNLOAD, &[], 0o600)?;
    let initial = stage_root.stat_at(DOWNLOAD)?;
    let file_flags = rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
    let mut output = fs::OpenOptions::new()
        .write(true)
        .custom_flags(file_flags.bits() as i32)
        .open(stage_root.stable_path()?.join(DOWNLOAD))?;
    if !same_file(&output.metadata()?, initial) {
        return Err(FsafeError::IdentityChanged.into());
    }

    let mut bounded = BoundedWriter {
        file: &mut output,
        written: 0,
    };
    downloader
        .download(url, expected, &mut bounded, cancel)
        .await?;
    let written = bounded.written;
    if cancel.is_cancelled() {
        return Err(registry::DownloadError::Interrupted.into());
    }

    verify_stage()?;
    let observed = stage_root.stat_at(DOWNLOAD)?;
    if initial.info.identity != observed.info.identity
        || observed.info.size != written
        || observed.info.mode != initial.info.mode
        || observed.info.uid != initial.info.uid
        || observed.info.nlink != initial.info.nlink
        || !same_file(&output.metadata()?, observed)
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    // Check the staged bytes independently of the caller-injected downloader.
    // A checked read is bound to the exact file consumed by ZIP extraction.
    let mut input = CheckedFile::open(stage_root, DOWNLOAD, observed)?;
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let mut bytes = [0; 65536];
    let mut reader = (&mut input.file).take(written + 1);
    let mut read = 0u64;
    loop {
        if cancel.is_cancelled() {
            return Err(registry::DownloadError::Interrupted.into());
        }
        let count = reader.read(&mut bytes)?;
        if count == 0 {
            break;
        }
        read += count as u64;
        hash.update(&bytes[..count]);
    }
    if read != written {
        return Err(FsafeError::IdentityChanged.into());
    }
    let mut digest = String::from("sha256:");
    for byte in hash.finish().as_ref() {
        let _ = write!(digest, "{byte:02x}");
    }
    if digest != expected {
        return Err(MaterializeError::ArchiveDigestMismatch);
    }
    verify_stage()?;
    input.verify(stage_root, DOWNLOAD)?;
    let root =
        archive::extract_package_archive(&stage.path().join(DOWNLOAD), &stage.path().join("tree"))?;
    input.verify(stage_root, DOWNLOAD)?;
    verify_stage()?;
    Ok((stage, root, digest))
}

#[cfg(unix)]
fn open_pinned_directory(root: &noko_fsafe::Root) -> Result<fs::File, MaterializeError> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let flags =
        rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::DIRECTORY | rustix::fs::OFlags::NONBLOCK;
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(flags.bits() as i32)
        .open(root.stable_path()?)?;
    let info = root.stat_at("")?.info;
    let observed = file.metadata()?;
    if !observed.is_dir()
        || observed.dev() != info.identity.dev
        || observed.ino() != info.identity.ino
        || observed.mode() != info.mode
        || observed.uid() != info.uid
    {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(file)
}

#[cfg(not(unix))]
async fn download_registry_archive(
    _: &Path,
    _: &dyn registry::ArchiveDownloader,
    _: &url::Url,
    _: &str,
    _: &tokio_util::sync::CancellationToken,
) -> Result<(Stage, PathBuf, String), MaterializeError> {
    Err(MaterializeError::InvalidPackage)
}

#[cfg(unix)]
struct BoundedWriter<'a> {
    file: &'a mut fs::File,
    written: u64,
}
#[cfg(unix)]
impl Write for BoundedWriter<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let remaining = registry::MAX_ARCHIVE_BYTES.saturating_sub(self.written);
        if bytes.len() as u64 > remaining {
            return Err(io::Error::other("archive exceeds encoding bound"));
        }
        let count = self.file.write(bytes)?;
        self.written += count as u64;
        Ok(count)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

/// Checkout through an injected process runner; a supplied revision is replayed exactly.
///
/// This function is not cancellable. Callers holding a cancellation token must
/// use [`github_cancellable`].
pub async fn github(
    source_ref: &GitHubSource,
    staging_parent: &Path,
    revision: Option<&str>,
    runner: &dyn ProcessRunner,
    executable: &Path,
    expected: Option<&LockEntry>,
) -> Result<Materialized, MaterializeError> {
    github_cancellable(
        source_ref,
        staging_parent,
        revision,
        runner,
        executable,
        expected,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
}

/// Like [`github`], but `cancel` terminates a running git command and prevents
/// later ones.
pub async fn github_cancellable(
    source_ref: &GitHubSource,
    staging_parent: &Path,
    revision: Option<&str>,
    runner: &dyn ProcessRunner,
    executable: &Path,
    expected: Option<&LockEntry>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<Materialized, MaterializeError> {
    let reference = match (&source_ref.branch, &source_ref.package_path) {
        (Some(branch), Some(path)) => format!("{}/tree/{branch}/{path}", source_ref.clone_url()),
        _ => source_ref.clone_url(),
    };
    if let Some(entry) = expected
        && (entry.source.kind != "GitHub"
            || entry.source.reference.as_deref() != Some(&reference)
            || entry.source.git_revision.as_deref() != revision
            || revision.is_none())
    {
        return Err(MaterializeError::LockMismatch);
    }
    let stage = Stage::new(staging_parent)?;
    let checkout = github::checkout(
        source_ref,
        stage.path(),
        revision,
        runner,
        executable,
        cancel,
    )
    .await?;
    let root = checkout.package_directory;
    let mut provenance = provenance("GitHub", Some(reference));
    provenance.git_revision = Some(checkout.revision);
    finish(stage, root, provenance, expected)
}

/// Copy a specifically selected installed package while holding the store lock.
/// The lockfile is read while the same shared guard protects the source tree.
pub fn installed(
    packages_root: &Path,
    lockfile_root: &Path,
    name: &str,
    staging_parent: &Path,
) -> Result<Materialized, MaterializeError> {
    let reader = crate::installed::InstalledReader::new(
        packages_root.to_path_buf(),
        lockfile_root.to_path_buf(),
    );
    reader
        .with_plugin_package(name, |root, entry, original| {
            let path = root.stable_path()?;
            let mut result = source(&path, staging_parent, None)?;
            if result.inspection.digest() != original.digest() {
                return Err(MaterializeError::LockMismatch);
            }
            entry.verify_digest(result.inspection.digest())?;
            result.source = provenance("Installed", Some(name.into()));
            Ok(result)
        })?
        .ok_or(MaterializeError::LockMismatch)
}
