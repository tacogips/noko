use std::{
    fs::File,
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FileKind, FsafeError, Root, StatInfo, current_euid, split_leaf, split_rel};

use super::{LifecycleError, MAX_PLUGIN_MANIFEST_BYTES};

pub(super) struct PinnedDirectory {
    path: PathBuf,
    root: Root,
}

impl PinnedDirectory {
    pub(super) fn open(path: &Path) -> Result<Self, LifecycleError> {
        let text = path.to_str().ok_or(LifecycleError::InvalidSource)?;
        if !path.is_absolute()
            || path.file_name().is_none()
            || text.chars().any(char::is_control)
            || noko_fsafe::clean_lexical(text) != text
        {
            return Err(LifecycleError::InvalidSource);
        }
        let root = Root::open(path, true, None)?;
        verify_directory(&root)?;
        Ok(Self {
            path: path.to_path_buf(),
            root,
        })
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    pub(super) fn root(&self) -> &Root {
        &self.root
    }

    pub(super) fn pin(
        self: &Arc<Self>,
        relative: &str,
        executable: bool,
    ) -> Result<PinnedFile, LifecycleError> {
        self.require_current()?;
        let (directory, leaf) = split_leaf(relative)?;
        let parent = self.open_parent(&directory)?;
        let expected = parent.stat_at(&leaf)?;
        let metadata = expected.info;
        if metadata.kind != FileKind::Regular
            || metadata.nlink != 1
            || !trusted_owner_and_mode(metadata.uid, metadata.mode)
            || (executable && (metadata.mode & 0o6000 != 0 || metadata.mode & 0o111 == 0))
        {
            return Err(LifecycleError::InvalidSource);
        }
        let file = open_pinned_file(&parent, &leaf, expected, executable)?;
        let pin = PinnedFile {
            root: Arc::clone(self),
            parent,
            path: self.path.join(relative),
            directory,
            leaf,
            file,
            expected,
        };
        pin.require_current()?;
        Ok(pin)
    }

    pub(super) fn require_current(&self) -> Result<(), LifecycleError> {
        self.root.require_identity()?;
        let configured = Root::open(&self.path, true, None)?;
        if configured.identity() != self.root.identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        verify_directory(&self.root)
    }

    fn open_parent(&self, rel: &str) -> Result<Root, LifecycleError> {
        let mut current = self.root.open_dir("")?;
        for component in split_rel(rel)? {
            current = current.open_dir(&component)?;
            verify_directory(&current)?;
        }
        Ok(current)
    }
}

pub(super) struct PinnedFile {
    root: Arc<PinnedDirectory>,
    parent: Root,
    path: PathBuf,
    directory: String,
    leaf: String,
    file: File,
    expected: StatInfo,
}

impl PinnedFile {
    pub(super) fn identity(&self) -> noko_fsafe::Identity {
        self.expected.info.identity
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    pub(super) fn require_current(&self) -> Result<(), LifecycleError> {
        self.root.require_current()?;
        let current_parent = self.root.open_parent(&self.directory)?;
        if current_parent.identity() != self.parent.identity()
            || current_parent.stat_at(&self.leaf)? != self.expected
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        verify_leaf_fd(&self.file, self.expected)
    }

    pub(super) fn read_manifest(&self) -> Result<Vec<u8>, LifecycleError> {
        self.require_current()?;
        if self.expected.info.size > MAX_PLUGIN_MANIFEST_BYTES {
            return Err(FsafeError::TooLarge.into());
        }
        let mut bytes = vec![0; self.expected.info.size as usize];
        read_manifest_at_start(&self.file, &mut bytes)?;
        self.require_current()?;
        Ok(bytes)
    }

    pub(super) fn read_binary(&self) -> Result<Vec<u8>, LifecycleError> {
        self.require_current()?;
        if self.expected.info.size > 256 * 1024 * 1024 {
            return Err(FsafeError::TooLarge.into());
        }
        let mut bytes = vec![0; self.expected.info.size as usize];
        read_manifest_at_start(&self.file, &mut bytes)?;
        self.require_current()?;
        Ok(bytes)
    }
}

fn verify_directory(root: &Root) -> Result<(), LifecycleError> {
    let info = root.stat_at("")?.info;
    if info.kind != FileKind::Directory || !trusted_owner_and_mode(info.uid, info.mode) {
        return Err(LifecycleError::InvalidSource);
    }
    require_directory_acl(root)
}

fn trusted_owner_and_mode(uid: u32, mode: u32) -> bool {
    (uid == 0 || uid == current_euid()) && mode & 0o022 == 0
}

#[cfg(unix)]
pub(super) fn open_directory_fd(root: &Root) -> Result<File, LifecycleError> {
    use rustix::fs::{self, Mode, OFlags};
    use std::os::unix::fs::MetadataExt;

    let directory = File::from(
        fs::open(
            root.stable_path()?,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|error| file_error("open plugin directory", error))?,
    );
    let info = directory
        .metadata()
        .map_err(|error| file_error("stat plugin directory", error))?;
    let expected = root.identity();
    if (info.dev(), info.ino()) != (expected.dev, expected.ino) {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(directory)
}

#[cfg(unix)]
fn require_directory_acl(root: &Root) -> Result<(), LifecycleError> {
    if noko_fsafe::has_extended_acl(open_directory_fd(root)?)? {
        return Err(LifecycleError::InvalidSource);
    }
    Ok(())
}

#[cfg(unix)]
fn open_pinned_file(
    parent: &Root,
    leaf: &str,
    expected: StatInfo,
    executable: bool,
) -> Result<File, LifecycleError> {
    use rustix::fs::{self, Access, AtFlags, Mode, OFlags};

    let directory = open_directory_fd(parent)?;
    let file = File::from(
        fs::openat(
            &directory,
            leaf,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|error| file_error("open plugin file", error))?,
    );
    verify_leaf_fd(&file, expected)?;
    if executable {
        fs::accessat(&directory, leaf, Access::EXEC_OK, AtFlags::EACCESS)
            .map_err(|error| file_error("check plugin executable", error))?;
    }
    Ok(file)
}

#[cfg(unix)]
fn verify_leaf_fd(file: &File, expected: StatInfo) -> Result<(), LifecycleError> {
    use std::os::unix::fs::MetadataExt;

    let actual = file
        .metadata()
        .map_err(|error| file_error("stat plugin file", error))?;
    let info = expected.info;
    let mtime_ns = i128::from(actual.mtime()) * 1_000_000_000 + i128::from(actual.mtime_nsec());
    if !actual.is_file()
        || (actual.dev(), actual.ino()) != (info.identity.dev, info.identity.ino)
        || actual.uid() != info.uid
        || actual.mode() & 0o7777 != info.mode & 0o7777
        || actual.nlink() != info.nlink
        || actual.size() != info.size
        || mtime_ns != expected.mtime_ns
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    if noko_fsafe::has_extended_acl(file)? {
        return Err(LifecycleError::InvalidSource);
    }
    Ok(())
}

#[cfg(unix)]
fn read_manifest_at_start(file: &File, bytes: &mut [u8]) -> Result<(), LifecycleError> {
    use std::os::unix::fs::FileExt;

    file.read_exact_at(bytes, 0)
        .map_err(|error| file_error("read plugin manifest", error).into())
}

#[cfg(unix)]
fn file_error(operation: &'static str, error: impl Into<std::io::Error>) -> FsafeError {
    FsafeError::Io {
        op: operation,
        path: String::new(),
        source: error.into(),
    }
}

#[cfg(not(unix))]
fn require_directory_acl(_root: &Root) -> Result<(), LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(not(unix))]
fn open_pinned_file(
    _parent: &Root,
    _leaf: &str,
    _expected: StatInfo,
) -> Result<File, LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(not(unix))]
fn verify_leaf_fd(_file: &File, _expected: StatInfo) -> Result<(), LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(not(unix))]
fn read_manifest_at_start(_file: &File, _bytes: &mut [u8]) -> Result<(), LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn binary_descriptor_rejects_path_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let binary = root.join("plugin");
        std::fs::write(&binary, b"original").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        let directory = Arc::new(PinnedDirectory::open(&root).unwrap());
        let pinned = directory.pin("plugin", true).unwrap();
        assert_eq!(pinned.read_binary().unwrap(), b"original");
        let replacement = root.join("replacement");
        std::fs::write(&replacement, b"original").unwrap();
        std::fs::set_permissions(&replacement, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::rename(replacement, binary).unwrap();
        assert!(pinned.read_binary().is_err());
    }
}
