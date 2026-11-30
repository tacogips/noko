//! Pure-Rust, bounded ZIP package archives.

#[cfg(unix)]
#[path = "archive_fs.rs"]
mod filesystem;
#[cfg(unix)]
#[path = "archive_reader.rs"]
mod reader;
#[cfg(unix)]
#[path = "archive_writer.rs"]
mod writer;
#[cfg(unix)]
#[path = "archive_zip64.rs"]
mod zip64;

use std::{
    io,
    path::{Path, PathBuf},
};
#[cfg(unix)]
use {icu_normalizer::ComposingNormalizer, std::collections::HashMap};

/// Maximum number of entries accepted from a central directory.
pub const MAX_ENTRIES: usize = 100_000;
/// Maximum decoded bytes in a single entry.
pub const MAX_ENTRY_BYTES: u64 = 1024 * 1024 * 1024;
/// Maximum cumulative decoded bytes in an archive.
pub const MAX_EXPANDED_BYTES: u64 = 4 * 1024 * 1024 * 1024;

/// Archive input or filesystem failure.
#[derive(Debug, thiserror::Error)]
pub enum ArchiveError {
    /// Malformed, unsupported, unsafe, or inconsistent archive.
    #[error("invalid or unsupported package archive")]
    InvalidArchive,
    /// The archive exceeds its configured resource limits.
    #[error("archive exceeds resource limits")]
    LimitExceeded,
    /// Two paths normalize to the same Unicode spelling.
    #[error("duplicate normalized path {normalized}: {first_raw:?} and {second_raw:?}")]
    DuplicateNormalizedPath {
        /// The shared NFC spelling.
        normalized: String,
        /// Original spelling encountered first.
        first_raw: String,
        /// Conflicting original spelling.
        second_raw: String,
    },
    /// No workflow or plugin manifest marker was found at a package root.
    #[error("archive does not contain a package root")]
    MissingPackageRoot,
    /// Multiple top-level directories prevent selecting an unwrapped package root.
    #[error("archive does not contain a unique package wrapper directory")]
    AmbiguousPackageRoot,
    /// The staged package failed typed manifest or inventory inspection.
    #[error(transparent)]
    Package(#[from] crate::integrity::IntegrityError),
    /// The computed v1 digest differs from a declared or supplied digest.
    #[error("staged package integrity digest does not match")]
    DigestMismatch,
    /// A legacy manifest is available for read-only inspection.
    #[error("legacy riela packages may be inspected but cannot be emitted by checked pack")]
    LegacyReadOnly,
    /// A package action references an executable outside the hashed payload.
    #[error("staged package contains an action executable outside its verified payload")]
    UncoveredAction,
    /// Filesystem operation failed.
    #[error("archive filesystem operation failed: {0}")]
    Io(#[from] io::Error),
    /// Filesystem safety check failed.
    #[error("unsafe archive tree: {0}")]
    Unsafe(#[from] noko_fsafe::FsafeError),
    /// Publication succeeded, but post-publication cleanup or durability was not confirmed.
    #[error("archive output was published but cleanup or durability could not be verified: {0}")]
    Published(#[source] noko_fsafe::FsafeError),
}

/// Extract into a new directory, publishing only after every entry verifies.
pub fn extract_archive(archive: &Path, destination: &Path) -> Result<(), ArchiveError> {
    #[cfg(unix)]
    {
        filesystem::extract(archive, destination, MAX_EXPANDED_BYTES, false).map(drop)
    }
    #[cfg(not(unix))]
    {
        let _ = (archive, destination);
        Err(noko_fsafe::FsafeError::Unsupported.into())
    }
}

/// Extract a package and return the root-level or single wrapped package root.
///
/// Select and inspect the package's typed manifests and workflow definitions
/// before publication. A caller can inspect legacy packages through this
/// path. Trusted-digest comparison belongs to the package consumer.
pub fn extract_package_archive(
    archive: &Path,
    destination: &Path,
) -> Result<PathBuf, ArchiveError> {
    #[cfg(unix)]
    {
        filesystem::extract(archive, destination, MAX_EXPANDED_BYTES, true)
    }
    #[cfg(not(unix))]
    {
        let _ = (archive, destination);
        Err(noko_fsafe::FsafeError::Unsupported.into())
    }
}

/// Compression for regular files written by the package archive packer.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ArchiveMethod {
    /// Store original bytes without compression.
    #[default]
    Store,
    /// Use ZIP raw Deflate compression.
    Deflate,
}

/// Pack an authored file tree into a new Store-method ZIP or ZIP64 archive.
pub fn pack_archive(source: &Path, archive: &Path) -> Result<(), ArchiveError> {
    pack_archive_with_method(source, archive, ArchiveMethod::Store)
}

/// Pack a new ZIP or ZIP64 archive using the selected regular-file method.
pub fn pack_archive_with_method(
    source: &Path,
    archive: &Path,
    method: ArchiveMethod,
) -> Result<(), ArchiveError> {
    #[cfg(unix)]
    {
        writer::pack(source, archive, method)
    }
    #[cfg(not(unix))]
    {
        let _ = (source, archive, method);
        Err(noko_fsafe::FsafeError::Unsupported.into())
    }
}

/// Pack and inspect the exact staged package before publishing a ZIP or ZIP64
/// archive. Compare the computed v1 SHA-256 against any current declaration
/// and any independently supplied `trusted_digest`. Return the computed v1
/// digest on success, including for plugin-only packages with no declaration.
pub fn pack_package_archive(
    source: &Path,
    archive: &Path,
    method: ArchiveMethod,
    trusted_digest: Option<&str>,
) -> Result<String, ArchiveError> {
    #[cfg(unix)]
    {
        writer::pack_package(source, archive, method, trusted_digest)
    }
    #[cfg(not(unix))]
    {
        let _ = (source, archive, method, trusted_digest);
        Err(noko_fsafe::FsafeError::Unsupported.into())
    }
}

#[cfg(unix)]
fn path_name(raw: &[u8], directory: bool) -> Result<&str, ArchiveError> {
    let name = std::str::from_utf8(raw).map_err(|_| ArchiveError::InvalidArchive)?;
    let name = if directory {
        name.strip_suffix('/').ok_or(ArchiveError::InvalidArchive)?
    } else {
        name
    };
    if name.len() > 4096 || name.split('/').count() > 128 {
        return Err(ArchiveError::LimitExceeded);
    }
    if !noko_fsafe::valid_rel(name) || name.contains(['\\', ':']) {
        return Err(ArchiveError::InvalidArchive);
    }
    Ok(name)
}

#[cfg(unix)]
#[derive(Default)]
struct Paths {
    paths: HashMap<String, PathRecord>,
    bytes: usize,
}

#[cfg(unix)]
struct PathRecord {
    spelling: String,
    directory: bool,
    explicit: bool,
}

#[cfg(unix)]
impl Paths {
    fn insert(&mut self, path: &str, directory: bool) -> Result<(), ArchiveError> {
        use std::collections::hash_map::Entry;
        const MAX_NAME_BYTES: usize = 64 * 1024 * 1024;
        let nfc = ComposingNormalizer::new_nfc();
        for index in path
            .match_indices('/')
            .map(|(index, _)| index)
            .chain([path.len()])
        {
            let spelling = &path[..index];
            let name = nfc.normalize(spelling).into_owned();
            let explicit = index == path.len();
            let directory = directory || !explicit;
            let needs_space = self.paths.len() >= MAX_ENTRIES * 2;
            match self.paths.entry(name) {
                Entry::Occupied(entry) => {
                    let normalized = entry.key();
                    let record = entry.get();
                    if record.spelling != spelling || (explicit && record.explicit) {
                        return Err(ArchiveError::DuplicateNormalizedPath {
                            normalized: normalized.clone(),
                            first_raw: record.spelling.clone(),
                            second_raw: spelling.to_owned(),
                        });
                    }
                    if record.directory != directory {
                        return Err(ArchiveError::InvalidArchive);
                    }
                    if explicit {
                        entry.into_mut().explicit = true;
                    }
                }
                Entry::Vacant(entry) => {
                    self.bytes += spelling.len() + entry.key().len();
                    if self.bytes > MAX_NAME_BYTES || needs_space {
                        return Err(ArchiveError::LimitExceeded);
                    }
                    entry.insert(PathRecord {
                        spelling: spelling.to_owned(),
                        directory,
                        explicit,
                    });
                }
            }
        }
        Ok(())
    }
}

#[cfg(unix)]
fn crc32_update(mut crc: u32, bytes: &[u8]) -> u32 {
    const fn table() -> [u32; 256] {
        let mut result = [0; 256];
        let mut byte = 0;
        while byte < result.len() {
            let mut value = byte as u32;
            let mut bit = 0;
            while bit < 8 {
                value = (value >> 1) ^ (0xedb8_8320 & 0u32.wrapping_sub(value & 1));
                bit += 1;
            }
            result[byte] = value;
            byte += 1;
        }
        result
    }
    const LOOKUP: [u32; 256] = table();
    for &byte in bytes {
        crc = (crc >> 8) ^ LOOKUP[((crc ^ u32::from(byte)) & 0xff) as usize];
    }
    crc
}
