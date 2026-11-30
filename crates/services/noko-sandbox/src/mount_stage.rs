//! Protected mount staging for a privileged Linux OCI helper.
//!
//! The caller owns peer admission, the active lease, and the engine's lifetime.
//! The helper and engine must share visibility of the protected staging mount.

use std::{
    fs::File,
    io::{self, Read},
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::Identity;
use rustix::{
    fs::{
        AtFlags, CWD, FileType, Mode, OFlags, ResolveFlags, StatxFlags, fcntl_getfl, fstat,
        mkdirat, openat2, statx, unlinkat,
    },
    mount::{
        MountFlags, MountPropagationFlags, MoveMountFlags, OpenTreeFlags, UnmountFlags,
        mount_change, mount_remount, move_mount, open_tree, unmount,
    },
    rand::{GetRandomFlags, getrandom},
};

const MAX_MOUNTINFO_BYTES: u64 = 4 * 1024 * 1024;
const READ_ONLY: MountFlags = MountFlags::RDONLY
    .union(MountFlags::NOSUID)
    .union(MountFlags::NODEV)
    .union(MountFlags::NOEXEC);

/// Failure to create a protected stage.
#[derive(Debug, thiserror::Error)]
pub enum MountStageError {
    /// No stage was created, or its removal was verified.
    #[error("could not create OCI mount stage")]
    Preparation(#[from] io::Error),
    /// A stage may remain. A broker must keep its lease charged.
    #[error("could not verify OCI mount stage rollback")]
    Unverified {
        /// Original staging failure.
        preparation: io::Error,
        /// Failure to verify removal.
        #[source]
        cleanup: io::Error,
    },
}

/// A root-owned private mount dedicated to stage directories.
#[derive(Clone)]
pub struct MountStageRoot(Arc<Root>);

struct Root {
    path: PathBuf,
    fd: OwnedFd,
    stamp: Stamp,
}

impl MountStageRoot {
    /// Verify and pin a privileged helper's preconfigured staging mount.
    pub fn open(path: &Path) -> io::Result<Self> {
        let known_path = path.to_str().is_some_and(|text| {
            !text
                .bytes()
                .any(|byte| byte.is_ascii_control() || matches!(byte, b',' | b'"'))
        });
        if !known_path
            || !path.is_absolute()
            || path
                .components()
                .any(|part| matches!(part, Component::ParentDir))
        {
            return Err(invalid());
        }
        let parent = path.parent().ok_or_else(invalid)?;
        for ancestor in parent.ancestors() {
            let entry = open_directory(CWD, ancestor)?;
            check_owner(&entry, false)?;
        }
        let fd = open_directory(CWD, path)?;
        check_owner(&fd, true)?;
        let stamp = Stamp::read(&fd)?;
        if stamp.mount_id == Stamp::read(open_directory(CWD, parent)?)?.mount_id
            || !MountTable::read()?.entry(stamp.mount_id)?.private
        {
            return Err(invalid());
        }
        Ok(Self(Arc::new(Root {
            path: path.to_owned(),
            fd,
            stamp,
        })))
    }

    /// Clone an admitted directory into a private, nonrecursive read-only mount.
    ///
    /// The supplied descriptor must be an already admitted `O_PATH` directory.
    /// The engine may use the stage path only after this operation succeeds.
    pub fn stage_read_only(
        &self,
        source: impl AsFd,
        expected: Identity,
    ) -> Result<MountStage, MountStageError> {
        self.0.verify()?;
        let source = source.as_fd();
        if !fcntl_getfl(source)
            .map_err(io::Error::from)?
            .contains(OFlags::PATH)
        {
            return Err(invalid().into());
        }
        let source_stamp = Stamp::read(source)?;
        if source_stamp.identity != expected {
            return Err(invalid().into());
        }
        let source_options = MountTable::read()?.entry(source_stamp.mount_id)?.options;
        let required_options = READ_ONLY | source_options;
        let tree = open_tree(
            source,
            "",
            OpenTreeFlags::AT_EMPTY_PATH
                | OpenTreeFlags::OPEN_TREE_CLONE
                | OpenTreeFlags::OPEN_TREE_CLOEXEC,
        )
        .map_err(io::Error::from)?;
        let attached = Stamp::read(&tree)?;
        if attached.identity != expected || attached.mount_id == source_stamp.mount_id {
            return Err(invalid().into());
        }

        let mut random = [0; 16];
        let received =
            getrandom(&mut random[..], GetRandomFlags::empty()).map_err(io::Error::from)?;
        if received != random.len() {
            return Err(io::Error::from(io::ErrorKind::UnexpectedEof).into());
        }
        let name = format!("noko-oci-{:032x}", u128::from_be_bytes(random));
        let mut slot = Slot::create(self.0.clone(), name)?;
        match slot.attach(&tree, attached, required_options) {
            Ok(()) => Ok(MountStage {
                slot,
                exposed: true,
            }),
            Err(preparation) => match slot.retire() {
                Ok(()) => Err(preparation.into()),
                Err(cleanup) => Err(MountStageError::Unverified {
                    preparation,
                    cleanup,
                }),
            },
        }
    }
}

/// A verified stage. The engine must release it before explicit retirement.
///
/// Dropping this value performs no mount or filesystem changes. A stage with
/// uncertain retirement stays in place for broker reconciliation.
pub struct MountStage {
    slot: Slot,
    exposed: bool,
}

impl MountStage {
    /// The protected path after successful staging, before retirement starts.
    #[must_use]
    pub fn path(&self) -> Option<&Path> {
        self.exposed.then_some(&self.slot.path)
    }

    /// Verify and nonrecursively unmount the exact stage, then remove its empty slot.
    ///
    /// Calling this ends path exposure even if removal cannot be verified.
    pub fn retire(&mut self) -> io::Result<()> {
        self.exposed = false;
        self.slot.retire()
    }
}

impl Root {
    fn verify(&self) -> io::Result<()> {
        let entry = open_directory(CWD, &self.path)?;
        check_owner(&entry, true)?;
        if Stamp::read(entry)? != self.stamp
            || !MountTable::read()?.entry(self.stamp.mount_id)?.private
        {
            return Err(invalid());
        }
        Ok(())
    }
}

struct Slot {
    root: Arc<Root>,
    name: String,
    path: PathBuf,
    placeholder: Stamp,
    _placeholder_fd: OwnedFd,
    attached: Option<Stamp>,
    removal_id: Option<u64>,
    removed: bool,
}

impl Slot {
    fn create(root: Arc<Root>, name: String) -> Result<Self, MountStageError> {
        root.verify()?;
        mkdirat(&root.fd, name.as_str(), Mode::RWXU).map_err(io::Error::from)?;
        let identify = || {
            let fd = open_directory(&root.fd, Path::new(&name))?;
            check_owner(&fd, true)?;
            let stamp = Stamp::read(&fd)?;
            if stamp.mount_id != root.stamp.mount_id {
                return Err(invalid());
            }
            Ok((fd, stamp))
        };
        // An unidentified placeholder is retained for reconciliation.
        let (fd, placeholder) = identify().map_err(|preparation| MountStageError::Unverified {
            preparation,
            cleanup: invalid(),
        })?;
        Ok(Self {
            path: root.path.join(&name),
            root,
            name,
            placeholder,
            _placeholder_fd: fd,
            attached: None,
            removal_id: None,
            removed: false,
        })
    }

    fn attach(&mut self, tree: &OwnedFd, expected: Stamp, options: MountFlags) -> io::Result<()> {
        self.root.verify()?;
        if self.visible_stamp()? != self.placeholder {
            return Err(invalid());
        }
        move_mount(
            tree,
            "",
            &self.root.fd,
            self.name.as_str(),
            MoveMountFlags::MOVE_MOUNT_F_EMPTY_PATH,
        )?;
        self.attached = Some(expected);
        self.verify_attachment(expected)?;
        mount_change(&self.path, MountPropagationFlags::PRIVATE)?;
        mount_remount(&self.path, MountFlags::BIND | options, "")?;
        let table = self.verify_attachment(expected)?;
        let entry = table.entry(expected.mount_id)?;
        if !entry.private || !entry.options.contains(options) {
            return Err(invalid());
        }
        Ok(())
    }

    fn verify_attachment(&self, expected: Stamp) -> io::Result<MountTable> {
        self.root.verify()?;
        if self.visible_stamp()? != expected {
            return Err(invalid());
        }
        let table = MountTable::read()?;
        if table.entry(expected.mount_id)?.parent != self.root.stamp.mount_id
            || table.has_children(expected.mount_id)
        {
            return Err(invalid());
        }
        Ok(table)
    }

    fn visible_stamp(&self) -> io::Result<Stamp> {
        let relative = open_directory(&self.root.fd, Path::new(&self.name))?;
        let visible = open_directory(CWD, &self.path)?;
        let stamp = Stamp::read(relative)?;
        if Stamp::read(visible)? != stamp {
            return Err(invalid());
        }
        Ok(stamp)
    }

    fn retire(&mut self) -> io::Result<()> {
        if self.removed {
            return Ok(());
        }
        self.root.verify()?;
        if let Some(attached) = self.attached {
            self.verify_attachment(attached)?;
            unmount(&self.path, UnmountFlags::NOFOLLOW)?;
            self.attached = None;
            self.removal_id = Some(attached.mount_id);
        }
        if let Some(id) = self.removal_id
            && MountTable::read()?.contains(id)
        {
            return Err(invalid());
        }
        if self.visible_stamp()? != self.placeholder {
            return Err(invalid());
        }
        unlinkat(&self.root.fd, self.name.as_str(), AtFlags::REMOVEDIR)?;
        match open_directory(&self.root.fd, Path::new(&self.name)) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                self.removed = true;
                Ok(())
            }
            Ok(_) => Err(invalid()),
            Err(error) => Err(error),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    identity: Identity,
    mount_id: u64,
}

impl Stamp {
    fn read(fd: impl AsFd) -> io::Result<Self> {
        let fd = fd.as_fd();
        let info = fstat(fd)?;
        if FileType::from_raw_mode(info.st_mode) != FileType::Directory {
            return Err(invalid());
        }
        let stat = statx(fd, "", AtFlags::EMPTY_PATH, StatxFlags::MNT_ID)?;
        if !StatxFlags::from_bits_retain(stat.stx_mask).contains(StatxFlags::MNT_ID) {
            return Err(invalid());
        }
        Ok(Self {
            identity: Identity {
                dev: info.st_dev,
                ino: info.st_ino,
            },
            mount_id: stat.stx_mnt_id,
        })
    }
}

fn open_directory(base: impl AsFd, path: &Path) -> io::Result<OwnedFd> {
    Ok(openat2(
        base,
        path,
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )?)
}

fn check_owner(fd: impl AsFd, private: bool) -> io::Result<()> {
    let info = fstat(fd)?;
    if info.st_uid != 0 || info.st_mode & 0o022 != 0 || (private && info.st_mode & 0o7777 != 0o700)
    {
        return Err(invalid());
    }
    Ok(())
}

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "could not verify OCI mount authority",
    )
}

struct MountEntry {
    id: u64,
    parent: u64,
    private: bool,
    options: MountFlags,
}

struct MountTable(Vec<MountEntry>);

impl MountTable {
    fn read() -> io::Result<Self> {
        let mut bytes = Vec::new();
        File::open("/proc/self/mountinfo")?
            .take(MAX_MOUNTINFO_BYTES + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_MOUNTINFO_BYTES {
            return Err(invalid());
        }
        Self::parse(&bytes)
    }

    fn parse(bytes: &[u8]) -> io::Result<Self> {
        let mut entries = Vec::new();
        for line in bytes.trim_ascii_end().split(|byte| *byte == b'\n') {
            let mut fields = line.split(|byte| *byte == b' ');
            let id = numeric(fields.next())?;
            let parent = numeric(fields.next())?;
            let options = fields.nth(3).ok_or_else(invalid)?;
            let mut private = true;
            loop {
                let tag = fields.next().ok_or_else(invalid)?;
                if tag == b"-" {
                    break;
                }
                private &= !(tag.starts_with(b"shared:")
                    || tag.starts_with(b"master:")
                    || tag.starts_with(b"propagate_from:")
                    || tag == b"unbindable");
            }
            let mut flags = MountFlags::empty();
            for option in options.split(|byte| *byte == b',') {
                flags |= match option {
                    b"ro" => MountFlags::RDONLY,
                    b"nosuid" => MountFlags::NOSUID,
                    b"nodev" => MountFlags::NODEV,
                    b"noexec" => MountFlags::NOEXEC,
                    b"nosymfollow" => MountFlags::NOSYMFOLLOW,
                    b"noatime" => MountFlags::NOATIME,
                    b"nodiratime" => MountFlags::NODIRATIME,
                    b"relatime" => MountFlags::RELATIME,
                    b"strictatime" => MountFlags::STRICTATIME,
                    _ => MountFlags::empty(),
                };
            }
            entries.push(MountEntry {
                id,
                parent,
                private,
                options: flags,
            });
        }
        Ok(Self(entries))
    }

    fn entry(&self, id: u64) -> io::Result<&MountEntry> {
        let mut matches = self.0.iter().filter(|entry| entry.id == id);
        let entry = matches.next().ok_or_else(invalid)?;
        if matches.next().is_some() {
            return Err(invalid());
        }
        Ok(entry)
    }

    fn contains(&self, id: u64) -> bool {
        self.0.iter().any(|entry| entry.id == id)
    }

    fn has_children(&self, id: u64) -> bool {
        self.0.iter().any(|entry| entry.parent == id)
    }
}

fn numeric(field: Option<&[u8]>) -> io::Result<u64> {
    let text = std::str::from_utf8(field.ok_or_else(invalid)?).map_err(|_| invalid())?;
    text.parse().map_err(|_| invalid())
}

#[cfg(test)]
mod tests {
    use std::{env, fs};

    use rustix::mount::mount;

    use super::*;

    #[test]
    fn mountinfo_keeps_per_mount_restrictions_and_topology() {
        let table = MountTable::parse(
            b"20 10 0:1 / /stage rw,nosymfollow,relatime - tmpfs tmpfs rw\n\
              21 20 8:1 / /other ro,nosuid,nodev,noexec shared:3 - ext4 /dev/root rw\n",
        )
        .unwrap();
        let root = table.entry(20).unwrap();
        assert!(root.private);
        assert!(
            root.options
                .contains(MountFlags::NOSYMFOLLOW | MountFlags::RELATIME)
        );
        assert!(table.has_children(20));
        let child = table.entry(21).unwrap();
        assert!(!child.private);
        assert!(child.options.contains(READ_ONLY));
        assert!(!table.has_children(21));
        assert!(MountTable::parse(b"20 10 0:1 / /stage rw").is_err());
    }

    #[test]
    #[ignore = "requires an isolated Linux mount namespace and a protected test staging mount"]
    fn native_read_only_stage_uses_the_admitted_tree() -> Result<(), Box<dyn std::error::Error>> {
        let stage_dir = env::var_os("NOKO_TEST_OCI_STAGE_ROOT").ok_or_else(invalid)?;
        let root = MountStageRoot::open(Path::new(&stage_dir))?;
        let fixture = tempfile::tempdir()?;
        let source = fixture.path().join("source");
        let nested = source.join("nested");
        let mut mounted_nested = nested.clone();
        fs::create_dir_all(&nested)?;
        fs::write(source.join("marker"), b"admitted")?;
        let source_fd = open_directory(CWD, &source)?;
        let identity = Stamp::read(&source_fd)?.identity;
        mount("tmpfs", &nested, "tmpfs", MountFlags::NODEV, None)?;

        let outcome = (|| -> Result<_, Box<dyn std::error::Error>> {
            fs::write(nested.join("nested-marker"), b"nested")?;
            let moved = fixture.path().join("admitted");
            fs::rename(&source, &moved)?;
            mounted_nested = moved.join("nested");
            fs::create_dir(&source)?;
            fs::write(source.join("marker"), b"other")?;
            let mut stage = root.stage_read_only(&source_fd, identity)?;
            let path = stage.path().ok_or_else(invalid)?.to_owned();
            let marker = fs::read(path.join("marker"));
            let nested_marker = fs::metadata(path.join("nested/nested-marker"));
            let write = fs::write(path.join("write"), b"denied");
            stage.retire()?;
            assert!(stage.path().is_none());
            Ok((path, marker, nested_marker, write))
        })();
        unmount(&mounted_nested, UnmountFlags::NOFOLLOW)?;
        let (path, marker, nested_marker, write) = outcome?;
        assert_eq!(marker?, b"admitted");
        assert_eq!(nested_marker.unwrap_err().kind(), io::ErrorKind::NotFound);
        assert_eq!(
            write.unwrap_err().raw_os_error(),
            Some(rustix::io::Errno::ROFS.raw_os_error())
        );
        assert!(!path.exists());
        Ok(())
    }
}
