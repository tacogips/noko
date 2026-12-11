//! Durable, descriptor-rooted staging custody.
use super::{AppleAdmissionError as Error, MountStagingCustody, VerifiedAppleCli};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FileKind, Root, SyncMode};
use noko_procrun::ProcessRunner;
use std::{
    os::fd::AsFd,
    path::{Component, Path},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// Summary of retained and retired recovery records.
#[derive(Debug, Default)]
pub struct AppleRecoveryReport {
    pub retired: usize,
    pub retained: usize,
}

fn secure_ancestors(path: &Path) -> Result<Root, Error> {
    if !path.is_absolute() {
        return Err(Error::CustodyRoot);
    }
    let mut root = Root::open(Path::new("/"), true, None).map_err(|_| Error::CustodyRoot)?;
    fn check(root: &Root) -> Result<(), Error> {
        let stat = rustix::fs::fstat(root.as_fd()).map_err(|_| Error::CustodyRoot)?;
        let uid = noko_fsafe::current_euid();
        if (stat.st_uid != 0 && stat.st_uid != uid)
            || stat.st_mode & 0o022 != 0
            || !root
                .staging_parent_acl_safe()
                .map_err(|_| Error::CustodyRoot)?
        {
            return Err(Error::CustodyRoot);
        }
        Ok(())
    }
    check(&root)?;
    for part in path.components() {
        match part {
            Component::RootDir => (),
            Component::Normal(name) => {
                root = root
                    .open_dir(name.to_str().ok_or(Error::CustodyRoot)?)
                    .map_err(|_| Error::CustodyRoot)?;
                check(&root)?;
            }
            _ => return Err(Error::CustodyRoot),
        }
    }
    Ok(root)
}
fn private_child(parent: &Root, name: &str) -> Result<Root, Error> {
    match parent.mkdir_at(name, 0o700) {
        Ok(()) | Err(noko_fsafe::FsafeError::AlreadyExists) => (),
        Err(_) => return Err(Error::CustodyRoot),
    }
    let root = parent.open_dir(name).map_err(|_| Error::CustodyRoot)?;
    let stat = root.stat_at("").map_err(|_| Error::CustodyRoot)?.info;
    if stat.uid != noko_fsafe::current_euid()
        || stat.mode & 0o7777 != 0o700
        || root.has_extended_acl().map_err(|_| Error::CustodyRoot)?
    {
        return Err(Error::CustodyRoot);
    }
    parent
        .sync_dir(SyncMode::StandardFsync)
        .map_err(|_| Error::CustodyRoot)?;
    Ok(root)
}
fn private_lock(root: &Root, name: &str) -> Result<LockFile, Error> {
    let (file, info) = root
        .open_lock_file(name, 0o600)
        .map_err(|_| Error::CustodyRoot)?;
    if info.kind != FileKind::Regular
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o7777 != 0o600
        || info.nlink != 1
        || noko_fsafe::has_extended_acl(&file).map_err(|_| Error::CustodyRoot)?
    {
        return Err(Error::CustodyRoot);
    }
    Ok(LockFile::from_file(file))
}
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RecoveryRecord {
    version: u32,
    attempt: String,
    container_name: String,
    cli_sha256: String,
    entries: Vec<RecoveryEntry>,
    state: String,
}
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct RecoveryEntry {
    pub(super) kind: String,
    pub(super) guest: String,
    pub(super) source: String,
    pub(super) dev: u64,
    pub(super) ino: u64,
}

fn valid_attempt(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

async fn remove_container(
    cli: &VerifiedAppleCli,
    runner: &dyn ProcessRunner,
    name: &str,
    cancel: &CancellationToken,
) -> bool {
    for args in [
        vec!["delete".into(), "--force".into(), name.into()],
        vec!["list".into(), "--all".into(), "--quiet".into()],
    ] {
        if cli.rebind().is_err() {
            return false;
        }
        let is_list = args[0] == "list";
        let mut command = cli.command(args);
        command.deadline = Some((std::time::SystemTime::now() + Duration::from_secs(10)).into());
        command.output_limit = Some(1024 * 1024);
        let Ok(result) = runner.run(command, cancel.clone()).await else {
            return false;
        };
        if (is_list && result.exit_code != 0) || result.signaled || result.truncated {
            return false;
        }
        if is_list
            && std::str::from_utf8(&result.stdout)
                .map_or(true, |out| out.lines().any(|line| line.trim() == name))
        {
            return false;
        }
    }
    true
}

impl MountStagingCustody {
    /// Open a private custody root and attempt recovery of inactive records.
    pub async fn open(
        app_root: &Path,
        cli: &VerifiedAppleCli,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<(Self, AppleRecoveryReport), Error> {
        let app = secure_ancestors(app_root)?;
        let sandbox = private_child(&app, "sandbox")?;
        let root = private_child(&sandbox, "apple-custody")?;
        let lock = private_lock(&root, "custody.lock")?;
        lock.lock(LockMode::Shared)
            .map_err(|_| Error::CustodyRoot)?;
        let records = private_child(&root, "records")?;
        let stages = private_child(&root, "stages")?;
        let mut report = AppleRecoveryReport::default();
        for name in records.names_at("").map_err(|_| Error::CustodyRoot)? {
            let Some(attempt) = name.strip_suffix(".json") else {
                continue;
            };
            if !valid_attempt(attempt) {
                report.retained += 1;
                continue;
            }
            let attempt_lock = private_lock(&records, &format!("{attempt}.lock"))?;
            if !attempt_lock
                .try_lock(LockMode::Exclusive)
                .map_err(|_| Error::CustodyRoot)?
            {
                report.retained += 1;
                continue;
            }
            let safe_file = records
                .stat_regular_without_acl(&name)
                .ok()
                .is_some_and(|info| {
                    info.uid == noko_fsafe::current_euid()
                        && info.mode & 0o7777 == 0o600
                        && info.nlink == 1
                        && info.size <= 16 * 1024
                });
            let record = if safe_file {
                records
                    .read_file(&name, 16 * 1024)
                    .ok()
                    .and_then(|bytes| serde_json::from_slice::<RecoveryRecord>(&bytes).ok())
            } else {
                None
            };
            let Some(record) = record else {
                report.retained += 1;
                continue;
            };
            let entries_valid = record.entries.iter().all(|entry| {
                let _ = (entry.dev, entry.ino);
                ["clone", "bind"].contains(&entry.kind.as_str())
                    && Path::new(&entry.guest).is_absolute()
                    && Path::new(&entry.source).is_absolute()
            });
            if record.version != 1
                || record.attempt != attempt
                || record.container_name != format!("noko-{attempt}")
                || record.cli_sha256 != cli.sha256()
                || !entries_valid
                || !["reserved", "staged", "launching"].contains(&record.state.as_str())
            {
                report.retained += 1;
                continue;
            }
            if record.state == "launching"
                && !remove_container(cli, runner, &record.container_name, &cancel).await
            {
                report.retained += 1;
                continue;
            }
            match stages.stat_at(attempt) {
                Ok(_) => {
                    if stages.remove_sealed_tree(attempt).is_err() {
                        report.retained += 1;
                        continue;
                    }
                }
                Err(noko_fsafe::FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound => {}
                Err(_) => {
                    report.retained += 1;
                    continue;
                }
            }
            if stages.sync_dir(SyncMode::StandardFsync).is_err()
                || records.unlink_at(&name).is_err()
            {
                report.retained += 1;
                continue;
            }
            // The record is removed before its lock so another opener can never
            // use a newly-created lock to act on this record concurrently.
            if records.unlink_at(&format!("{attempt}.lock")).is_err()
                || records.sync_dir(SyncMode::StandardFsync).is_err()
            {
                return Err(Error::CustodyRoot);
            }
            report.retired += 1;
        }
        if report.retained > 16 {
            return Err(Error::CustodyBacklog);
        }
        Ok((
            Self {
                _root: root,
                _records: records,
                _stages: stages,
                _lock: lock,
                cli_sha256: cli.sha256(),
            },
            report,
        ))
    }
}

/// An active attempt owns its lock and the pinned staging directory.
#[allow(dead_code)]
pub(super) struct AttemptCustody {
    pub(super) attempt: String,
    root: Root,
    records: Root,
    stages: Root,
    pub(super) stage: Root,
    stage_pin: std::os::fd::OwnedFd,
    lock: std::fs::File,
    record: RecoveryRecord,
}

fn io_error(error: impl std::fmt::Display) -> std::io::Error {
    std::io::Error::other(error.to_string())
}

#[allow(dead_code)]
impl MountStagingCustody {
    pub(super) fn reserve(&self) -> std::io::Result<AttemptCustody> {
        let mut bytes = [0u8; 16];
        getrandom::fill(&mut bytes).map_err(io_error)?;
        let attempt: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
        let lock_name = format!("{attempt}.lock");
        let (lock, info) = self
            ._records
            .open_lock_file(&lock_name, 0o600)
            .map_err(io_error)?;
        if info.uid != noko_fsafe::current_euid()
            || info.mode & 0o7777 != 0o600
            || info.nlink != 1
            || noko_fsafe::has_extended_acl(&lock).map_err(io_error)?
        {
            return Err(std::io::Error::other("invalid attempt lock"));
        }
        rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive)
            .map_err(io_error)?;
        let record_name = format!("{attempt}.json");
        for (root, name) in [
            (&self._records, record_name.as_str()),
            (&self._stages, attempt.as_str()),
        ] {
            match root.stat_at(name) {
                Ok(_) => return Err(std::io::Error::other("attempt collision")),
                Err(noko_fsafe::FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(io_error(error)),
            }
        }
        let record = RecoveryRecord {
            version: 1,
            container_name: format!("noko-{attempt}"),
            attempt: attempt.clone(),
            cli_sha256: self.cli_sha256.clone(),
            entries: Vec::new(),
            state: "reserved".into(),
        };
        let data = serde_json::to_vec(&record).map_err(io_error)?;
        self._records
            .write_atomic(&record_name, &data, 0o600)
            .map_err(io_error)?;
        self._records
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)?;
        self._stages.mkdir_at(&attempt, 0o700).map_err(io_error)?;
        self._stages
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)?;
        let stage = self._stages.open_dir(&attempt).map_err(io_error)?;
        let stage_pin = rustix::io::fcntl_dupfd_cloexec(stage.as_fd(), 0).map_err(io_error)?;
        Ok(AttemptCustody {
            attempt,
            root: self._root.open_dir("").map_err(io_error)?,
            records: self._records.open_dir("").map_err(io_error)?,
            stages: self._stages.open_dir("").map_err(io_error)?,
            stage,
            stage_pin,
            lock,
            record,
        })
    }
}

#[allow(dead_code)]
impl AttemptCustody {
    pub(super) fn mark_launching(&mut self) -> std::io::Result<()> {
        self.record.state = "launching".into();
        let data = serde_json::to_vec(&self.record).map_err(io_error)?;
        if data.len() > 16 * 1024 {
            return Err(std::io::Error::other("attempt record is too large"));
        }
        self.records
            .write_atomic(&format!("{}.json", self.attempt), &data, 0o600)
            .map_err(io_error)?;
        self.records
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)
    }
    pub(super) fn set_state(
        &mut self,
        state: &str,
        entries: Vec<RecoveryEntry>,
    ) -> std::io::Result<()> {
        self.record.state = state.into();
        self.record.entries = entries;
        let data = serde_json::to_vec(&self.record).map_err(io_error)?;
        if data.len() > 16 * 1024 {
            return Err(std::io::Error::other("attempt record is too large"));
        }
        self.records
            .write_atomic(&format!("{}.json", self.attempt), &data, 0o600)
            .map_err(io_error)?;
        self.records
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)
    }

    pub(super) fn validate_quarantine_devices(
        &self,
        mounts: &[super::stage::StagedMount],
    ) -> std::io::Result<()> {
        let quarantine = private_child(&self.root, "quarantine").map_err(io_error)?;
        let device = quarantine.identity().dev;
        for target in mounts.iter().flat_map(|mount| mount.shadow_targets.iter()) {
            if !target.same_device(device)? {
                return Err(std::io::Error::other(
                    "protected mount and quarantine are on different devices",
                ));
            }
        }
        Ok(())
    }

    pub(super) fn quarantine(&self, mounts: &[super::stage::StagedMount]) -> std::io::Result<()> {
        let mut changed: Vec<_> = mounts
            .iter()
            .flat_map(|mount| mount.shadow_targets.iter())
            .filter(|target| !target.unchanged())
            .collect();
        if changed.is_empty() {
            return Ok(());
        }
        let quarantine = private_child(&self.root, "quarantine").map_err(io_error)?;
        // Move deeper paths first; prefer the created-target record over a
        // duplicate pre-existing-target view so the whole created tree moves.
        changed.sort_by_key(|target| {
            (
                std::cmp::Reverse(target.key().1.components().count()),
                std::cmp::Reverse(target.created()),
            )
        });
        let mut seen = std::collections::HashSet::new();
        for (index, target) in changed
            .into_iter()
            .filter(|target| seen.insert(target.key()))
            .enumerate()
        {
            let name = format!("{}-{index}", self.attempt);
            quarantine.mkdir_at(&name, 0o700).map_err(io_error)?;
            let destination = quarantine.open_dir(&name).map_err(io_error)?;
            target.quarantine(&destination)?;
            eprintln!("Apple Container protected path quarantined under custody: {name}");
        }
        quarantine
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)
    }

    pub(super) fn retire(self) -> std::io::Result<()> {
        self.stages
            .remove_sealed_tree(&self.attempt)
            .map_err(io_error)?;
        self.stages
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)?;
        self.records
            .unlink_at(&format!("{}.json", self.attempt))
            .map_err(io_error)?;
        self.records
            .unlink_at(&format!("{}.lock", self.attempt))
            .map_err(io_error)?;
        self.records
            .sync_dir(SyncMode::StandardFsync)
            .map_err(io_error)
    }

    pub(super) fn into_unverified(
        self,
        mut pins: Vec<std::os::fd::OwnedFd>,
    ) -> noko_procrun::ProcessResources {
        pins.push(self.lock.into());
        pins.push(self.stage_pin);
        noko_procrun::ProcessResources::new(pins)
    }
}
