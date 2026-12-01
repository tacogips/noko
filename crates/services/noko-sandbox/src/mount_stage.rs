//! Protected mount staging for a privileged Linux OCI helper.
//!
//! The caller owns peer admission, the active lease, and the engine's lifetime.
//! The helper and engine must share visibility of the protected staging mount.

use std::{
    fmt,
    fs::File,
    io::{self, Read},
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::Identity;
use rustix::{
    fs::{
        AtFlags, CWD, FileType, Mode, OFlags, ResolveFlags, StatVfsMountFlags, StatxFlags,
        fcntl_getfl, fstat, fstatvfs, mkdirat, openat2, statx, unlinkat,
    },
    mount::{
        MountFlags, MountPropagationFlags, MoveMountFlags, OpenTreeFlags, UnmountFlags,
        mount_change, mount_remount, move_mount, open_tree, unmount,
    },
    rand::{GetRandomFlags, getrandom},
};

mod evidence;
mod orphan;

pub(crate) use evidence::{StageEvidence, StageObjectEvidence};

const MAX_MOUNTINFO_BYTES: u64 = 4 * 1024 * 1024;
const PROTECTED: MountFlags = MountFlags::NOSUID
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
        /// Retain this witness to retry the exact slot's cleanup.
        witness: MountRollback,
    },
}

/// An allocated slot with unverified rollback. It grants no engine path.
pub struct MountRollback(RollbackSlot);

enum RollbackSlot {
    Identified(Box<Slot>),
    Unidentified { root: Arc<Root>, name: String },
}

impl fmt::Debug for MountRollback {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MountRollback").finish_non_exhaustive()
    }
}

impl MountRollback {
    /// Retry retirement using recorded mount and placeholder identities.
    ///
    /// If no identity was obtained, only verified absence can settle the slot.
    pub fn retry(&mut self) -> io::Result<()> {
        match &mut self.0 {
            RollbackSlot::Identified(slot) => slot.retire(),
            RollbackSlot::Unidentified { root, name } => {
                root.verify()?;
                verify_absent(root, name)
            }
        }
    }
}

/// An unpredictable, preallocated stage name to persist before any mount mutation.
///
/// The identifier is consumed by staging and must never be reused, including
/// after failures or restart. Recovery must quarantine uncertain stages.
#[derive(Debug)]
pub struct MountStageId(String);

impl MountStageId {
    /// Allocate a fresh name without creating a directory or mount.
    pub(crate) fn new() -> io::Result<Self> {
        let mut random = [0; 16];
        let received = getrandom(&mut random[..], GetRandomFlags::empty())?;
        if received != random.len() {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        Ok(Self(format!(
            "noko-oci-{:032x}",
            u128::from_be_bytes(random)
        )))
    }

    /// The helper-generated identifier to persist in the lease journal.
    #[must_use]
    pub fn name(&self) -> &str {
        &self.0
    }
}

/// A root-owned private mount dedicated to stage directories.
#[derive(Clone)]
pub struct MountStageRoot(Arc<Root>);

struct Root {
    path: PathBuf,
    fd: OwnedFd,
    stamp: Stamp,
    #[cfg(test)]
    synthetic: bool,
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
            #[cfg(test)]
            synthetic: false,
        })))
    }

    pub(crate) fn authority(&self) -> io::Result<(u64, u64, u64)> {
        self.0.verify()?;
        let stamp = self.0.stamp;
        Ok((stamp.identity.dev, stamp.identity.ino, stamp.mount_id))
    }

    /// Verify each reserved name is absent and persist directory changes.
    pub(crate) fn verify_retired(&self, names: &[String]) -> io::Result<()> {
        self.0.verify()?;
        for name in names {
            verify_absent(&self.0, name)?;
        }
        let directory = openat2(
            &self.0.fd,
            ".",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS,
        )?;
        if Stamp::read(&directory)? != self.0.stamp {
            return Err(invalid());
        }
        rustix::fs::fsync(&directory)?;
        self.0.verify()?;
        for name in names {
            verify_absent(&self.0, name)?;
        }
        Ok(())
    }

    pub(crate) fn root_path(&self) -> &Path {
        &self.0.path
    }

    #[cfg(test)]
    pub(crate) fn test_pin(path: &Path) -> Self {
        let fd = open_directory(CWD, path).unwrap();
        let stamp = Stamp::read(&fd).unwrap();
        Self(Arc::new(Root {
            path: path.to_owned(),
            fd,
            stamp,
            synthetic: false,
        }))
    }

    #[cfg(test)]
    pub(crate) fn test_pin_synthetic(path: &Path) -> Self {
        let mut root = Self::test_pin(path);
        Arc::get_mut(&mut root.0).unwrap().synthetic = true;
        root
    }

    #[cfg(test)]
    pub(crate) fn test_placeholder(&self, name: &str) -> MountStage {
        let fd = open_directory(&self.0.fd, Path::new(name)).unwrap();
        let placeholder = Stamp::read(&fd).unwrap();
        MountStage {
            slot: Slot {
                root: self.0.clone(),
                name: name.to_owned(),
                path: self.0.path.join(name),
                placeholder,
                _placeholder_fd: fd,
                attached: None,
                removal_id: None,
                unlinked: false,
            },
            exposed: true,
            options: PROTECTED,
        }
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
        self.stage_with_id(source, expected, true, MountStageId::new()?, &|| Ok(()))
    }

    /// Clone an admitted writable directory into a private, nonrecursive mount.
    ///
    /// Existing source restrictions are preserved. A read-only source is refused.
    pub fn stage_writable(
        &self,
        source: impl AsFd,
        expected: Identity,
    ) -> Result<MountStage, MountStageError> {
        self.stage_with_id(source, expected, false, MountStageId::new()?, &|| Ok(()))
    }

    /// Stage a durable broker reservation and recheck its authority before mutations.
    pub(crate) fn stage_with_id(
        &self,
        source: impl AsFd,
        expected: Identity,
        read_only: bool,
        id: MountStageId,
        check: &impl Fn() -> io::Result<()>,
    ) -> Result<MountStage, MountStageError> {
        self.stage_with_evidence(source, expected, read_only, id, check, &|_| Ok(()))
    }

    /// Stage with a persistence hook called just before the mount is attached.
    pub(crate) fn stage_with_evidence(
        &self,
        source: impl AsFd,
        expected: Identity,
        read_only: bool,
        id: MountStageId,
        check: &impl Fn() -> io::Result<()>,
        persist: &impl Fn(Option<&StageEvidence>) -> io::Result<()>,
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
        if !read_only
            && (source_options.contains(MountFlags::RDONLY) || effective_read_only(source)?)
        {
            return Err(io::Error::from(rustix::io::Errno::ROFS).into());
        }
        let mut required_options = PROTECTED | source_options;
        required_options.set(MountFlags::RDONLY, read_only);
        check()?;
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
        if !read_only && effective_read_only(&tree)? {
            return Err(io::Error::from(rustix::io::Errno::ROFS).into());
        }

        let mut slot = Slot::create(self.0.clone(), id.0, check)?;
        match slot.attach(&tree, attached, required_options, check, persist) {
            Ok(options) => Ok(MountStage {
                slot,
                exposed: true,
                options,
            }),
            Err(preparation) => match slot.retire() {
                Ok(()) => Err(preparation.into()),
                Err(cleanup) => Err(MountStageError::Unverified {
                    preparation,
                    cleanup,
                    witness: MountRollback(RollbackSlot::Identified(Box::new(slot))),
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
    options: MountFlags,
}

impl MountStage {
    /// The protected path after successful staging, before retirement starts.
    #[must_use]
    pub fn path(&self) -> Option<&Path> {
        self.exposed.then_some(&self.slot.path)
    }

    pub(crate) fn verified_path(&self) -> io::Result<&Path> {
        let path = self.path().ok_or_else(invalid)?;
        self.slot
            .verify_options(self.slot.attached.ok_or_else(invalid)?, self.options)?;
        Ok(path)
    }

    pub(crate) fn into_rollback(self) -> MountRollback {
        MountRollback(RollbackSlot::Identified(Box::new(self.slot)))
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
        #[cfg(test)]
        if self.synthetic {
            return if Stamp::read(entry)? == self.stamp {
                Ok(())
            } else {
                Err(invalid())
            };
        }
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
    unlinked: bool,
}

impl Slot {
    fn create(
        root: Arc<Root>,
        name: String,
        check: &impl Fn() -> io::Result<()>,
    ) -> Result<Self, MountStageError> {
        root.verify()?;
        check()?;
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
        let (fd, placeholder) = match identify() {
            Ok(identified) => identified,
            Err(preparation) => {
                return Err(MountStageError::Unverified {
                    preparation,
                    cleanup: invalid(),
                    witness: MountRollback(RollbackSlot::Unidentified { root, name }),
                });
            }
        };
        Ok(Self {
            path: root.path.join(&name),
            root,
            name,
            placeholder,
            _placeholder_fd: fd,
            attached: None,
            removal_id: None,
            unlinked: false,
        })
    }

    fn attach(
        &mut self,
        tree: &OwnedFd,
        expected: Stamp,
        options: MountFlags,
        check: &impl Fn() -> io::Result<()>,
        persist: &impl Fn(Option<&StageEvidence>) -> io::Result<()>,
    ) -> io::Result<MountFlags> {
        self.root.verify()?;
        if self.visible_stamp()? != self.placeholder {
            return Err(invalid());
        }
        evidence::before_attach(
            || {
                evidence::capture(
                    &self.root.fd,
                    &self._placeholder_fd,
                    self.placeholder.identity,
                    tree,
                    expected.identity,
                )
            },
            check,
            persist,
        )?;
        move_mount(
            tree,
            "",
            &self.root.fd,
            self.name.as_str(),
            MoveMountFlags::MOVE_MOUNT_F_EMPTY_PATH,
        )?;
        self.attached = Some(expected);
        let current = self.verify_attachment(expected)?;
        let inherited = current.entry(expected.mount_id)?.options;
        let read_only = options.contains(MountFlags::RDONLY);
        if !read_only && inherited.contains(MountFlags::RDONLY) {
            return Err(rustix::io::Errno::ROFS.into());
        }
        // A source remount may have added restrictions before the clone.
        let options = options | inherited;
        check()?;
        mount_change(&self.path, MountPropagationFlags::PRIVATE)?;
        self.verify_attachment(expected)?;
        check()?;
        mount_remount(&self.path, MountFlags::BIND | options, "")?;
        self.verify_options(expected, options)?;
        Ok(options)
    }

    fn verify_options(&self, expected: Stamp, options: MountFlags) -> io::Result<()> {
        let table = self.verify_attachment(expected)?;
        let entry = table.entry(expected.mount_id)?;
        let staged = open_directory(&self.root.fd, Path::new(&self.name))?;
        let read_only = options.contains(MountFlags::RDONLY);
        if !entry.private
            || !entry.options.contains(options)
            || entry.options.contains(MountFlags::RDONLY) != read_only
            || Stamp::read(&staged)? != expected
            || effective_read_only(&staged)? != read_only
        {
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
        self.root.verify()?;
        if self.unlinked {
            return verify_absent(&self.root, &self.name);
        }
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
        self.unlinked = true;
        verify_absent(&self.root, &self.name)
    }
}

fn verify_absent(root: &Root, name: &str) -> io::Result<()> {
    match open_directory(&root.fd, Path::new(name)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Ok(_) => Err(invalid()),
        Err(error) => Err(error),
    }
}

fn effective_read_only(fd: impl AsFd) -> io::Result<bool> {
    Ok(fstatvfs(fd)?.f_flag.contains(StatVfsMountFlags::RDONLY))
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
        assert!(child.options.contains(PROTECTED | MountFlags::RDONLY));
        assert!(!table.has_children(21));
        assert!(MountTable::parse(b"20 10 0:1 / /stage rw").is_err());
    }
}
