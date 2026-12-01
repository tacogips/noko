use super::transport::{ReceivedRequest, Rights, Stamp, stamp};
use crate::mount_stage::{
    MountRollback, MountStage, MountStageError, MountStageId, MountStageRoot,
};
use noko_fsafe::Identity;
use rustix::fs::{
    AtFlags, CWD, Dir, FileType, FlockOperation, Mode, OFlags, RenameFlags, ResolveFlags,
    StatxFlags, fchmod, flock, fstat, fsync, openat2, renameat_with, statx,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::{
    fs::File,
    io::{self, Read, Write},
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    path::{Component, Path, PathBuf},
    sync::{Arc, Weak},
};

mod create_spec;
mod engine;
mod lost_create;
mod podman_init;
pub(super) use create_spec::{CreateMount, CreateSpec, verify_effective};
pub use create_spec::{EngineProfile, Workload};
pub use lost_create::LostCreateOutcome;
mod retirement;
mod stage_records;
pub use engine::EngineIntent;
pub use retirement::RetirementFailure;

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

fn pending_record(name: &[u8]) -> Option<(&str, &str)> {
    let text = std::str::from_utf8(name).ok()?.strip_prefix("pending-")?;
    if let Some((attempt, _)) = stage_records::parse_name(text) {
        return Some(("stage", attempt));
    }
    let (kind, attempt) = text.split_once('-')?;
    if matches!(
        kind,
        "lease"
            | "intent"
            | "container"
            | "init"
            | "cold"
            | "witness"
            | "start"
            | "cancel"
            | "create"
            | "request"
            | "remove"
            | "absent"
            | "released"
    ) && valid_name(attempt)
    {
        Some((kind, attempt))
    } else {
        None
    }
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
    #[cfg(test)]
    synthetic_paths: Option<Vec<std::path::PathBuf>>,
    stages: Vec<MountStage>,
    bindings: Vec<(u8, Rights, Stamp)>,
    authority: StageAuthority,
    peer_uid: u32,
    peer_gid: u32,
    peer_pid: i32,
}

/// An expected registered slot and the exact admitted directory descriptor.
pub struct StageBinding<'a> {
    pub slot: u8,
    pub rights: Rights,
    pub source: BorrowedFd<'a>,
}

fn verify_bindings(
    stored: &[(u8, Rights, Stamp)],
    expected: &[StageBinding<'_>],
) -> io::Result<()> {
    if stored.len() != expected.len() {
        return Err(denied());
    }
    for ((slot, rights, source), expected) in stored.iter().zip(expected) {
        if *slot != expected.slot
            || *rights != expected.rights
            || *source != stamp(expected.source)?
        {
            return Err(denied());
        }
    }
    Ok(())
}
impl Grant {
    pub(super) fn verify_host_stage(
        &self,
        root: &MountStageRoot,
        peer: (u32, u32, i32),
        bindings: &[StageBinding<'_>],
    ) -> io::Result<()> {
        let journal = self.authority.live_journal()?;
        self.authority.verify(&journal)?;
        if self.peer() != peer || journal.paired_root(root)? != self.authority.root_stamp {
            return Err(denied());
        }
        self.stage_paths_for(bindings)?;
        self.authority.verify(&journal)
    }
    /// Verify the ordered slot, rights and source identities before acquiring paths.
    pub(in crate::mount_broker) fn stage_paths_for(
        &self,
        expected: &[StageBinding<'_>],
    ) -> io::Result<Vec<&Path>> {
        verify_bindings(&self.bindings, expected)?;
        self.stage_paths()
    }
    /// Recheck journal custody and every attachment at path acquisition time.
    fn stage_paths(&self) -> io::Result<Vec<&Path>> {
        let journal = self.authority.live_journal()?;
        self.verify_paths(&journal)
    }

    fn verify_paths(&self, journal: &Journal) -> io::Result<Vec<&Path>> {
        self.authority.verify(journal)?;
        #[cfg(test)]
        if let Some(paths) = &self.synthetic_paths {
            self.authority.verify(journal)?;
            return Ok(paths.iter().map(|path| path.as_path()).collect());
        }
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
    pub fn peer(&self) -> (u32, u32, i32) {
        (self.peer_uid, self.peer_gid, self.peer_pid)
    }
}

/// A failed multi-stage operation retains all successful stages and any rollback witness.
/// Its journal charge remains in place, including after this value is dropped.
pub struct StageFailure {
    /// Cleanup handles for the completed stages. The failing stage may be in `error`.
    pub stages: Vec<MountRollback>,
    pub error: MountStageError,
}

/// A failed owned staging operation keeps the admitted descriptors or lease.
pub enum OwnedStageFailure {
    /// No staging was attempted; the original lease is available for retry.
    Descriptor { error: io::Error, lease: Box<Lease> },
    /// Staging failed; cleanup witnesses and exact descriptor copies remain owned.
    Stage {
        failure: StageFailure,
        bindings: Vec<super::OwnedStageBinding>,
    },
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
    /// Stage the admitted transfer while retaining its exact descriptor bindings.
    /// A failed duplication leaves the lease untouched and performs no mount work.
    pub fn stage_owned(self) -> Result<super::HostStageProvision, OwnedStageFailure> {
        let bindings = self
            .request
            .entries
            .iter()
            .map(|(slot, rights, fd, _)| {
                Ok(super::OwnedStageBinding {
                    slot: *slot,
                    rights: *rights,
                    source: fd.try_clone()?,
                })
            })
            .collect::<io::Result<Vec<_>>>();
        let bindings = match bindings {
            Ok(bindings) => bindings,
            Err(error) => {
                return Err(OwnedStageFailure::Descriptor {
                    error,
                    lease: Box::new(self),
                });
            }
        };
        let root = self.authority.root.clone();
        let peer = (
            self.request.peer_uid,
            self.request.peer_gid,
            self.request.peer_pid,
        );
        match self.stage() {
            Ok(grant) => Ok(super::HostStageProvision::new(grant, root, bindings, peer)),
            Err(failure) => Err(OwnedStageFailure::Stage { failure, bindings }),
        }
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
        let bindings = self
            .request
            .entries
            .iter()
            .map(|(slot, rights, _, stamp)| (*slot, *rights, *stamp))
            .collect();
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
                let stage_name = id.name().to_owned();
                self.authority.root.stage_with_evidence(
                    &fd,
                    identity,
                    rights == Rights::ReadOnly,
                    id,
                    &verify,
                    &|evidence| {
                        if let Some(evidence) = evidence {
                            verify()?;
                            stage_records::publish(
                                &journal,
                                &self.authority.reservation.attempt,
                                &stage_name,
                                evidence,
                            )?;
                            verify()?;
                        }
                        Ok(())
                    },
                )
            },
        )
        .map_err(|(stages, error)| StageFailure::from_progress(stages, error))?;
        let grant = Grant {
            #[cfg(test)]
            synthetic_paths: None,
            stages,
            bindings,
            authority: self.authority,
            peer_uid: self.request.peer_uid,
            peer_gid: self.request.peer_gid,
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
    peer_gid: u32,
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

    // An interrupted publication is isolated to its attempt and remains charged.
    fn verify_no_pending(&self, attempt: &str) -> io::Result<()> {
        for entry in Dir::read_from(&self.fd)? {
            let entry = entry?;
            let name = entry.file_name();
            let stage_prefix = format!("pending-stage-{attempt}--");
            if name.to_bytes().starts_with(stage_prefix.as_bytes())
                || pending_record(name.to_bytes())
                    .is_some_and(|(_, pending_attempt)| pending_attempt == attempt)
            {
                return Err(denied());
            }
        }
        Ok(())
    }

    fn publish_record(&self, name: &str, bytes: &[u8]) -> io::Result<File> {
        let pending = format!("pending-{name}");
        let mut file = File::from(openat2(
            &self.fd,
            pending.as_str(),
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
            ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
        )?);
        // Persist the charge before writing, then publish only complete records.
        fsync(&self.fd)?;
        fchmod(&file, Mode::from_raw_mode(0o600))?;
        file.write_all(bytes)?;
        file.sync_all()?;
        renameat_with(
            &self.fd,
            pending.as_str(),
            &self.fd,
            name,
            RenameFlags::NOREPLACE,
        )?;
        fsync(&self.fd)?;
        Ok(file)
    }

    fn verify_reservation(&self, reservation: &Reservation) -> io::Result<()> {
        self.verify_no_pending(&reservation.attempt)?;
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
        self.validate_records_inner(true)
    }

    fn validate_records_inner(&self, enforce_capacity: bool) -> io::Result<HashSet<String>> {
        let mut names = HashSet::new();
        let mut attempts = HashSet::new();
        let mut intents = HashMap::new();
        let mut containers = HashMap::new();
        let mut creates = HashMap::new();
        let mut requests = HashMap::new();
        let mut podman_requests = HashSet::new();
        let mut starts = HashMap::new();
        let mut inits = HashMap::new();
        let mut witnesses = HashMap::new();
        let mut cold_records = HashMap::new();
        let mut removes = HashMap::new();
        let mut absences = HashMap::new();
        let mut cancellations = HashMap::new();
        let mut releases = HashMap::new();
        let mut count = 0usize;
        let mut pending_leases = HashSet::new();
        let mut reserved_stages = HashMap::new();
        let mut stage_records = HashMap::new();
        let mut detached_mounts = HashSet::new();
        for entry in Dir::read_from(&self.fd)? {
            let entry = entry?;
            let name = entry.file_name();
            if matches!(name.to_bytes(), b"." | b"..") {
                continue;
            }
            if let Some((kind, attempt)) = pending_record(name.to_bytes()) {
                // Validate ownership and type even though contents may be torn.
                self.open_record(name)?;
                if kind == "lease" {
                    pending_leases.insert(attempt.to_owned());
                }
                continue;
            }
            if name.to_bytes().starts_with(b"stage-") {
                let text = name.to_str().map_err(|_| denied())?;
                let record = stage_records::read(self, text)?;
                let binding = record.binding();
                if !detached_mounts.insert(binding.detached_mount)
                    || stage_records
                        .insert(binding.key, (binding.source, binding.placeholder_dev))
                        .is_some()
                {
                    return Err(denied());
                }
                continue;
            }
            if name.to_bytes().starts_with(b"request-") {
                let text = name.to_str().map_err(|_| denied())?;
                let request = engine::read_create_request(self, text)?;
                if request.profile == Some(EngineProfile::PodmanCompat) {
                    podman_requests.insert(request.attempt.clone());
                }
                if requests.insert(request.attempt, request.engine).is_some() {
                    return Err(denied());
                }
                continue;
            }
            if name.to_bytes().starts_with(b"cold-") {
                let text = name.to_str().map_err(|_| denied())?;
                let record = podman_init::read_cold_cleanup(self, text)?;
                if cold_records
                    .insert(record.attempt, (record.engine, Some(record.container)))
                    .is_some()
                {
                    return Err(denied());
                }
                continue;
            }
            if name.to_bytes().starts_with(b"witness-") {
                let text = name.to_str().map_err(|_| denied())?;
                let witness = podman_init::read_witness(self, text)?;
                if witnesses
                    .insert(witness.attempt, (witness.engine, Some(witness.container)))
                    .is_some()
                {
                    return Err(denied());
                }
                continue;
            }
            if [
                b"intent-".as_slice(),
                b"container-",
                b"start-",
                b"init-",
                b"cancel-",
                b"create-",
                b"remove-",
                b"absent-",
                b"released-",
            ]
            .iter()
            .any(|prefix| name.to_bytes().starts_with(prefix))
            {
                let text = name.to_str().map_err(|_| denied())?;
                let marker = engine::read_marker(self, text)?;
                let records = if text.starts_with("intent-") {
                    &mut intents
                } else if text.starts_with("container-") {
                    &mut containers
                } else if text.starts_with("create-") {
                    &mut creates
                } else if text.starts_with("remove-") {
                    &mut removes
                } else if text.starts_with("absent-") {
                    &mut absences
                } else if text.starts_with("released-") {
                    &mut releases
                } else if text.starts_with("init-") {
                    &mut inits
                } else if text.starts_with("start-") {
                    &mut starts
                } else {
                    &mut cancellations
                };
                if records
                    .insert(marker.attempt, (marker.engine, marker.container))
                    .is_some()
                {
                    return Err(denied());
                }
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
            attempts.insert(stored.attempt.clone());
            let mut slot_ids = HashSet::new();
            for slot in stored.slots {
                reserved_stages.insert(
                    (stored.attempt.clone(), slot.stage.clone()),
                    ((slot.dev, slot.ino), stored.root.0),
                );
                if !valid_name(&slot.stage)
                    || !names.insert(slot.stage)
                    || !slot_ids.insert(slot.slot)
                {
                    return Err(denied());
                }
            }
            count = count.checked_add(1).ok_or_else(denied)?;
        }
        if stage_records
            .iter()
            .any(|(key, source)| reserved_stages.get(key) != Some(source))
            || requests.iter().any(|(attempt, engine)| {
                creates.get(attempt).map(|(value, _)| value) != Some(engine)
            })
            || intents.keys().any(|attempt| !attempts.contains(attempt))
            || containers.iter().any(|(attempt, (engine, _))| {
                creates.get(attempt).map(|(value, _)| value) != Some(engine)
            })
            || creates.iter().any(|(attempt, (engine, _))| {
                intents.get(attempt).map(|(value, _)| value) != Some(engine)
            })
            || cold_records.iter().any(|(attempt, marker)| {
                !podman_requests.contains(attempt) || containers.get(attempt) != Some(marker)
            })
            || inits
                .iter()
                .any(|(attempt, marker)| containers.get(attempt) != Some(marker))
            || witnesses
                .iter()
                .any(|(attempt, marker)| inits.get(attempt) != Some(marker))
            || starts.iter().any(|(attempt, marker)| {
                podman_requests.contains(attempt) && witnesses.get(attempt) != Some(marker)
            })
            || starts
                .iter()
                .any(|(attempt, marker)| containers.get(attempt) != Some(marker))
            || removes
                .iter()
                .any(|(attempt, marker)| containers.get(attempt) != Some(marker))
            || absences
                .iter()
                .any(|(attempt, marker)| removes.get(attempt) != Some(marker))
            || releases
                .iter()
                .any(|(attempt, marker)| absences.get(attempt) != Some(marker))
            || cancellations.iter().any(|(attempt, (engine, _))| {
                intents.get(attempt).map(|(value, _)| value) != Some(engine)
            })
        {
            return Err(denied());
        }
        count = count
            .checked_add(pending_leases.difference(&attempts).count())
            .ok_or_else(denied)?;
        names.extend(pending_leases);
        if enforce_capacity && count.saturating_sub(releases.len()) >= self.capacity {
            return Err(io::Error::other("broker lease capacity exhausted"));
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
            peer_gid: request.peer_gid,
            peer_pid: request.peer_pid,
            root: authority,
            slots,
        };
        let mut bytes = serde_json::to_vec(&record).map_err(io::Error::other)?;
        bytes.push(b'\n');
        let file = journal.publish_record(&name, &bytes)?;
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
mod tests;
#[cfg(test)]
pub(super) use tests::{cold_test_intent, write_native_lost_create_request};
