use super::transport::{ReceivedRequest, Rights, Stamp, stamp};
use crate::mount_stage::{
    MountRollback, MountStage, MountStageError, MountStageId, MountStageRoot,
};
use noko_fsafe::Identity;
use rustix::fs::{
    AtFlags, CWD, Dir, FileType, FlockOperation, Mode, OFlags, ResolveFlags, StatxFlags, fchmod,
    flock, fstat, fsync, openat2, statx,
};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::{
    fs::File,
    io::{self, Read, Write},
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path, PathBuf},
    sync::{Arc, Weak},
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

fn object_identity(fd: impl AsFd) -> io::Result<(u64, u64, u64)> {
    let fd = fd.as_fd();
    let stat = fstat(fd)?;
    let mount = statx(fd, "", AtFlags::EMPTY_PATH, StatxFlags::MNT_ID)?;
    if !StatxFlags::from_bits_retain(mount.stx_mask).contains(StatxFlags::MNT_ID) {
        return Err(denied());
    }
    Ok((stat.st_dev, stat.st_ino, mount.stx_mnt_id))
}

fn read_record(file: File) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    file.take(16_385).read_to_end(&mut bytes)?;
    if bytes.len() > 16_384 {
        return Err(denied());
    }
    Ok(bytes)
}

/// An exclusively held durable journal. Every record remains charged across
/// restarts; automatic recovery or deletion is deliberately unavailable.
pub struct Custody {
    journal: Arc<Journal>,
}

struct Journal {
    root: PathBuf,
    fd: OwnedFd,
    capacity: usize,
    owner_uid: u32,
}
/// A durable reservation, holding the preallocated stage identities and FDs.
/// Dropping it does not settle, release or delete anything.
pub struct Lease {
    request: ReceivedRequest,
    ids: Vec<MountStageId>,
    authority: StageAuthority,
}

struct StageAuthority {
    journal: Weak<Journal>,
    root: MountStageRoot,
    root_stamp: (u64, u64, u64),
    reservation: Reservation,
}

struct Reservation {
    attempt: String,
    file: File,
    bytes: Vec<u8>,
}

/// A successfully staged reservation. Dropping it never releases its journal charge.
pub struct Grant {
    stages: Vec<MountStage>,
    authority: StageAuthority,
    peer_uid: u32,
    peer_pid: i32,
}
impl Grant {
    /// Recheck journal custody and every attachment at path acquisition time.
    pub fn stage_paths(&self) -> io::Result<Vec<&Path>> {
        let journal = self.authority.live_journal()?;
        self.verify_paths(&journal)
    }

    fn verify_paths(&self, journal: &Journal) -> io::Result<Vec<&Path>> {
        self.authority.verify(journal)?;
        let paths = self
            .stages
            .iter()
            .map(MountStage::verified_path)
            .collect::<io::Result<_>>()?;
        self.authority.verify(journal)?;
        Ok(paths)
    }

    /// End stage path exposure and retain exact witnesses for retirement.
    pub fn into_cleanup(self) -> Vec<MountRollback> {
        self.stages
            .into_iter()
            .map(MountStage::into_rollback)
            .collect()
    }
    pub fn attempt(&self) -> &str {
        &self.authority.reservation.attempt
    }
    pub fn peer(&self) -> (u32, i32) {
        (self.peer_uid, self.peer_pid)
    }
}

/// A failed multi-stage operation retains all successful stages and any rollback witness.
/// Its journal charge remains in place, including after this value is dropped.
pub struct StageFailure {
    /// Cleanup handles for the completed stages. The failing stage may be in `error`.
    pub stages: Vec<MountRollback>,
    pub error: MountStageError,
}

impl StageFailure {
    fn from_progress(stages: Vec<MountStage>, error: MountStageError) -> Self {
        Self {
            stages: stages.into_iter().map(MountStage::into_rollback).collect(),
            error,
        }
    }
}

impl StageAuthority {
    fn live_journal(&self) -> io::Result<Arc<Journal>> {
        self.journal.upgrade().ok_or_else(denied)
    }

    fn verify(&self, journal: &Journal) -> io::Result<()> {
        journal.verify_binding()?;
        journal.verify_reservation(&self.reservation)?;
        if journal.paired_root(&self.root)? != self.root_stamp {
            return Err(denied());
        }
        Ok(())
    }
}
impl Lease {
    pub fn stage_names(&self) -> impl Iterator<Item = &str> {
        self.ids.iter().map(MountStageId::name)
    }
    /// Consume the reservation exactly once; each descriptor is paired with its
    /// original rights and durably reserved stage identity.
    pub fn stage(self) -> Result<Grant, StageFailure> {
        let journal = self
            .authority
            .live_journal()
            .and_then(|journal| {
                self.authority.verify(&journal)?;
                Ok(journal)
            })
            .map_err(|error| StageFailure::from_progress(Vec::new(), error.into()))?;
        let stages = stage_entries(
            self.request.entries,
            self.ids,
            |rights, fd, admitted, id| {
                let verify = || {
                    self.authority.verify(&journal)?;
                    if stamp(&fd)? != admitted {
                        return Err(denied());
                    }
                    Ok(())
                };
                verify()?;
                let stat = fstat(&fd).map_err(io::Error::from)?;
                let identity = Identity {
                    dev: stat.st_dev,
                    ino: stat.st_ino,
                };
                self.authority.root.stage_with_id(
                    &fd,
                    identity,
                    rights == Rights::ReadOnly,
                    id,
                    &verify,
                )
            },
        )
        .map_err(|(stages, error)| StageFailure::from_progress(stages, error))?;
        let grant = Grant {
            stages,
            authority: self.authority,
            peer_uid: self.request.peer_uid,
            peer_pid: self.request.peer_pid,
        };
        if let Err(error) = grant.verify_paths(&journal) {
            return Err(StageFailure::from_progress(grant.stages, error.into()));
        }
        Ok(grant)
    }
}

fn stage_entries<T, E>(
    entries: Vec<(u8, Rights, OwnedFd, Stamp)>,
    ids: Vec<MountStageId>,
    mut stage: impl FnMut(Rights, OwnedFd, Stamp, MountStageId) -> Result<T, E>,
) -> Result<Vec<T>, (Vec<T>, E)> {
    let mut completed = Vec::with_capacity(ids.len());
    for ((_, rights, fd, admitted), id) in entries.into_iter().zip(ids) {
        match stage(rights, fd, admitted, id) {
            Ok(value) => completed.push(value),
            Err(error) => return Err((completed, error)),
        }
    }
    Ok(completed)
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    version: u8,
    attempt: String,
    peer_uid: u32,
    peer_pid: i32,
    root: (u64, u64, u64),
    slots: Vec<RecordSlot>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct RecordSlot {
    slot: u8,
    writable: bool,
    dev: u64,
    ino: u64,
    mount: u64,
    stage: String,
}
fn valid_name(name: &str) -> bool {
    name.strip_prefix("noko-oci-").is_some_and(|id| {
        id.len() == 32
            && id
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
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
            journal: Arc::new(Journal {
                root: path.to_owned(),
                fd,
                capacity,
                owner_uid: 0,
            }),
        })
    }
    /// Persist a never-reused reservation before any mount side effect.
    /// A failed or interrupted allocation remains charged if its file exists.
    pub fn reserve(
        &mut self,
        request: ReceivedRequest,
        root: &MountStageRoot,
    ) -> io::Result<Lease> {
        self.journal.verify_binding()?;
        let lease = self.reserve_locked(request, root)?;
        lease.authority.verify(&self.journal)?;
        Ok(lease)
    }
}

impl Journal {
    fn verify_binding(&self) -> io::Result<()> {
        let current = directory(&self.root)?;
        if object_identity(&self.fd)? != object_identity(&current)? {
            return Err(denied());
        }
        owner(&self.fd, true, self.owner_uid)
    }

    fn paired_root(&self, root: &MountStageRoot) -> io::Result<(u64, u64, u64)> {
        let stage_path = root.root_path();
        if stage_path.starts_with(&self.root) || self.root.starts_with(stage_path) {
            return Err(denied());
        }
        let (dev, ino, _) = object_identity(&self.fd)?;
        let authority = root.authority()?;
        if (authority.0, authority.1) == (dev, ino) {
            return Err(denied());
        }
        Ok(authority)
    }

    fn record_identity(&self, fd: impl AsFd) -> io::Result<(u64, u64, u64)> {
        let info = fstat(&fd)?;
        if FileType::from_raw_mode(info.st_mode) != FileType::RegularFile
            || info.st_uid != self.owner_uid
            || info.st_mode & 0o7777 != 0o600
            || info.st_nlink != 1
        {
            return Err(denied());
        }
        object_identity(fd)
    }

    fn open_record(&self, name: impl rustix::path::Arg + Copy) -> io::Result<File> {
        let flags = OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let resolve = ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV;
        let pinned = openat2(&self.fd, name, OFlags::PATH | flags, Mode::empty(), resolve)?;
        let expected = self.record_identity(&pinned)?;
        // A substituted FIFO between the two opens must not block the journal lock.
        let record = openat2(
            &self.fd,
            name,
            OFlags::RDONLY | OFlags::NONBLOCK | flags,
            Mode::empty(),
            resolve,
        )?;
        if self.record_identity(&record)? != expected {
            return Err(denied());
        }
        Ok(File::from(record))
    }

    fn verify_reservation(&self, reservation: &Reservation) -> io::Result<()> {
        let name = format!("lease-{}", reservation.attempt);
        let file = self.open_record(name.as_str())?;
        if self.record_identity(&file)? != self.record_identity(&reservation.file)?
            || read_record(file)? != reservation.bytes
        {
            return Err(denied());
        }
        Ok(())
    }

    fn validate_records(&self) -> io::Result<HashSet<String>> {
        let mut names = HashSet::new();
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
            let bytes = read_record(self.open_record(name)?)?;
            let stored: Record = serde_json::from_slice(&bytes).map_err(|_| denied())?;
            if stored.version != 1
                || stored.peer_uid == 0
                || stored.peer_pid <= 0
                || !valid_name(&stored.attempt)
                || stored.slots.is_empty()
                || stored.slots.len() > 8
                || stored.attempt.as_bytes() != &name.to_bytes()[6..]
                || !names.insert(stored.attempt.clone())
            {
                return Err(denied());
            }
            let mut slot_ids = HashSet::new();
            for slot in stored.slots {
                if !valid_name(&slot.stage)
                    || !names.insert(slot.stage)
                    || !slot_ids.insert(slot.slot)
                {
                    return Err(denied());
                }
            }
            count = count.checked_add(1).ok_or_else(denied)?;
            if count >= self.capacity {
                return Err(io::Error::other("broker lease capacity exhausted"));
            }
        }
        Ok(names)
    }
}

impl Custody {
    fn reserve_locked(&self, request: ReceivedRequest, root: &MountStageRoot) -> io::Result<Lease> {
        let journal = &self.journal;
        let authority = journal.paired_root(root)?;
        let mut names = journal.validate_records()?;
        let mut ids = Vec::with_capacity(request.entries.len());
        for _ in &request.entries {
            ids.push(MountStageId::new()?);
        }
        let record = MountStageId::new()?;
        if !names.insert(record.name().to_owned())
            || ids.iter().any(|id| !names.insert(id.name().to_owned()))
        {
            return Err(denied());
        }
        let attempt = record.name().to_owned();
        let name = format!("lease-{attempt}");
        let mut slots = Vec::with_capacity(ids.len());
        for ((slot, rights, fd, admitted), id) in request.entries.iter().zip(&ids) {
            if stamp(fd)? != *admitted {
                return Err(denied());
            }
            let (dev, ino, mount) = object_identity(fd)?;
            slots.push(RecordSlot {
                slot: *slot,
                writable: *rights == Rights::Writable,
                dev,
                ino,
                mount,
                stage: id.name().to_owned(),
            });
        }
        let record = Record {
            version: 1,
            attempt: attempt.clone(),
            peer_uid: request.peer_uid,
            peer_pid: request.peer_pid,
            root: authority,
            slots,
        };
        let mut bytes = serde_json::to_vec(&record).map_err(io::Error::other)?;
        bytes.push(b'\n');
        let mut file = File::from(openat2(
            &journal.fd,
            name.as_str(),
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
            ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
        )?);
        // Sync the directory before writing: even a partial record remains a charge.
        fsync(&journal.fd)?;
        fchmod(&file, Mode::from_raw_mode(0o600))?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fsync(&journal.fd)?;
        Ok(Lease {
            request,
            ids,
            authority: StageAuthority {
                journal: Arc::downgrade(journal),
                root: root.clone(),
                root_stamp: authority,
                reservation: Reservation {
                    attempt,
                    file,
                    bytes,
                },
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustix::fs::mkfifoat;
    use std::{fs, os::unix::fs::PermissionsExt, sync::mpsc, time::Duration};

    fn fixture(path: &Path, capacity: usize) -> Custody {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        let fd = directory(path).unwrap();
        flock(&fd, FlockOperation::NonBlockingLockExclusive).unwrap();
        Custody {
            journal: Arc::new(Journal {
                root: path.to_owned(),
                fd,
                capacity,
                owner_uid: rustix::process::getuid().as_raw(),
            }),
        }
    }
    fn record() -> Record {
        Record {
            version: 1,
            attempt: MountStageId::new().unwrap().name().to_owned(),
            peer_uid: 123,
            peer_pid: 42,
            root: (1, 2, 3),
            slots: vec![RecordSlot {
                slot: 7,
                writable: false,
                dev: 4,
                ino: 5,
                mount: 6,
                stage: MountStageId::new().unwrap().name().to_owned(),
            }],
        }
    }
    fn save(root: &Path, record: &Record) {
        let path = root.join(format!("lease-{}", record.attempt));
        fs::write(&path, serde_json::to_vec(record).unwrap()).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }

    fn test_lease(custody: &Custody, stage_root: &Path) -> Lease {
        let root = MountStageRoot::test_pin(stage_root);
        let source = openat2(
            CWD,
            stage_root,
            OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_SYMLINKS,
        )
        .unwrap();
        let admitted = stamp(&source).unwrap();
        let record = record();
        save(&custody.journal.root, &record);
        let name = format!("lease-{}", record.attempt);
        let file = custody.journal.open_record(name.as_str()).unwrap();
        Lease {
            request: ReceivedRequest {
                peer_uid: record.peer_uid,
                peer_pid: record.peer_pid,
                entries: vec![(7, Rights::ReadOnly, source, admitted)],
            },
            ids: vec![MountStageId::new().unwrap()],
            authority: StageAuthority {
                journal: Arc::downgrade(&custody.journal),
                root,
                root_stamp: record.root,
                reservation: Reservation {
                    attempt: record.attempt,
                    file,
                    bytes: fs::read(custody.journal.root.join(name)).unwrap(),
                },
            },
        }
    }

    #[test]
    fn validly_named_fifo_is_rejected_without_waiting_for_a_writer() {
        let root = tempfile::tempdir().unwrap();
        let custody = fixture(root.path(), 2);
        let name = format!("lease-{}", record().attempt);
        mkfifoat(&custody.journal.fd, name.as_str(), Mode::RUSR | Mode::WUSR).unwrap();
        let (send, receive) = mpsc::channel();
        let verifier = std::thread::spawn(move || {
            send.send(custody.journal.validate_records()).unwrap();
        });
        let result = receive.recv_timeout(Duration::from_secs(2));
        assert_eq!(
            result.unwrap().unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        verifier.join().unwrap();
    }

    #[test]
    fn live_lock_is_required_before_staging_and_is_not_transferred_to_a_reopened_journal() {
        let journal = tempfile::tempdir().unwrap();
        let stage = tempfile::tempdir().unwrap();
        let custody = fixture(journal.path(), 2);
        let lease = test_lease(&custody, stage.path());
        let in_flight = lease.authority.live_journal().unwrap();
        drop(custody);
        let separate = directory(journal.path()).unwrap();
        assert!(flock(&separate, FlockOperation::NonBlockingLockExclusive).is_err());
        drop(in_flight);
        let reopened = fixture(journal.path(), 2);
        let failure = lease.stage().err().expect("orphaned lease staged");
        assert!(failure.stages.is_empty());
        assert!(stage.path().read_dir().unwrap().next().is_none());
        assert_eq!(reopened.journal.validate_records().unwrap().len(), 2);
    }

    #[test]
    fn reservation_bytes_and_exact_inode_must_still_be_bound() {
        let journal = tempfile::tempdir().unwrap();
        let stage = tempfile::tempdir().unwrap();
        let custody = fixture(journal.path(), 2);
        let lease = test_lease(&custody, stage.path());
        let reservation = &lease.authority.reservation;
        let path = journal
            .path()
            .join(format!("lease-{}", reservation.attempt));
        custody.journal.verify_reservation(reservation).unwrap();
        fs::write(&path, b"changed").unwrap();
        assert!(custody.journal.verify_reservation(reservation).is_err());
        fs::write(&path, &reservation.bytes).unwrap();
        custody.journal.verify_reservation(reservation).unwrap();
        fs::rename(&path, journal.path().join("original")).unwrap();
        fs::write(&path, &reservation.bytes).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(custody.journal.verify_reservation(reservation).is_err());
        assert!(lease.stage().is_err());
        assert!(stage.path().read_dir().unwrap().next().is_none());
    }
    #[test]
    fn durable_charge_survives_restart_and_malformed_records_block() {
        let root = tempfile::tempdir().unwrap();
        let r = record();
        {
            let journal = fixture(root.path(), 2);
            save(root.path(), &r);
            assert_eq!(journal.journal.validate_records().unwrap().len(), 2);
        }
        let journal = fixture(root.path(), 1);
        assert!(journal.journal.validate_records().is_err());
        let path = root.path().join(format!("lease-{}", r.attempt));
        fs::write(path, b"{partial").unwrap();
        assert!(journal.journal.validate_records().is_err());
    }
    #[test]
    fn duplicate_stages_and_foreign_entries_are_rejected() {
        let root = tempfile::tempdir().unwrap();
        let journal = fixture(root.path(), 4);
        let a = record();
        let mut b = record();
        b.slots[0].stage = a.slots[0].stage.clone();
        save(root.path(), &a);
        save(root.path(), &b);
        assert!(journal.journal.validate_records().is_err());
        fs::remove_file(root.path().join(format!("lease-{}", b.attempt))).unwrap();
        fs::write(root.path().join("foreign"), b"").unwrap();
        assert!(journal.journal.validate_records().is_err());
    }
    #[test]
    fn partial_staging_retains_prior_witness_and_stops() {
        let open_path = |path| {
            openat2(
                CWD,
                path,
                OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
                Mode::empty(),
                ResolveFlags::NO_SYMLINKS,
            )
            .unwrap()
        };
        let root = open_path("/");
        let other = open_path("/tmp");
        let identity = fstat(&root).unwrap().st_ino;
        let root_stamp = stamp(&root).unwrap();
        let other_stamp = stamp(&other).unwrap();
        let first = MountStageId::new().unwrap();
        let first_name = first.name().to_owned();
        let temp = tempfile::tempdir().unwrap();
        fs::create_dir(temp.path().join(&first_name)).unwrap();
        let stage_root = MountStageRoot::test_pin(temp.path());
        let second = MountStageId::new().unwrap();
        let mut calls = 0;
        let result = stage_entries(
            vec![
                (1, Rights::ReadOnly, root, root_stamp),
                (2, Rights::Writable, other, other_stamp),
            ],
            vec![first, second],
            |rights, fd, _, id| {
                calls += 1;
                if calls == 1 {
                    assert_eq!(rights, Rights::ReadOnly);
                    assert_eq!(fstat(fd).unwrap().st_ino, identity);
                    assert_eq!(id.name(), first_name);
                    let stage = stage_root.test_placeholder(id.name());
                    assert_eq!(stage.path(), Some(temp.path().join(&first_name).as_path()));
                    Ok(stage)
                } else {
                    assert_eq!(rights, Rights::Writable);
                    Err(MountStageError::Preparation(denied()))
                }
            },
        );
        let (partial, error) = result.err().expect("staging unexpectedly succeeded");
        let failure = StageFailure::from_progress(partial, error);
        let witnesses: &[MountRollback] = &failure.stages;
        assert_eq!(witnesses.len(), 1);
        assert!(temp.path().join(&first_name).is_dir());
        assert_eq!(calls, 2);
    }

    #[test]
    fn replacement_journal_is_not_accepted() {
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().join("journal");
        let stage = parent.path().join("stage");
        fs::create_dir(&path).unwrap();
        fs::create_dir(&stage).unwrap();
        let journal = fixture(&path, 1);
        let lease = test_lease(&journal, &stage);
        let attempt = lease.authority.reservation.attempt.clone();
        fs::rename(&path, parent.path().join("original")).unwrap();
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(journal.journal.verify_binding().is_err());
        let failure = lease.stage().err().expect("replacement journal accepted");
        assert!(failure.stages.is_empty());
        assert!(stage.read_dir().unwrap().next().is_none());
        assert!(
            parent
                .path()
                .join("original")
                .join(format!("lease-{attempt}"))
                .is_file()
        );
    }

    #[test]
    fn grant_declines_paths_after_custody_expires_and_retains_cleanup() {
        let journal = tempfile::tempdir().unwrap();
        let stage = tempfile::tempdir().unwrap();
        let custody = fixture(journal.path(), 2);
        let lease = test_lease(&custody, stage.path());
        let name = lease.ids[0].name();
        fs::create_dir(stage.path().join(name)).unwrap();
        let staged = lease.authority.root.test_placeholder(name);
        let grant = Grant {
            stages: vec![staged],
            authority: lease.authority,
            peer_uid: lease.request.peer_uid,
            peer_pid: lease.request.peer_pid,
        };
        drop(custody);
        assert_eq!(
            grant.stage_paths().unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        assert_eq!(grant.into_cleanup().len(), 1);
    }

    #[test]
    fn overlapping_journal_and_stage_paths_are_rejected() {
        let root = tempfile::tempdir().unwrap();
        let journal = fixture(root.path(), 2);
        let child = root.path().join("nested-stage");
        fs::create_dir(&child).unwrap();
        let stage = MountStageRoot::test_pin(&child);
        assert_eq!(
            journal.journal.paired_root(&stage).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied,
        );
    }
}
