use super::transport::ReceivedRequest;
use crate::mount_stage::MountStageId;
use rustix::fs::{
    CWD, Dir, FileType, FlockOperation, Mode, OFlags, ResolveFlags, fchmod, flock, fstat, fsync,
    openat2,
};
use std::{
    fs::File,
    io::{self, Write},
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path, PathBuf},
};

fn denied() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "invalid broker custody")
}
fn directory(path: &Path) -> io::Result<OwnedFd> {
    Ok(openat2(
        CWD,
        path,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )?)
}
fn owner(fd: impl AsFd, private: bool, uid: u32) -> io::Result<()> {
    let stat = fstat(fd)?;
    if stat.st_uid != uid
        || stat.st_mode & 0o022 != 0
        || (private && stat.st_mode & 0o7777 != 0o700)
    {
        return Err(denied());
    }
    Ok(())
}

/// An exclusively held durable journal. Every record remains charged across
/// restarts; automatic recovery or deletion is deliberately unavailable.
pub struct Custody {
    root: PathBuf,
    fd: OwnedFd,
    capacity: usize,
    owner_uid: u32,
}
/// A durable reservation, holding the preallocated stage identities and FDs.
/// Dropping it does not settle, release or delete anything.
pub struct Lease {
    _request: ReceivedRequest,
    ids: Vec<MountStageId>,
}
impl Lease {
    pub fn stage_names(&self) -> impl Iterator<Item = &str> {
        self.ids.iter().map(MountStageId::name)
    }
}
impl Custody {
    /// Open a private, preprovisioned root-owned journal and lock it exclusively.
    pub fn open(path: &Path, capacity: usize) -> io::Result<Self> {
        if capacity == 0
            || !path.is_absolute()
            || path.components().any(|c| matches!(c, Component::ParentDir))
        {
            return Err(denied());
        }
        for ancestor in path.parent().ok_or_else(denied)?.ancestors() {
            owner(directory(ancestor)?, false, 0)?;
        }
        let fd = directory(path)?;
        owner(&fd, true, 0)?;
        flock(&fd, FlockOperation::NonBlockingLockExclusive)?;
        Ok(Self {
            root: path.to_owned(),
            fd,
            capacity,
            owner_uid: 0,
        })
    }
    /// Persist a never-reused reservation before any mount side effect.
    /// A failed or interrupted allocation remains charged if its file exists.
    pub fn reserve(&mut self, request: ReceivedRequest) -> io::Result<Lease> {
        self.verify_binding()?;
        let lease = self.reserve_locked(request)?;
        self.verify_binding()?;
        Ok(lease)
    }

    fn verify_binding(&self) -> io::Result<()> {
        let current = directory(&self.root)?;
        let a = fstat(&self.fd)?;
        let b = fstat(&current)?;
        if (a.st_dev, a.st_ino) != (b.st_dev, b.st_ino) {
            return Err(denied());
        }
        owner(&self.fd, true, self.owner_uid)
    }

    fn reserve_locked(&self, request: ReceivedRequest) -> io::Result<Lease> {
        let mut count = 0usize;
        for entry in Dir::read_from(&self.fd)? {
            let entry = entry?;
            let name = entry.file_name();
            if matches!(name.to_bytes(), b"." | b"..") {
                continue;
            }
            let id = name
                .to_bytes()
                .strip_prefix(b"lease-noko-oci-")
                .ok_or_else(denied)?;
            if id.len() != 32
                || !id
                    .iter()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(byte))
            {
                return Err(denied());
            }
            let record = openat2(
                &self.fd,
                name,
                OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
                ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
            )?;
            let info = fstat(&record)?;
            if FileType::from_raw_mode(info.st_mode) != FileType::RegularFile
                || info.st_uid != self.owner_uid
                || info.st_mode & 0o7777 != 0o600
                || info.st_nlink != 1
            {
                return Err(denied());
            }
            count = count.checked_add(1).ok_or_else(denied)?;
            if count >= self.capacity {
                return Err(io::Error::other("broker lease capacity exhausted"));
            }
        }
        let mut ids = Vec::with_capacity(request.entries.len());
        for _ in &request.entries {
            ids.push(MountStageId::new()?);
        }
        let record = MountStageId::new()?;
        let name = format!("lease-{}", record.name());
        let mut file = File::from(openat2(
            &self.fd,
            name.as_str(),
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
            ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
        )?);
        // Sync the directory before writing: even a partial record remains a charge.
        fsync(&self.fd)?;
        fchmod(&file, Mode::from_raw_mode(0o600))?;
        writeln!(file, "noko-broker-v1")?;
        for ((slot, rights, _), id) in request.entries.iter().zip(&ids) {
            writeln!(file, "{} {:?} {}", slot, rights, id.name())?;
        }
        file.sync_all()?;
        fsync(&self.fd)?;
        Ok(Lease {
            _request: request,
            ids,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::transport::Rights;
    use std::{fs, os::unix::fs as unix_fs};

    fn make_private(path: &Path) {
        use unix_fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    // Only this test fixture permits a non-root owner. Production construction
    // always sets owner_uid to zero and validates every ancestor.
    fn fixture(path: &Path) -> Custody {
        let fd = directory(path).unwrap();
        let uid = rustix::process::getuid().as_raw();
        owner(&fd, true, uid).unwrap();
        flock(&fd, FlockOperation::NonBlockingLockExclusive).unwrap();
        Custody {
            root: path.to_owned(),
            fd,
            capacity: 1,
            owner_uid: uid,
        }
    }
    fn request() -> ReceivedRequest {
        ReceivedRequest {
            entries: vec![(7, Rights::ReadOnly, directory(Path::new("/")).unwrap())],
        }
    }
    #[test]
    fn reservation_stays_charged_after_restart() {
        let root = tempfile::tempdir().unwrap();
        make_private(root.path());
        {
            let mut journal = fixture(root.path());
            let lease = journal.reserve(request()).unwrap();
            let names: Vec<_> = lease.stage_names().collect();
            assert_eq!(names.len(), 1);
            assert_eq!(
                journal.reserve(request()).err().unwrap().to_string(),
                "broker lease capacity exhausted",
            );
        }
        let mut restarted = fixture(root.path());
        assert_eq!(
            restarted.reserve(request()).err().unwrap().to_string(),
            "broker lease capacity exhausted",
        );
    }

    #[test]
    fn reservation_uses_original_directory_after_binding_is_replaced() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("journal");
        fs::create_dir(&path).unwrap();
        make_private(&path);
        let mut journal = fixture(&path);
        journal.verify_binding().unwrap();
        let original = root.path().join("original");
        fs::rename(&path, &original).unwrap();
        fs::create_dir(&path).unwrap();
        make_private(&path);
        fs::write(path.join("unrelated"), b"untouched").unwrap();

        // Exercise the mutation between the two checks in reserve.
        journal.reserve_locked(request()).unwrap();
        assert!(journal.verify_binding().is_err());
        assert!(journal.reserve(request()).is_err());
        assert_eq!(fs::read_dir(&original).unwrap().count(), 1);
        assert_eq!(fs::read_dir(&path).unwrap().count(), 1);
        assert_eq!(fs::read(path.join("unrelated")).unwrap(), b"untouched");
    }

    #[test]
    fn foreign_entries_are_rejected_without_creating_a_record() {
        let root = tempfile::tempdir().unwrap();
        make_private(root.path());
        let mut journal = fixture(root.path());
        let malformed = root.path().join("lease-not-an-identity");
        fs::write(&malformed, "").unwrap();
        assert_eq!(
            journal.reserve(request()).err().unwrap().kind(),
            io::ErrorKind::PermissionDenied,
        );
        fs::remove_file(&malformed).unwrap();
        let name = root
            .path()
            .join(format!("lease-{}", MountStageId::new().unwrap().name()));
        unix_fs::symlink("/dev/null", &name).unwrap();
        assert!(journal.reserve(request()).is_err());
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
        fs::remove_file(&name).unwrap();
        fs::write(&name, "").unwrap();
        use unix_fs::PermissionsExt;
        fs::set_permissions(&name, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            journal.reserve(request()).err().unwrap().kind(),
            io::ErrorKind::PermissionDenied,
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    }
}
