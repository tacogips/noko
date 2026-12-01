//! Private browser state whose cleanup is bound to the directory created for the launch.
use noko_fsafe::{
    Container, ContainerCreateError, FileKind, FsafeError, Root, SyncMode, current_euid,
};
use std::{
    fs, io,
    path::{Path, PathBuf},
};

const SCRIPT: &str = "bridge.py";

/// Validated and pinned authority for browser stage creation.
pub struct BrowserStageParent {
    root: Root,
    path: PathBuf,
}

impl BrowserStageParent {
    pub fn open(path: &Path) -> io::Result<Self> {
        let path = fs::canonicalize(path)?;
        let root = Root::open(&path, true, None).map_err(io_error)?;
        check_parent(&root)?;
        Ok(Self { root, path })
    }

    pub fn validate(&self) -> io::Result<()> {
        check_parent(&self.root)?;
        let current = Root::open(&self.path, true, None).map_err(io_error)?;
        if current.identity() != self.root.identity() {
            return Err(identity_changed());
        }
        Ok(())
    }

    pub fn create(self) -> io::Result<BrowserStage> {
        self.create_classified().map_err(|error| match error {
            BrowserStageCreateError::NoStage(error) | BrowserStageCreateError::Uncertain(error) => {
                error
            }
        })
    }

    /// Create a stage, classifying errors at the creation boundary.
    pub fn create_classified(self) -> Result<BrowserStage, BrowserStageCreateError> {
        self.validate().map_err(BrowserStageCreateError::NoStage)?;
        BrowserStage::create_pinned(self.root, self.path)
    }
}

/// A failed stage creation and whether a directory may remain.
#[derive(Debug)]
pub enum BrowserStageCreateError {
    /// No directory was created, or its identity-bound retirement was synced.
    NoStage(io::Error),
    /// A directory may remain and its admission slot must stay fenced.
    Uncertain(io::Error),
}

/// Owner of one newly created, identity-pinned browser directory.
pub struct BrowserStage {
    container: Container,
    parent: Root,
    name: String,
}

impl BrowserStage {
    /// Allocate a private stage and write the exact bridge through its pinned root.
    pub fn create(parent: &Path) -> io::Result<Self> {
        BrowserStageParent::open(parent)?.create()
    }

    fn create_pinned(parent: Root, directory: PathBuf) -> Result<Self, BrowserStageCreateError> {
        let pinned = parent
            .open_dir("")
            .map_err(io_error)
            .map_err(BrowserStageCreateError::NoStage)?;
        let container = Container::create_at_classified(pinned, "noko-publicweb-").map_err(
            |error| match error {
                ContainerCreateError::NoCreate(error) => {
                    BrowserStageCreateError::NoStage(io_error(error))
                }
                ContainerCreateError::Uncertain(error) => {
                    BrowserStageCreateError::Uncertain(io_error(error))
                }
            },
        )?;
        if container.path().parent() != Some(directory.as_path()) {
            return Err(BrowserStageCreateError::Uncertain(identity_changed()));
        }
        let name = container
            .path()
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or_else(|| BrowserStageCreateError::Uncertain(identity_changed()))?
            .to_owned();
        let stage = Self {
            container,
            parent,
            name,
        };
        stage
            .require_identity()
            .map_err(BrowserStageCreateError::Uncertain)?;
        if let Err(error) = stage.write_script(crate::BROWSER_BRIDGE_SCRIPT.as_bytes()) {
            stage.retire().map_err(BrowserStageCreateError::Uncertain)?;
            return Err(BrowserStageCreateError::NoStage(error));
        }
        Ok(stage)
    }

    #[must_use]
    pub fn directory(&self) -> &Path {
        self.container.path()
    }

    #[must_use]
    pub fn script(&self) -> PathBuf {
        self.directory().join(SCRIPT)
    }

    pub(super) fn root(&self) -> &Root {
        self.container.root()
    }

    fn write_script(&self, script: &[u8]) -> io::Result<()> {
        self.root()
            .write_atomic(SCRIPT, script, 0o400)
            .map_err(io_error)?;
        self.require_identity()
    }

    #[cfg(all(test, target_os = "macos"))]
    pub(super) fn write_fixture(&self, script: &[u8]) -> io::Result<()> {
        self.write_script(script)
    }

    /// Verify both the pinned parent entry and the path passed to the launcher.
    pub(super) fn require_identity(&self) -> io::Result<()> {
        check_parent(&self.parent)?;
        self.container.require_identity().map_err(io_error)?;
        let bound = self.parent.open_dir(&self.name).map_err(io_error)?;
        let logical_parent = self.directory().parent().ok_or_else(identity_changed)?;
        let logical_parent = Root::open(logical_parent, true, None).map_err(io_error)?;
        let logical = logical_parent.open_dir(&self.name).map_err(io_error)?;
        if logical_parent.identity() != self.parent.identity()
            || bound.identity() != self.root().identity()
            || logical.identity() != bound.identity()
        {
            return Err(identity_changed());
        }
        Ok(())
    }

    /// Retire a stage after the caller has verified that the process stopped.
    ///
    /// Report identity and cleanup failures to the process owner. Dropping this
    /// handle alone preserves the directory.
    pub fn retire(&self) -> io::Result<()> {
        self.require_identity()?;
        #[cfg(target_os = "linux")]
        {
            linux::retire(self)?;
        }
        #[cfg(not(target_os = "linux"))]
        {
            // Only the known bridge and empty sandbox directories may be
            // removed here. Never walk browser-written directories.
            match self.root().remove_file(SCRIPT) {
                Ok(()) => {}
                Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(io_error(error)),
            }
            for name in ["home", "tmp"] {
                self.require_identity()?;
                match self.root().stat_at(name) {
                    Ok(stat) => self
                        .root()
                        .remove_private_empty_dir_at(name, stat.info.identity)
                        .map_err(io_error)?,
                    Err(FsafeError::Io { source, .. })
                        if source.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => return Err(io_error(error)),
                }
            }
            self.require_identity()?;
            self.parent
                .remove_private_empty_dir_at(&self.name, self.root().identity())
                .map_err(io_error)?;
        }
        self.parent
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)
    }
}

fn check_parent(parent: &Root) -> io::Result<()> {
    let info = parent.stat_at("").map_err(io_error)?.info;
    if info.kind != FileKind::Directory
        || info.uid != current_euid()
        || info.mode & 0o022 != 0
        || !parent.staging_parent_acl_safe().map_err(io_error)?
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "browser staging parent is not owner-controlled",
        ));
    }
    Ok(())
}

fn io_error(error: FsafeError) -> io::Error {
    io::Error::other(error)
}

fn identity_changed() -> io::Error {
    io::Error::other("browser stage identity changed")
}

#[cfg(target_os = "linux")]
mod linux {
    use super::{BrowserStage, identity_changed};
    use rustix::fs::{
        AtFlags, CWD, Dir, FileType, Mode, OFlags, ResolveFlags, Stat, fstat, openat2, statat,
        unlinkat,
    };
    use std::{
        ffi::CStr,
        io,
        os::fd::{AsFd, BorrowedFd, OwnedFd},
    };

    const MAX_DEPTH: usize = 32;
    const MAX_ENTRIES: usize = 4096;
    const DIRECTORY: OFlags = OFlags::RDONLY
        .union(OFlags::DIRECTORY)
        .union(OFlags::NOFOLLOW)
        .union(OFlags::CLOEXEC);

    pub(super) fn retire(stage: &BrowserStage) -> io::Result<()> {
        let parent = stage.directory().parent().ok_or_else(identity_changed)?;
        let parent = openat2(
            CWD,
            parent,
            DIRECTORY,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS,
        )?;
        let parent_stat = fstat(&parent)?;
        let expected = stage.parent.identity();
        if parent_stat.st_dev != expected.dev || parent_stat.st_ino != expected.ino {
            return Err(identity_changed());
        }
        let name = std::ffi::CString::new(stage.name.as_bytes()).map_err(|_| identity_changed())?;
        let directory = child_dir(parent.as_fd(), &name)?;
        let directory_stat = fstat(&directory)?;
        let expected = stage.root().identity();
        if directory_stat.st_dev != expected.dev || directory_stat.st_ino != expected.ino {
            return Err(identity_changed());
        }
        let mut remaining = MAX_ENTRIES;
        clear(directory.as_fd(), MAX_DEPTH, &mut remaining)?;
        stage.require_identity()?;
        remove(parent.as_fd(), &name, &directory_stat, AtFlags::REMOVEDIR)
    }

    fn child_dir(parent: BorrowedFd<'_>, name: &CStr) -> io::Result<OwnedFd> {
        Ok(openat2(
            parent,
            name,
            DIRECTORY,
            Mode::empty(),
            ResolveFlags::NO_XDEV | ResolveFlags::NO_SYMLINKS,
        )?)
    }

    fn clear(directory: BorrowedFd<'_>, depth: usize, remaining: &mut usize) -> io::Result<()> {
        for entry in Dir::read_from(directory)? {
            let entry = entry?;
            let name = entry.file_name();
            if matches!(name.to_bytes(), b"." | b"..") {
                continue;
            }
            *remaining = remaining
                .checked_sub(1)
                .ok_or_else(|| io::Error::other("browser stage entry limit exceeded"))?;
            let stat = statat(directory, name, AtFlags::SYMLINK_NOFOLLOW)?;
            if FileType::from_raw_mode(stat.st_mode) == FileType::Directory {
                let depth = depth
                    .checked_sub(1)
                    .ok_or_else(|| io::Error::other("browser stage depth limit exceeded"))?;
                let child = child_dir(directory, name)?;
                require_same(&stat, &fstat(&child)?)?;
                clear(child.as_fd(), depth, remaining)?;
                remove(directory, name, &stat, AtFlags::REMOVEDIR)?;
            } else {
                remove(directory, name, &stat, AtFlags::empty())?;
            }
        }
        Ok(())
    }

    fn require_same(expected: &Stat, current: &Stat) -> io::Result<()> {
        if expected.st_dev != current.st_dev
            || expected.st_ino != current.st_ino
            || FileType::from_raw_mode(expected.st_mode) != FileType::from_raw_mode(current.st_mode)
        {
            return Err(identity_changed());
        }
        Ok(())
    }

    fn remove(
        directory: BorrowedFd<'_>,
        name: &CStr,
        expected: &Stat,
        flags: AtFlags,
    ) -> io::Result<()> {
        require_same(
            expected,
            &statat(directory, name, AtFlags::SYMLINK_NOFOLLOW)?,
        )?;
        Ok(unlinkat(directory, name, flags)?)
    }

    #[cfg(test)]
    #[test]
    fn child_directory_rejects_a_mount_boundary() {
        use rustix::fs::open;
        let root = open("/", DIRECTORY, Mode::empty()).unwrap();
        let error = child_dir(root.as_fd(), c"proc").unwrap_err();
        assert_eq!(
            error.raw_os_error(),
            Some(rustix::io::Errno::XDEV.raw_os_error())
        );
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn replaced_parent_is_classified_before_creation() {
        let root = tempfile::tempdir().unwrap();
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().join("parent");
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        let parent = BrowserStageParent::open(&path).unwrap();
        let original = root.path().join("original");
        fs::rename(&path, &original).unwrap();
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(matches!(
            parent.create_classified(),
            Err(BrowserStageCreateError::NoStage(_))
        ));
        assert_eq!(fs::read_dir(&path).unwrap().count(), 0);
        assert_eq!(fs::read_dir(&original).unwrap().count(), 0);
    }

    #[test]
    fn staging_refuses_parents_other_users_can_write() {
        let parent = tempfile::tempdir().unwrap();
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        for mode in [0o770, 0o702] {
            fs::set_permissions(parent.path(), fs::Permissions::from_mode(mode)).unwrap();
            match BrowserStage::create(parent.path()) {
                Err(error) => assert_eq!(error.kind(), io::ErrorKind::PermissionDenied),
                Ok(_) => panic!("writable parent was admitted"),
            }
            assert_eq!(fs::read_dir(parent.path()).unwrap().count(), 0);
        }
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let stage = BrowserStage::create(parent.path()).unwrap();
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o720)).unwrap();
        assert!(stage.retire().is_err());
        assert!(stage.script().exists());
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        stage.retire().unwrap();
    }

    #[test]
    fn retiring_a_replaced_stage_leaves_both_directories_untouched() {
        let parent = tempfile::tempdir().unwrap();
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let stage = BrowserStage::create(parent.path()).unwrap();
        let original = stage.directory().with_file_name("original");
        fs::rename(stage.directory(), &original).unwrap();
        fs::create_dir(stage.directory()).unwrap();
        fs::set_permissions(stage.directory(), fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(stage.script(), b"replacement").unwrap();
        fs::set_permissions(stage.script(), fs::Permissions::from_mode(0o600)).unwrap();

        assert!(stage.retire().is_err());
        assert_eq!(fs::read(stage.script()).unwrap(), b"replacement");
        assert_eq!(
            fs::read(original.join(SCRIPT)).unwrap(),
            crate::BROWSER_BRIDGE_SCRIPT.as_bytes()
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn retire_clears_nested_state_without_following_symlinks() {
        let parent = tempfile::tempdir().unwrap();
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let outside = parent.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::set_permissions(&outside, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(outside.join("value"), b"outside").unwrap();
        fs::set_permissions(outside.join("value"), fs::Permissions::from_mode(0o600)).unwrap();
        let stage = BrowserStage::create(parent.path()).unwrap();
        let child = stage.directory().join("home").join("cache");
        fs::create_dir_all(&child).unwrap();
        fs::set_permissions(child.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&child, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(child.join("value"), b"inside").unwrap();
        fs::set_permissions(child.join("value"), fs::Permissions::from_mode(0o600)).unwrap();
        std::os::unix::fs::symlink(&outside, child.join("link")).unwrap();

        stage.retire().unwrap();
        assert!(!stage.directory().exists());
        assert_eq!(fs::read(outside.join("value")).unwrap(), b"outside");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn retire_reclaims_empty_runtime_roots_and_refuses_unknown_state() {
        use std::os::unix::fs::DirBuilderExt;

        let parent = tempfile::tempdir().unwrap();
        fs::set_permissions(parent.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let stage = BrowserStage::create(parent.path()).unwrap();
        for name in ["home", "tmp"] {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(stage.directory().join(name))
                .unwrap();
        }
        stage.retire().unwrap();
        assert!(!stage.directory().exists());

        let preserved = BrowserStage::create(parent.path()).unwrap();
        let tmp = preserved.directory().join("tmp");
        fs::DirBuilder::new().mode(0o700).create(&tmp).unwrap();
        let unknown = tmp.join("nested");
        fs::create_dir(&unknown).unwrap();
        fs::set_permissions(&unknown, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(unknown.join("value"), b"preserved").unwrap();
        fs::set_permissions(unknown.join("value"), fs::Permissions::from_mode(0o600)).unwrap();
        assert!(preserved.retire().is_err());
        assert_eq!(fs::read(unknown.join("value")).unwrap(), b"preserved");

        let permissive = BrowserStage::create(parent.path()).unwrap();
        let runtime = permissive.directory().join("home");
        fs::create_dir(&runtime).unwrap();
        fs::set_permissions(&runtime, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(permissive.retire().is_err());
        assert!(runtime.is_dir());
    }
}
