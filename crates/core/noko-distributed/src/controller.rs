//! Cross-process file-backed job controller.
use crate::{
    artifact::materialize_authorized,
    fence::{self, CompletionDecision, FenceError, StopDecision},
    model::{Job, JobEvent, JobOutcome, JobRequest, JobResult, JobStatus, Lease, LeaseCredentials},
    store::{MAX_LEASED_JOBS, SnapshotStore, StoreLock, archive_eligible, validate_capacity},
};
use chrono::Duration;
use noko_clock::Clock;
use noko_flock::LockRegistry;
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

fn canonical_event(event: &JobEvent) -> Result<Vec<u8>, serde_json::Error> {
    let mut canonical = event.clone();
    canonical.payload.sort_all_objects();
    serde_json::to_vec(&canonical)
}

#[derive(Debug, thiserror::Error)]
pub enum ControllerError {
    #[error("stale worker")]
    StaleWorker,
    #[error("stale lease")]
    StaleLease,
    #[error("conflicting result")]
    ConflictingResult,
    #[error("conflicting job or event")]
    ConflictingJob,
    #[error("invalid job")]
    InvalidJob,
    #[error("store capacity exceeded")]
    StoreCapacityExceeded,
    #[error("job not found")]
    NotFound,
    #[error("store error: {0}")]
    Store(String),
}
fn snapshot_load_error(error: Box<dyn std::error::Error + Send + Sync>) -> ControllerError {
    if matches!(
        error.downcast_ref::<noko_fsafe::FsafeError>(),
        Some(noko_fsafe::FsafeError::TooLarge)
    ) {
        ControllerError::StoreCapacityExceeded
    } else {
        ControllerError::Store(error.to_string())
    }
}
impl From<FenceError> for ControllerError {
    fn from(e: FenceError) -> Self {
        match e {
            FenceError::StaleWorker => Self::StaleWorker,
            FenceError::StaleLease => Self::StaleLease,
            FenceError::ConflictingResult => Self::ConflictingResult,
            FenceError::InvalidJob => Self::InvalidJob,
        }
    }
}
#[derive(Clone, Serialize, Deserialize)]
struct Registration {
    incarnation: String,
    capacity: u32,
    #[serde(default)]
    groups: Vec<String>,
}
#[derive(Clone, Serialize, Deserialize)]
struct State {
    version: u32,
    workers: BTreeMap<String, Registration>,
    jobs: BTreeMap<String, Job>,
    #[serde(default)]
    archives: BTreeMap<String, String>,
    #[serde(default)]
    terminal_order: Vec<String>,
    #[serde(default)]
    event_digests: BTreeMap<String, BTreeMap<u64, String>>,
}
impl Default for State {
    fn default() -> Self {
        Self {
            version: 1,
            workers: BTreeMap::new(),
            jobs: BTreeMap::new(),
            archives: BTreeMap::new(),
            terminal_order: Vec::new(),
            event_digests: BTreeMap::new(),
        }
    }
}

pub struct FileJobController {
    path: PathBuf,
    lock: StoreLock,
    clock: Arc<dyn Clock>,
}
impl FileJobController {
    pub fn open(path: impl AsRef<Path>, clock: Arc<dyn Clock>, registry: LockRegistry) -> Self {
        let path = path.as_ref().to_owned();
        Self {
            lock: StoreLock::new(&path, registry),
            path,
            clock,
        }
    }
    async fn transaction<T>(
        &self,
        f: impl FnOnce(&mut State) -> Result<T, ControllerError>,
    ) -> Result<T, ControllerError> {
        self.transaction_with(f, |_| Ok(())).await
    }
    async fn transaction_with<T>(
        &self,
        f: impl FnOnce(&mut State) -> Result<T, ControllerError>,
        before_save: impl FnOnce(&T) -> Result<(), ControllerError>,
    ) -> Result<T, ControllerError> {
        let _guard = self
            .lock
            .acquire(None, CancellationToken::new())
            .await
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        let store =
            SnapshotStore::open(&self.path).map_err(|e| ControllerError::Store(e.to_string()))?;
        let mut state: State = if self.path.exists() {
            store.load().map_err(snapshot_load_error)?
        } else {
            State::default()
        };
        if state.version != 1 {
            return Err(ControllerError::InvalidJob);
        }
        self.load_archives(&mut state)?;
        let before: std::collections::BTreeSet<String> = state
            .jobs
            .values()
            .filter(|j| j.status.is_terminal())
            .map(|j| j.id.clone())
            .collect();
        let mut before_operation = state.clone();
        let result = match f(&mut state) {
            Ok(result) => result,
            Err(ControllerError::StaleLease) => {
                let mut changed = false;
                for job in before_operation.jobs.values_mut() {
                    let previous = job.status;
                    fence::expire(job, self.clock.now());
                    if job.status != previous {
                        changed = true;
                        if !before_operation.terminal_order.contains(&job.id) {
                            before_operation.terminal_order.push(job.id.clone());
                        }
                    }
                }
                if changed {
                    self.archive(&mut before_operation)?;
                    store
                        .save(&before_operation)
                        .map_err(|e| ControllerError::Store(e.to_string()))?;
                }
                return Err(ControllerError::StaleLease);
            }
            Err(error) => return Err(error),
        };
        let newly_ordered: Vec<String> = {
            let ordered: std::collections::HashSet<&str> =
                state.terminal_order.iter().map(String::as_str).collect();
            state
                .jobs
                .values()
                .filter(|j| j.status.is_terminal())
                .filter(|job| !before.contains(&job.id) || !ordered.contains(job.id.as_str()))
                .map(|job| job.id.clone())
                .collect()
        };
        state.terminal_order.extend(newly_ordered);
        let jobs: Vec<Job> = state.jobs.values().cloned().collect();
        validate_capacity(&jobs, state.workers.len())
            .map_err(|_| ControllerError::StoreCapacityExceeded)?;
        self.archive(&mut state)?;
        let encoded =
            SnapshotStore::encode(&state).map_err(|e| ControllerError::Store(e.to_string()))?;
        if encoded.len() > crate::store::MAX_SNAPSHOT_BYTES {
            return Err(ControllerError::StoreCapacityExceeded);
        }
        before_save(&result)?;
        store
            .save_encoded(&encoded)
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        Ok(result)
    }
    /// Prove cancellation while excluding concurrent changes to the controller snapshot.
    pub async fn proves_cancellation_stopped(
        &self,
        session: &noko_session::model::SessionId,
        remote_steps: &crate::stop_proof::RemoteSteps,
        tree: &dyn crate::stop_proof::SessionTreeReader,
    ) -> Result<bool, ControllerError> {
        let _guard = self
            .lock
            .acquire(None, CancellationToken::new())
            .await
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        let store =
            SnapshotStore::open(&self.path).map_err(|e| ControllerError::Store(e.to_string()))?;
        let mut state: State = if self.path.exists() {
            store.load().map_err(snapshot_load_error)?
        } else {
            State::default()
        };
        if state.version != 1 {
            return Err(ControllerError::InvalidJob);
        }
        self.load_archives(&mut state)?;
        let mut jobs: Vec<Job> = state.jobs.values().cloned().collect();
        let proved = crate::stop_proof::proves_cancellation_stopped(
            session,
            self.clock.now(),
            remote_steps,
            tree,
            &mut jobs,
        )
        .await
        .map_err(|e| ControllerError::Store(e.to_string()))?;
        state.jobs = jobs.into_iter().map(|job| (job.id.clone(), job)).collect();
        for job in state.jobs.values().filter(|j| j.status.is_terminal()) {
            if !state.terminal_order.contains(&job.id) {
                state.terminal_order.push(job.id.clone());
            }
        }
        self.archive(&mut state)?;
        store
            .save(&state)
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        Ok(proved)
    }
    fn history_path(&self) -> PathBuf {
        let mut path = self.path.as_os_str().to_owned();
        path.push(".history");
        path.into()
    }
    fn load_archives(&self, state: &mut State) -> Result<(), ControllerError> {
        if state.archives.is_empty() {
            return Ok(());
        }
        let root = noko_fsafe::Root::open(&self.history_path(), true, None)
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        let mut total = 0usize;
        for (id, digest) in &state.archives {
            let bytes = root
                .read_file(digest, 5 * 1024 * 1024)
                .map_err(|e| ControllerError::Store(e.to_string()))?;
            total = total
                .checked_add(bytes.len())
                .ok_or(ControllerError::StoreCapacityExceeded)?;
            if total > 1024 * 1024 * 1024 || sha256(&bytes) != *digest {
                return Err(ControllerError::StoreCapacityExceeded);
            }
            let job: Job = serde_json::from_slice(&bytes)
                .map_err(|e| ControllerError::Store(e.to_string()))?;
            if job.id != *id || !job.archived || state.jobs.insert(id.clone(), job).is_some() {
                return Err(ControllerError::InvalidJob);
            }
        }
        Ok(())
    }
    fn archive(&self, state: &mut State) -> Result<(), ControllerError> {
        let eligible: Vec<String> = state
            .terminal_order
            .iter()
            .filter(|id| {
                state
                    .jobs
                    .get(*id)
                    .is_some_and(|job| job.status.is_terminal() && archive_eligible(job))
            })
            .cloned()
            .collect();
        let keep_from = eligible.len().saturating_sub(16);
        let mut to_archive: std::collections::BTreeSet<String> =
            eligible[..keep_from].iter().cloned().collect();
        to_archive.extend(state.archives.keys().cloned());
        let history = self.history_path();
        match std::fs::symlink_metadata(&history) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && to_archive.is_empty() => {
                return Ok(());
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                noko_fsafe::ensure_private_dir(&history, &noko_fsafe::PrivateDirOptions::default())
                    .map_err(|e| ControllerError::Store(e.to_string()))?;
            }
            Err(e) => return Err(ControllerError::Store(e.to_string())),
            Ok(_) => {}
        }
        let root = noko_fsafe::Root::open(&history, true, None)
            .map_err(|e| ControllerError::Store(e.to_string()))?;
        let mut existing = BTreeMap::new();
        let mut total = 0u64;
        for entry in root
            .inventory()
            .map_err(|e| ControllerError::Store(e.to_string()))?
        {
            if entry.info.kind != noko_fsafe::FileKind::Regular {
                return Err(ControllerError::InvalidJob);
            }
            total = total
                .checked_add(entry.info.size)
                .ok_or(ControllerError::StoreCapacityExceeded)?;
            if total > 1024 * 1024 * 1024 {
                return Err(ControllerError::StoreCapacityExceeded);
            }
            existing.insert(entry.path, entry.info.size);
        }
        let mut pending = BTreeMap::<String, Vec<u8>>::new();
        let mut archived = Vec::new();
        for id in to_archive {
            let mut job = state
                .jobs
                .get(&id)
                .cloned()
                .ok_or(ControllerError::InvalidJob)?;
            job.archived = true;
            let mut value =
                serde_json::to_value(&job).map_err(|e| ControllerError::Store(e.to_string()))?;
            value.sort_all_objects();
            let bytes =
                serde_json::to_vec(&value).map_err(|e| ControllerError::Store(e.to_string()))?;
            let digest = sha256(&bytes);
            if let Some(size) = existing.get(&digest) {
                if *size != bytes.len() as u64
                    || root
                        .read_file(&digest, bytes.len() as u64)
                        .map_err(|e| ControllerError::Store(e.to_string()))?
                        != bytes
                {
                    return Err(ControllerError::InvalidJob);
                }
            } else if !pending.contains_key(&digest) {
                total = total
                    .checked_add(bytes.len() as u64)
                    .ok_or(ControllerError::StoreCapacityExceeded)?;
                if total > 1024 * 1024 * 1024 {
                    return Err(ControllerError::StoreCapacityExceeded);
                }
                pending.insert(digest.clone(), bytes);
            }
            archived.push((id, digest));
        }
        for (digest, bytes) in pending {
            root.write_atomic(&digest, &bytes, 0o600)
                .map_err(|e| ControllerError::Store(e.to_string()))?;
        }
        for (id, digest) in archived {
            state.jobs.remove(&id);
            state.archives.insert(id, digest);
        }
        Ok(())
    }
    pub async fn register(
        &self,
        worker_id: &str,
        capacity: u32,
    ) -> Result<String, ControllerError> {
        self.register_with_groups(worker_id, capacity, Vec::new())
            .await
    }
    /// Register worker-owned group memberships used by placement selection.
    pub async fn register_with_groups(
        &self,
        worker_id: &str,
        capacity: u32,
        groups: Vec<String>,
    ) -> Result<String, ControllerError> {
        if worker_id.is_empty()
            || !(1..=1024).contains(&capacity)
            || groups.iter().any(|group| {
                group.is_empty()
                    || group.len() > 256
                    || group.trim() != group
                    || group.chars().any(char::is_control)
            })
        {
            return Err(ControllerError::InvalidJob);
        }
        self.transaction(|s| {
            let incarnation = Uuid::new_v4().to_string();
            for job in s.jobs.values_mut() {
                if job.status == JobStatus::Leased
                    && job.lease.as_ref().is_some_and(|l| l.worker_id == worker_id)
                {
                    job.status = JobStatus::Lost;
                }
            }
            s.workers.insert(
                worker_id.into(),
                Registration {
                    incarnation: incarnation.clone(),
                    capacity,
                    groups,
                },
            );
            Ok(incarnation)
        })
        .await
    }
    pub async fn enqueue(&self, id: &str, request: JobRequest) -> Result<Job, ControllerError> {
        if id.is_empty()
            || serde_json::to_vec(&request)
                .map_err(|_| ControllerError::InvalidJob)?
                .len()
                > 1024 * 1024
        {
            return Err(ControllerError::InvalidJob);
        }
        self.transaction(|s| {
            if s.jobs.contains_key(id) {
                return Err(ControllerError::ConflictingJob);
            }
            let job = Job {
                id: id.into(),
                status: JobStatus::Queued,
                request,
                lease: None,
                result: None,
                stopped_at: None,
                events: vec![],
                event_count: 0,
                archived: false,
            };
            s.jobs.insert(id.into(), job.clone());
            Ok(job)
        })
        .await
    }
    pub async fn claim(
        &self,
        worker_id: &str,
        incarnation: &str,
        lease_duration: Duration,
    ) -> Result<Option<Job>, ControllerError> {
        Ok(self
            .claim_projected(worker_id, incarnation, lease_duration, |_| Some(()))
            .await?
            .map(|(job, ())| job))
    }

    /// Select and project a deliverable job while holding the controller transaction.
    /// Returning None skips a job without leasing it.
    pub async fn claim_projected<T>(
        &self,
        worker_id: &str,
        incarnation: &str,
        lease_duration: Duration,
        mut project: impl FnMut(&Job) -> Option<T>,
    ) -> Result<Option<(Job, T)>, ControllerError> {
        if lease_duration <= Duration::zero() {
            return Err(ControllerError::InvalidJob);
        }
        self.transaction(|s| {
            let now = self.clock.now();
            let reg = s
                .workers
                .get(worker_id)
                .filter(|r| r.incarnation == incarnation)
                .ok_or(ControllerError::StaleWorker)?
                .clone();
            for job in s.jobs.values_mut() {
                fence::expire(job, now);
            }
            let leased: Vec<&Job> = s
                .jobs
                .values()
                .filter(|j| j.status == JobStatus::Leased)
                .collect();
            let held_by_worker = leased
                .iter()
                .filter(|j| j.lease.as_ref().is_some_and(|l| l.worker_id == worker_id))
                .count();
            // A full store is back-pressure, not an error: leasing one more would
            // fail `validate_capacity` and stop an otherwise healthy worker.
            if leased.len() >= MAX_LEASED_JOBS || held_by_worker >= reg.capacity as usize {
                return Ok(None);
            }
            let mut invalid_expiry = false;
            let Some((job, candidate, projection)) = s.jobs.values_mut().find_map(|j| {
                let eligible = j.status == JobStatus::Queued
                    && match &j.request {
                        JobRequest::Typed(node) => {
                            node.placement.target.matches(worker_id, &reg.groups)
                        }
                        JobRequest::Raw(_) => true,
                    };
                if !eligible {
                    return None;
                }
                let Some(expires_at) = now.checked_add_signed(lease_duration) else {
                    invalid_expiry = true;
                    return None;
                };
                let mut candidate = j.clone();
                candidate.status = JobStatus::Leased;
                candidate.lease = Some(Lease {
                    worker_id: worker_id.into(),
                    incarnation: incarnation.into(),
                    token: Uuid::new_v4().to_string(),
                    expires_at,
                });
                project(&candidate).map(|projection| (j, candidate, projection))
            }) else {
                return if invalid_expiry {
                    Err(ControllerError::InvalidJob)
                } else {
                    Ok(None)
                };
            };
            *job = candidate.clone();
            Ok(Some((candidate, projection)))
        })
        .await
    }
    pub async fn renew(
        &self,
        id: &str,
        c: &LeaseCredentials,
        duration: Duration,
    ) -> Result<(), ControllerError> {
        if duration <= Duration::zero() {
            return Err(ControllerError::InvalidJob);
        }
        self.transaction(|s| {
            let now = self.clock.now();
            let job = active(s, id, c, now)?;
            job.lease
                .as_mut()
                .ok_or(ControllerError::StaleLease)?
                .expires_at = now
                .checked_add_signed(duration)
                .ok_or(ControllerError::InvalidJob)?;
            Ok(())
        })
        .await
    }
    pub async fn append_events(
        &self,
        id: &str,
        c: &LeaseCredentials,
        events: &[JobEvent],
    ) -> Result<(), ControllerError> {
        if events.len() > 16
            || events
                .iter()
                .any(|e| serde_json::to_vec(e).map_or(true, |v| v.len() > 16 * 1024))
        {
            return Err(ControllerError::InvalidJob);
        }
        self.transaction(|s| {
            let now = self.clock.now();
            let mut digests = s.event_digests.get(id).cloned().unwrap_or_default();
            let job = active(s, id, c, now)?;
            for event in events {
                let bytes = canonical_event(event).map_err(|_| ControllerError::InvalidJob)?;
                let digest = sha256(&bytes);
                if event.seq < job.event_count {
                    if digests.get(&event.seq) != Some(&digest)
                        && !job.events.iter().any(|old| old == event)
                    {
                        return Err(ControllerError::ConflictingJob);
                    }
                } else if event.seq == job.event_count {
                    job.events.push(event.clone());
                    job.event_count += 1;
                    digests.insert(event.seq, digest);
                } else {
                    return Err(ControllerError::ConflictingJob);
                }
            }
            if job.events.len() > 128 {
                job.events.drain(..job.events.len() - 128);
            }
            s.event_digests.insert(id.to_owned(), digests);
            Ok(())
        })
        .await
    }
    pub async fn complete(
        &self,
        id: &str,
        c: &LeaseCredentials,
        result: JobResult,
    ) -> Result<(), ControllerError> {
        let mut artifact_path = self.path.as_os_str().to_owned();
        artifact_path.push(".artifacts");
        self.transaction_with(
            |s| {
                let now = self.clock.now();
                let current = current(s, c)?.to_owned();
                let job = s.jobs.get_mut(id).ok_or(ControllerError::NotFound)?;
                match fence::decide_complete(job, c, &current, now, &result)? {
                    CompletionDecision::IdempotentReplay => Ok(Vec::new()),
                    CompletionDecision::CommitNew(artifacts) => {
                        job.status = match result.outcome {
                            JobOutcome::Succeeded => JobStatus::Succeeded,
                            JobOutcome::Failed => JobStatus::Failed,
                        };
                        job.result = Some(result);
                        Ok(artifacts)
                    }
                }
            },
            |artifacts| {
                materialize_authorized(Path::new(&artifact_path), artifacts)
                    .map_err(|e| ControllerError::Store(e.to_string()))
            },
        )
        .await
        .map(|_| ())
    }
    pub async fn cancel(&self, id: &str) -> Result<(), ControllerError> {
        self.transaction(|s| {
            fence::cancel(s.jobs.get_mut(id).ok_or(ControllerError::NotFound)?);
            Ok(())
        })
        .await
    }
    pub async fn acknowledge_stopped(
        &self,
        id: &str,
        c: &LeaseCredentials,
    ) -> Result<(), ControllerError> {
        self.transaction(|s| {
            let now = self.clock.now();
            let current = current(s, c)?.to_owned();
            let job = s.jobs.get_mut(id).ok_or(ControllerError::NotFound)?;
            if fence::decide_acknowledge_stopped(job, c, &current)? == StopDecision::Record {
                job.stopped_at = Some(now)
            }
            Ok(())
        })
        .await
    }
    /// Return one job by id after the same expiry pass `list_jobs` applies.
    pub async fn get_job(&self, id: &str) -> Result<Option<Job>, ControllerError> {
        self.transaction(|s| {
            let now = self.clock.now();
            for job in s.jobs.values_mut() {
                fence::expire(job, now)
            }
            Ok(s.jobs.get(id).cloned())
        })
        .await
    }
    pub async fn list_jobs(&self) -> Result<Vec<Job>, ControllerError> {
        self.transaction(|s| {
            let now = self.clock.now();
            for job in s.jobs.values_mut() {
                fence::expire(job, now)
            }
            Ok(s.jobs.values().cloned().collect())
        })
        .await
    }
}
fn current<'a>(s: &'a State, c: &LeaseCredentials) -> Result<&'a str, ControllerError> {
    s.workers
        .get(&c.worker_id)
        .filter(|r| r.incarnation == c.incarnation)
        .map(|r| r.incarnation.as_str())
        .ok_or(ControllerError::StaleWorker)
}
fn active<'a>(
    s: &'a mut State,
    id: &str,
    c: &LeaseCredentials,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<&'a mut Job, ControllerError> {
    current(s, c)?;
    let job = s.jobs.get_mut(id).ok_or(ControllerError::NotFound)?;
    fence::expire(job, now);
    if job.status != JobStatus::Leased
        || !job.lease.as_ref().is_some_and(|l| {
            l.worker_id == c.worker_id && l.incarnation == c.incarnation && l.token == c.token
        })
    {
        return Err(ControllerError::StaleLease);
    }
    Ok(job)
}

fn sha256(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn event_preserves_struct_order_and_sorts_payload() {
        let event = JobEvent {
            seq: 1,
            kind: "k".into(),
            payload: serde_json::from_str(r#"{"z":1,"a":2}"#).unwrap(),
            timestamp: chrono::DateTime::parse_from_rfc3339("2020-01-01T00:00:00Z")
                .unwrap()
                .into(),
        };
        assert_eq!(
            canonical_event(&event).unwrap(),
            br#"{"seq":1,"kind":"k","payload":{"a":2,"z":1},"timestamp":"2020-01-01T00:00:00Z"}"#
        );
    }
}
