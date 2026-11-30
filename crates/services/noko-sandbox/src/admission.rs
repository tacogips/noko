//! Weighted, cross-process admission backed by independent kernel locks.

use std::{
    fs::File,
    io::{Read, Seek, Write},
    path::{Component, Path, PathBuf},
    time::Duration,
};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{
    FsafeError, Identity, OwnerCheck, Root, SyncMode, check_owner_policy, current_euid,
};
use noko_workflow::model::Admission;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::{EnvMap, policy::runtime_directory};

const GATE: &str = "admission.lock";
const CAPACITY: &str = "capacity";
const POLL: Duration = Duration::from_millis(25);
const MAX_SECONDS: Duration = Duration::from_secs(3600);
const LOCK_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

/// Host admission errors contain no paths or environment values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum AdmissionError {
    #[error("sandbox admission blocked: {0}")]
    Blocked(&'static str),
    #[error("sandbox admission wait elapsed")]
    TimedOut,
    #[error("sandbox admission has insufficient execution time remaining")]
    InsufficientTime,
    #[error("sandbox admission cancelled")]
    Cancelled,
}

/// Host-configured pool that coordinates independent processes.
pub struct AdmissionPool {
    root: Root,
    path: PathBuf,
    capacity: u8,
    wait_timeout: Duration,
    minimum_remaining: Duration,
    quarantine_fenced: bool,
}

/// Dropping the lease closes every slot descriptor and releases its weight.
#[must_use]
pub struct AdmissionLease {
    slots: Vec<(String, Identity, LockFile, File)>,
    armed: bool,
    root: Root,
    path: PathBuf,
}

impl AdmissionLease {
    #[must_use]
    pub fn weight(&self) -> usize {
        self.slots.len()
    }

    /// Persist a fail-stop marker before starting external work. A dropped armed
    /// lease leaves its slots fenced until an operator resolves the lifecycle.
    pub fn arm_fail_stop(&mut self) -> Result<(), AdmissionError> {
        self.verify_bindings()?;
        self.armed = true;
        for (_, _, _, file) in &mut self.slots {
            file.rewind()
                .and_then(|()| file.write_all(b"active\n"))
                .and_then(|()| file.sync_all())
                .map_err(|_| blocked("cannot persist admission fail-stop marker"))?;
        }
        self.root
            .sync_dir(SyncMode::StandardFsync)
            .map_err(|_| blocked("cannot sync admission fail-stop directory"))?;
        self.verify_bindings()?;
        Ok(())
    }

    fn verify_bindings(&self) -> Result<(), AdmissionError> {
        let current = Root::open(&self.path, true, None)
            .map_err(|_| blocked("admission pool directory is unavailable"))?;
        let info = current
            .stat_at("")
            .map_err(|_| blocked("cannot inspect admission pool directory"))?
            .info;
        if info.identity != self.root.identity()
            || info.uid != current_euid()
            || info.mode & 0o022 != 0
        {
            return Err(blocked("admission pool directory is not owner-controlled"));
        }
        for (name, identity, _, _) in &self.slots {
            let info = current
                .stat_at(name)
                .map_err(|_| blocked("admission lock file changed"))?
                .info;
            if info.identity != *identity
                || check_owner_policy(&info, &LOCK_FILE, current_euid()).is_err()
            {
                return Err(blocked("admission lock file changed"));
            }
        }
        Ok(())
    }

    /// Clear the fail-stop fence only when shutdown was proved.
    pub fn confirm_stopped(
        &mut self,
        proof: noko_procrun::ShutdownProof,
    ) -> Result<(), AdmissionError> {
        if proof == noko_procrun::ShutdownProof::Unverified {
            return Err(blocked("shutdown remains unverified"));
        }
        if self.armed {
            for (_, _, _, file) in &mut self.slots {
                file.set_len(0)
                    .and_then(|()| file.sync_all())
                    .map_err(|_| blocked("cannot clear admission fail-stop marker"))?;
            }
            self.armed = false;
        }
        Ok(())
    }
}

impl AdmissionPool {
    /// Open or create the pool at an explicitly supplied host path.
    pub fn new(
        path: &Path,
        capacity: u8,
        wait_timeout: Duration,
        minimum_remaining: Duration,
    ) -> Result<Self, AdmissionError> {
        if !(1..=64).contains(&capacity)
            || !(Duration::from_secs(1)..=MAX_SECONDS).contains(&wait_timeout)
            || minimum_remaining > MAX_SECONDS
        {
            return Err(blocked("invalid pool capacity or timing"));
        }
        let (path, expected) = runtime_directory(path, true)
            .map_err(|_| blocked("invalid host admission pool directory"))?;
        let root = open_or_create(&path)?;
        if expected.is_some_and(|identity| root.identity() != identity) {
            return Err(blocked("admission pool directory changed"));
        }
        let pool = Self {
            root,
            path,
            capacity,
            wait_timeout,
            minimum_remaining,
            quarantine_fenced: false,
        };
        pool.verify_root()?;
        Ok(pool)
    }

    /// Opt in to treating fenced slots as individually unavailable. Intended for
    /// bounded browser stages whose orphan charges must not block healthy slots.
    #[must_use]
    pub fn with_fenced_slot_quarantine(mut self) -> Self {
        self.quarantine_fenced = true;
        self
    }

    /// Resolve the host-only directory binding from injected workflow environment.
    /// The caller uses the returned weight for the configured execution.
    pub fn from_workflow(config: &Admission, env: &EnvMap) -> Result<(Self, u8), AdmissionError> {
        let name = &config.directory_environment;
        if !name
            .bytes()
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            || config.weight == 0
            || config.weight > config.capacity
        {
            return Err(blocked("invalid workflow admission policy"));
        }
        let capacity = u8::try_from(config.capacity)
            .map_err(|_| blocked("invalid workflow admission capacity"))?;
        let weight = u8::try_from(config.weight)
            .map_err(|_| blocked("invalid workflow admission weight"))?;
        let path = env
            .get(name)
            .ok_or_else(|| blocked("admission pool directory is not configured by the host"))?;
        let pool = Self::new(
            Path::new(path),
            capacity,
            Duration::from_secs(config.wait_timeout_seconds.into()),
            Duration::from_secs(config.minimum_remaining_seconds.into()),
        )?;
        Ok((pool, weight))
    }

    /// Wait for all requested slots under one execution deadline. Every failed
    /// attempt drops its partial lease before the next poll.
    pub async fn acquire(
        &self,
        weight: u8,
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<AdmissionLease, AdmissionError> {
        if !(1..=self.capacity).contains(&weight) {
            return Err(blocked("invalid admission weight"));
        }
        let wait_deadline = Instant::now() + self.wait_timeout;
        let limit = deadline.min(wait_deadline);
        loop {
            self.require_time(deadline, limit, cancel)?;
            if let Some(lease) = self.try_acquire(weight)? {
                self.require_time(deadline, limit, cancel)?;
                return Ok(lease);
            }
            let wake = (Instant::now() + POLL).min(limit);
            tokio::select! {
                biased;
                () = cancel.cancelled() => return Err(AdmissionError::Cancelled),
                () = tokio::time::sleep_until(wake) => {}
            }
        }
    }

    fn require_time(
        &self,
        deadline: Instant,
        limit: Instant,
        cancel: &CancellationToken,
    ) -> Result<(), AdmissionError> {
        if cancel.is_cancelled() {
            return Err(AdmissionError::Cancelled);
        }
        let now = Instant::now();
        if now >= limit {
            return Err(AdmissionError::TimedOut);
        }
        if deadline.saturating_duration_since(now) < self.minimum_remaining {
            return Err(AdmissionError::InsufficientTime);
        }
        Ok(())
    }

    fn verify_root(&self) -> Result<(), AdmissionError> {
        let current = Root::open(&self.path, true, None)
            .map_err(|_| blocked("admission pool directory is unavailable"))?;
        let info = current
            .stat_at("")
            .map_err(|_| blocked("cannot inspect admission pool directory"))?
            .info;
        if info.identity != self.root.identity()
            || info.uid != current_euid()
            || info.mode & 0o022 != 0
        {
            return Err(blocked("admission pool directory is not owner-controlled"));
        }
        Ok(())
    }

    fn open_lock(&self, name: &str) -> Result<(File, Identity), AdmissionError> {
        let (file, info) = self
            .root
            .open_lock_file(name, 0o600)
            .map_err(|_| blocked("cannot open admission lock file"))?;
        check_owner_policy(&info, &LOCK_FILE, current_euid())
            .map_err(|_| blocked("admission lock is not an owner-only regular file"))?;
        if info.identity.dev != self.root.identity().dev {
            return Err(blocked("admission locks must share the pool filesystem"));
        }
        self.verify_entry(name, info.identity)?;
        Ok((file, info.identity))
    }

    fn verify_entry(&self, name: &str, identity: Identity) -> Result<(), AdmissionError> {
        let info = self
            .root
            .stat_at(name)
            .map_err(|_| blocked("admission lock file changed"))?
            .info;
        if info.identity != identity
            || check_owner_policy(&info, &LOCK_FILE, current_euid()).is_err()
        {
            return Err(blocked("admission lock file changed"));
        }
        Ok(())
    }

    fn try_acquire(&self, weight: u8) -> Result<Option<AdmissionLease>, AdmissionError> {
        self.verify_root()?;
        let (gate, gate_id) = self.open_lock(GATE)?;
        let gate = LockFile::from_file(gate);
        if !lock(&gate)? {
            return Ok(None);
        }
        let (probe, probe_identity) = self.open_lock(GATE)?;
        // Confirm the actual filesystem grants flock per opened description.
        // Some network filesystems emulate process-level POSIX record locks.
        if probe_identity != gate_id || lock(&LockFile::from_file(probe))? {
            return Err(blocked(
                "admission filesystem does not provide independent locks",
            ));
        }
        self.check_capacity()?;
        let mut slots = Vec::with_capacity(usize::from(weight));
        for index in 0..self.capacity {
            let name = index.to_string();
            let (mut file, identity) = self.open_lock(&name)?;
            let lock_file = LockFile::from_file(
                file.try_clone()
                    .map_err(|_| blocked("cannot duplicate admission lock"))?,
            );
            if lock(&lock_file)? {
                let mut marker = [0; 1];
                let count = file
                    .rewind()
                    .and_then(|()| file.read(&mut marker))
                    .map_err(|_| blocked("cannot read admission fail-stop marker"))?;
                if count != 0 {
                    if self.quarantine_fenced {
                        continue;
                    }
                    return Err(blocked("admission slot requires shutdown recovery"));
                }
                slots.push((name, identity, lock_file, file));
            }
            if slots.len() == usize::from(weight) {
                self.verify_root()?;
                self.verify_entry(GATE, gate_id)?;
                for (name, identity, _, _) in &slots {
                    self.verify_entry(name, *identity)?;
                }
                let root = Root::open(&self.path, true, None)
                    .map_err(|_| blocked("cannot pin admission pool directory"))?;
                if root.identity() != self.root.identity() {
                    return Err(blocked("admission pool directory changed"));
                }
                return Ok(Some(AdmissionLease {
                    slots,
                    armed: false,
                    root,
                    path: self.path.clone(),
                }));
            }
        }
        Ok(None)
    }

    fn check_capacity(&self) -> Result<(), AdmissionError> {
        let (mut file, identity) = self.open_lock(CAPACITY)?;
        let expected = format!("{}\n", self.capacity);
        let mut record = Vec::new();
        (&mut file)
            .take(32)
            .read_to_end(&mut record)
            .map_err(|_| blocked("cannot read admission capacity"))?;
        if record == expected.as_bytes() {
            return self.verify_entry(CAPACITY, identity);
        }
        // A short digits-only record is an interrupted first write. The gate
        // ensures no lease was admitted under that incomplete record.
        if record.len() < 32 && record.iter().all(u8::is_ascii_digit) {
            file.set_len(0)
                .and_then(|()| file.rewind())
                .and_then(|()| file.write_all(expected.as_bytes()))
                .and_then(|()| file.sync_data())
                .map_err(|_| blocked("cannot record admission capacity"))?;
            return self.verify_entry(CAPACITY, identity);
        }
        if record
            .strip_suffix(b"\n")
            .is_some_and(|digits| !digits.is_empty() && digits.iter().all(u8::is_ascii_digit))
        {
            Err(blocked(
                "configured capacity differs from the shared admission pool",
            ))
        } else {
            Err(blocked("invalid shared admission capacity record"))
        }
    }
}

fn lock(file: &LockFile) -> Result<bool, AdmissionError> {
    file.try_lock(LockMode::Exclusive)
        .map_err(|_| blocked("admission lock operation failed"))
}

fn open_or_create(path: &Path) -> Result<Root, AdmissionError> {
    let unavailable = || blocked("cannot prepare host admission pool directory");
    let mut root = Root::open(Path::new("/"), true, None).map_err(|_| unavailable())?;
    for part in path.components() {
        let Component::Normal(name) = part else {
            continue;
        };
        let name = name.to_str().ok_or_else(unavailable)?;
        root = match root.open_dir(name) {
            Ok(directory) => directory,
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                match root.mkdir_at(name, 0o700) {
                    Ok(()) | Err(FsafeError::AlreadyExists) => {}
                    Err(_) => return Err(unavailable()),
                }
                root.sync_dir(SyncMode::StandardFsync)
                    .map_err(|_| unavailable())?;
                root.open_dir(name).map_err(|_| unavailable())?
            }
            Err(_) => return Err(unavailable()),
        }
    }
    Ok(root)
}

fn blocked(reason: &'static str) -> AdmissionError {
    AdmissionError::Blocked(reason)
}
