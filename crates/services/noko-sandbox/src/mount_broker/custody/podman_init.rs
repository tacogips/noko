//! Durable Podman initialization and OCI witness gates.
use super::engine::{Marker, read_create_request, read_marker, write_marker};
use super::*;
use crate::mount_broker::{
    engine_authority::{EngineGeneration, FullContainerId},
    podman_authority::PodmanCleanupPaths,
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Witness {
    version: u8,
    pub(super) attempt: String,
    pub(super) engine: String,
    pub(super) container: String,
    pub(super) digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) cleanup_paths: Option<PodmanCleanupPaths>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ColdCleanup {
    pub(super) version: u8,
    pub(super) attempt: String,
    pub(super) engine: String,
    pub(super) container: String,
    pub(super) paths: PodmanCleanupPaths,
}

pub(super) fn read_cold_cleanup(journal: &Journal, name: &str) -> io::Result<ColdCleanup> {
    let attempt = name
        .strip_prefix("cold-")
        .filter(|a| valid_name(a))
        .ok_or_else(denied)?;
    let record: ColdCleanup =
        serde_json::from_slice(&read_record(journal.open_record(name)?)?).map_err(|_| denied())?;
    if record.version != 1
        || record.attempt != attempt
        || record.engine.is_empty()
        || !valid_digest(&record.container)
        || record
            .paths
            .validate_for_container(&record.container)
            .is_err()
    {
        return Err(denied());
    }
    Ok(record)
}

fn valid_digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(super) fn read_witness(journal: &Journal, name: &str) -> io::Result<Witness> {
    let attempt = name
        .strip_prefix("witness-")
        .filter(|a| valid_name(a))
        .ok_or_else(denied)?;
    let witness: Witness =
        serde_json::from_slice(&read_record(journal.open_record(name)?)?).map_err(|_| denied())?;
    if witness.version != 1
        || witness.attempt != attempt
        || !valid_digest(&witness.digest)
        || !valid_digest(&witness.container)
        || witness.engine.is_empty()
        || witness
            .cleanup_paths
            .as_ref()
            .is_some_and(|paths| paths.validate_for_container(&witness.container).is_err())
    {
        return Err(denied());
    }
    Ok(witness)
}

impl EngineIntent {
    fn podman_scope(
        &self,
        journal: &Journal,
        id: &FullContainerId,
        generation: &EngineGeneration,
    ) -> io::Result<Marker> {
        self.grant.authority.verify(journal)?;
        let marker = read_marker(journal, &format!("container-{}", self.attempt()))?;
        let request = read_create_request(journal, &format!("request-{}", self.attempt()))?;
        if generation.as_str() != self.engine
            || marker.engine != self.engine
            || marker.container.as_deref() != Some(id.as_str())
            || request.engine != self.engine
            || request.profile != Some(EngineProfile::PodmanCompat)
        {
            return Err(denied());
        }
        for kind in ["cancel", "remove"] {
            match read_marker(journal, &format!("{kind}-{}", self.attempt())) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                _ => return Err(denied()),
            }
        }
        Ok(marker)
    }

    /// Persist the authenticated created-state cleanup identities before init.
    pub(in crate::mount_broker) fn record_podman_cold_cleanup(
        &self,
        id: &FullContainerId,
        generation: &EngineGeneration,
        acquire: impl FnOnce() -> io::Result<PodmanCleanupPaths>,
    ) -> io::Result<()> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        self.podman_scope(&journal, id, generation)?;
        for kind in ["cold", "init", "witness", "start"] {
            match journal.open_record(format!("{kind}-{}", self.attempt()).as_str()) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                _ => return Err(denied()),
            }
        }
        let paths = acquire()?;
        paths.validate_for_container(id.as_str())?;
        self.grant.authority.verify(&journal)?;
        let record = ColdCleanup {
            version: 1,
            attempt: self.attempt().to_owned(),
            engine: self.engine.clone(),
            container: id.as_str().to_owned(),
            paths,
        };
        journal.publish_record(
            &format!("cold-{}", self.attempt()),
            &serde_json::to_vec(&record).map_err(io::Error::other)?,
        )?;
        self.grant.authority.verify(&journal)
    }

    /// Persist the exact-ID init submission before invoking the authenticated
    /// native API. A failed callback retains the marker and cannot be replayed.
    pub(in crate::mount_broker) fn submit_podman_init<T>(
        &self,
        id: &FullContainerId,
        generation: &EngineGeneration,
        submit: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        let marker = self.podman_scope(&journal, id, generation)?;
        let cold = read_cold_cleanup(&journal, &format!("cold-{}", self.attempt()))?;
        if cold.engine != marker.engine
            || Some(cold.container.as_str()) != marker.container.as_deref()
        {
            return Err(denied());
        }
        match read_marker(&journal, &format!("init-{}", self.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        write_marker(&journal, "init", &marker)?;
        self.grant.authority.verify(&journal)?;
        submit()
    }

    /// The trusted callback must authenticate the exact native inspect, require
    /// initialized and not running, fully verify the OCI spec, and return its
    /// lowercase SHA-256. Its result is bound durably to this attempt and ID.
    pub(in crate::mount_broker) fn verify_podman_init(
        &self,
        id: &FullContainerId,
        generation: &EngineGeneration,
        verify: impl FnOnce() -> io::Result<(String, PodmanCleanupPaths)>,
    ) -> io::Result<()> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        let marker = self.podman_scope(&journal, id, generation)?;
        let init = read_marker(&journal, &format!("init-{}", self.attempt()))?;
        let cold = read_cold_cleanup(&journal, &format!("cold-{}", self.attempt()))?;
        if init.engine != marker.engine
            || init.container != marker.container
            || cold.engine != marker.engine
            || cold.container != id.as_str()
        {
            return Err(denied());
        }
        // Do not invoke verification twice after a receipt has been published.
        match read_witness(&journal, &format!("witness-{}", self.attempt())) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        let (digest, cleanup_paths) = verify()?;
        if !valid_digest(&digest) || cleanup_paths != cold.paths {
            return Err(denied());
        }
        self.grant.authority.verify(&journal)?;
        let witness = Witness {
            version: 1,
            attempt: self.attempt().to_owned(),
            engine: self.engine.clone(),
            container: id.as_str().to_owned(),
            digest,
            cleanup_paths: Some(cleanup_paths),
        };
        journal.publish_record(
            &format!("witness-{}", self.attempt()),
            &serde_json::to_vec(&witness).map_err(io::Error::other)?,
        )?;
        self.grant.authority.verify(&journal)
    }

    /// Re-read the authenticated OCI spec immediately before recording the
    /// one-shot start and sending it. A mismatch keeps the grant charged.
    pub(in crate::mount_broker) fn submit_podman_start<T>(
        &self,
        id: &FullContainerId,
        generation: &EngineGeneration,
        rehash: impl FnOnce() -> io::Result<String>,
        submit: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        let marker = self.podman_scope(&journal, id, generation)?;
        let witness = read_witness(&journal, &format!("witness-{}", self.attempt()))?;
        let cold = read_cold_cleanup(&journal, &format!("cold-{}", self.attempt()))?;
        if witness.engine != marker.engine
            || Some(witness.container.as_str()) != marker.container.as_deref()
            || cold.engine != marker.engine
            || cold.container != id.as_str()
            || witness.cleanup_paths.as_ref() != Some(&cold.paths)
        {
            return Err(denied());
        }
        match read_marker(&journal, &format!("start-{}", self.attempt())) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        if rehash()? != witness.digest {
            return Err(denied());
        }
        self.grant.authority.verify(&journal)?;
        write_marker(&journal, "start", &marker)?;
        self.grant.authority.verify(&journal)?;
        submit()
    }
}

impl Custody {
    /// Fence an exact cold-only attempt, including the pre-init state.
    pub(super) fn fence_cold_podman_removal(
        &mut self,
        attempt: &str,
        generation: &EngineGeneration,
    ) -> io::Result<bool> {
        let journal = &self.journal;
        journal.verify_binding()?;
        journal.validate_records_inner(false)?;
        journal.verify_no_pending(attempt)?;
        let cold = read_cold_cleanup(journal, &format!("cold-{attempt}"))?;
        let container = read_marker(journal, &format!("container-{attempt}"))?;
        let request = read_create_request(journal, &format!("request-{attempt}"))?;
        if cold.engine != generation.as_str()
            || container.engine != cold.engine
            || container.container.as_deref() != Some(cold.container.as_str())
            || request.engine != cold.engine
            || request.profile != Some(EngineProfile::PodmanCompat)
        {
            return Err(denied());
        }
        for kind in ["witness", "start"] {
            match journal.open_record(&format!("{kind}-{attempt}")) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                _ => return Err(denied()),
            }
        }
        let initialized = match read_marker(journal, &format!("init-{attempt}")) {
            Ok(init)
                if init.engine == container.engine && init.container == container.container =>
            {
                true
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            _ => return Err(denied()),
        };
        match read_marker(journal, &format!("remove-{attempt}")) {
            Ok(existing)
                if existing.engine == container.engine
                    && existing.container == container.container => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                write_marker(journal, "remove", &container)?
            }
            _ => return Err(denied()),
        }
        journal.verify_binding()?;
        Ok(initialized)
    }

    /// Fence a possibly initialized exact ID after restart. The caller must
    /// subsequently use Podman-specific removal and complete absence proof.
    pub(in crate::mount_broker) fn fence_interrupted_podman_init(
        &mut self,
        attempt: &str,
        generation: &EngineGeneration,
    ) -> io::Result<()> {
        let journal = &self.journal;
        journal.verify_binding()?;
        journal.validate_records_inner(false)?;
        journal.verify_no_pending(attempt)?;
        let init = read_marker(journal, &format!("init-{attempt}"))?;
        let container = read_marker(journal, &format!("container-{attempt}"))?;
        let request = read_create_request(journal, &format!("request-{attempt}"))?;
        if init.engine != generation.as_str()
            || init.engine != container.engine
            || init.container != container.container
            || request.engine != init.engine
            || request.profile != Some(EngineProfile::PodmanCompat)
        {
            return Err(denied());
        }
        match read_marker(journal, &format!("remove-{attempt}")) {
            Ok(existing)
                if existing.engine == init.engine && existing.container == init.container => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                write_marker(journal, "remove", &init)?
            }
            _ => return Err(denied()),
        }
        journal.verify_binding()
    }
}
