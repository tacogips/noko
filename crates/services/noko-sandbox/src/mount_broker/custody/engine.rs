//! Durable, fail-closed engine submission markers. These do not authorize a
//! launch or prove engine identity, request fencing, removal, or retirement.
use super::*;
use crate::mount_broker::engine_authority::{EngineGeneration, FullContainerId};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Marker {
    pub(super) version: u8,
    pub(super) attempt: String,
    pub(super) engine: String,
    pub(super) container: Option<String>,
}

/// Durable request bytes are bound to the authenticated journal attempt and engine.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CreateRequest {
    pub(super) version: u8,
    pub(super) attempt: String,
    pub(super) engine: String,
    #[serde(default, skip_serializing_if = "serde_json::Value::is_null")]
    pub(super) body: serde_json::Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) profile: Option<EngineProfile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) nonce: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) spec: Option<CreateSpec>,
}

pub(super) fn read_create_request(journal: &Journal, name: &str) -> io::Result<CreateRequest> {
    let attempt = name.strip_prefix("request-").ok_or_else(denied)?;
    if !valid_name(attempt) {
        return Err(denied());
    }
    let record: CreateRequest =
        serde_json::from_slice(&read_record(journal.open_record(name)?)?).map_err(|_| denied())?;
    let valid_payload = match record.version {
        1 => {
            record.body.is_object()
                && record.profile.is_none()
                && record.name.is_none()
                && record.nonce.is_none()
                && record.spec.is_none()
        }
        2 => {
            record.body.is_null()
                && record.profile.is_some()
                && record.spec.is_some()
                && record.nonce.as_ref().is_some_and(|n| {
                    n.len() == 32
                        && n.bytes()
                            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                })
                && record.name.as_deref()
                    == record
                        .nonce
                        .as_ref()
                        .map(|n| format!("noko-d22-{n}"))
                        .as_deref()
        }
        _ => false,
    };
    if !valid_payload || record.attempt != attempt || !valid_engine(&record.engine) {
        return Err(denied());
    }
    Ok(record)
}

fn valid_engine(engine: &str) -> bool {
    !engine.is_empty()
        && engine.len() <= 128
        && engine
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
}
fn valid_container(id: &str) -> bool {
    id.len() == 64
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(super) fn read_marker(journal: &Journal, name: &str) -> io::Result<Marker> {
    let (kind, attempt) = name.split_once('-').ok_or_else(denied)?;
    if !matches!(
        kind,
        "intent"
            | "container"
            | "init"
            | "start"
            | "cancel"
            | "create"
            | "remove"
            | "absent"
            | "released"
    ) || !valid_name(attempt)
    {
        return Err(denied());
    }
    let marker: Marker =
        serde_json::from_slice(&read_record(journal.open_record(name)?)?).map_err(|_| denied())?;
    if marker.version != 1
        || marker.attempt != attempt
        || !valid_engine(&marker.engine)
        || match (kind, &marker.container) {
            ("intent" | "cancel" | "create", None) => false,
            ("container" | "init" | "start" | "remove" | "absent" | "released", Some(id)) => {
                !valid_container(id)
            }
            _ => true,
        }
    {
        return Err(denied());
    }
    Ok(marker)
}

pub(super) fn write_marker(journal: &Journal, kind: &str, marker: &Marker) -> io::Result<()> {
    let name = format!("{kind}-{}", marker.attempt);
    let bytes = serde_json::to_vec(marker).map_err(io::Error::other)?;
    journal.publish_record(&name, &bytes)?;
    Ok(())
}

/// Owns a staged grant after durable intent. The caller must retain the journal
/// and must not interpret this marker as authority to execute a container.
pub struct EngineIntent {
    pub(super) grant: Grant,
    pub(super) engine: String,
    pub(super) gate: std::sync::Mutex<()>,
}

impl Grant {
    /// Persist or verify the exact durable intent before transferring the grant.
    pub(in crate::mount_broker) fn prepare_engine_intent(
        &self,
        engine: &EngineGeneration,
    ) -> io::Result<()> {
        let engine = engine.as_str();
        if !valid_engine(engine) {
            return Err(denied());
        }
        let journal = self.authority.live_journal()?;
        self.authority.verify(&journal)?;
        let name = format!("intent-{}", self.attempt());
        match read_marker(&journal, &name) {
            Ok(existing) if existing.engine == engine => {}
            Ok(_) => return Err(denied()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                let marker = Marker {
                    version: 1,
                    attempt: self.attempt().to_owned(),
                    engine: engine.to_owned(),
                    container: None,
                };
                write_marker(&journal, "intent", &marker)?;
            }
            Err(error) => return Err(error),
        }
        self.authority.verify(&journal)
    }

    pub(in crate::mount_broker) fn into_engine_intent(
        self,
        engine: &EngineGeneration,
    ) -> EngineIntent {
        EngineIntent {
            grant: self,
            engine: engine.as_str().to_owned(),
            gate: std::sync::Mutex::new(()),
        }
    }

    #[cfg(test)]
    pub(in crate::mount_broker) fn record_typed_engine_intent(
        self,
        engine: &EngineGeneration,
    ) -> io::Result<EngineIntent> {
        self.prepare_engine_intent(engine)?;
        Ok(self.into_engine_intent(engine))
    }
}

impl EngineIntent {
    pub(in crate::mount_broker) fn attempt(&self) -> &str {
        self.grant.attempt()
    }
    /// Persist a full immutable container ID. This is not proof of settlement.
    pub(in crate::mount_broker) fn record_container_id(&self, id: &str) -> io::Result<()> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        if !valid_container(id) {
            return Err(denied());
        }
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let stored = read_marker(&journal, &format!("intent-{}", self.grant.attempt()))?;
        let create = read_marker(&journal, &format!("create-{}", self.grant.attempt()))?;
        if stored.engine != self.engine || create.engine != self.engine {
            return Err(denied());
        }
        match read_marker(&journal, &format!("cancel-{}", self.grant.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        let marker = Marker {
            version: 1,
            attempt: self.grant.attempt().to_owned(),
            engine: self.engine.clone(),
            container: Some(id.to_owned()),
        };
        write_marker(&journal, "container", &marker)?;
        self.grant.authority.verify(&journal)
    }
}

impl EngineIntent {
    /// Check the ordered descriptor bindings and persist a one-shot create
    /// submission before exposing stage paths to the synchronous callback.
    /// The grant stays owned here; a callback error leaves the attempt charged.
    /// This does not authenticate the callback or prove engine settlement.
    pub(in crate::mount_broker) fn submit_create<T>(
        &self,
        bindings: &[StageBinding<'_>],
        submit: impl FnOnce(&[&Path]) -> io::Result<T>,
    ) -> io::Result<T> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let stored = read_marker(&journal, &format!("intent-{}", self.grant.attempt()))?;
        if stored.engine != self.engine {
            return Err(denied());
        }
        match read_marker(&journal, &format!("cancel-{}", self.grant.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        match read_marker(&journal, &format!("remove-{}", self.grant.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        self.grant.stage_paths_for(bindings)?;
        write_marker(
            &journal,
            "create",
            &Marker {
                version: 1,
                attempt: self.grant.attempt().to_owned(),
                engine: self.engine.clone(),
                container: None,
            },
        )?;
        let paths = self.grant.stage_paths_for(bindings)?;
        submit(&paths)
    }

    /// Persist the complete create request before submitting it to the engine.
    /// The journal authenticates the attempt and engine association; this record
    /// alone does not prove that any discovered container matches the request.
    #[cfg(test)]
    pub(in crate::mount_broker) fn record_create_request(&self, body: &[u8]) -> io::Result<()> {
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let marker = read_marker(&journal, &format!("create-{}", self.grant.attempt()))?;
        if marker.engine != self.engine {
            return Err(denied());
        }
        let body = serde_json::from_slice(body).map_err(|_| denied())?;
        let record = CreateRequest {
            version: 1,
            attempt: self.grant.attempt().to_owned(),
            engine: self.engine.clone(),
            body,
            profile: None,
            name: None,
            nonce: None,
            spec: None,
        };
        let bytes = serde_json::to_vec(&record).map_err(io::Error::other)?;
        if bytes.len() > 16_384 || !record.body.is_object() {
            return Err(denied());
        }
        journal.publish_record(&format!("request-{}", self.grant.attempt()), &bytes)?;
        self.grant.authority.verify(&journal)
    }

    pub(in crate::mount_broker) fn record_typed_create_request(
        &self,
        spec: CreateSpec,
        profile: EngineProfile,
    ) -> io::Result<(String, String)> {
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let marker = read_marker(&journal, &format!("create-{}", self.grant.attempt()))?;
        if marker.engine != self.engine {
            return Err(denied());
        }
        let mut random = [0u8; 16];
        let mut offset = 0;
        while offset < random.len() {
            let n = rustix::rand::getrandom(
                &mut random[offset..],
                rustix::rand::GetRandomFlags::empty(),
            )?;
            if n == 0 {
                return Err(denied());
            }
            offset += n;
        }
        let nonce: String = random.iter().map(|b| format!("{b:02x}")).collect();
        let name = format!("noko-d22-{nonce}");
        let record = CreateRequest {
            version: 2,
            attempt: self.grant.attempt().to_owned(),
            engine: self.engine.clone(),
            body: serde_json::Value::Null,
            profile: Some(profile),
            name: Some(name.clone()),
            nonce: Some(nonce.clone()),
            spec: Some(spec),
        };
        let bytes = serde_json::to_vec(&record).map_err(io::Error::other)?;
        if bytes.len() > 16_384 {
            return Err(denied());
        }
        journal.publish_record(&format!("request-{}", self.grant.attempt()), &bytes)?;
        self.grant.authority.verify(&journal)?;
        Ok((name, nonce))
    }

    /// Durably close the local start gate. This is not proof that a previously
    /// submitted engine request has completed or that the grant can be retired.
    pub(in crate::mount_broker) fn cancel(&self) -> io::Result<()> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let stored = read_marker(&journal, &format!("intent-{}", self.grant.attempt()))?;
        if stored.engine != self.engine {
            return Err(denied());
        }
        let name = format!("cancel-{}", self.grant.attempt());
        match read_marker(&journal, &name) {
            Ok(marker) if marker.engine == self.engine => return Ok(()),
            Ok(_) => return Err(denied()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        write_marker(
            &journal,
            "cancel",
            &Marker {
                version: 1,
                attempt: self.grant.attempt().to_owned(),
                engine: self.engine.clone(),
                container: None,
            },
        )?;
        self.grant.authority.verify(&journal)
    }

    /// Record a single start submission before invoking the synchronous submitter.
    /// The caller must separately authenticate the engine and verify the inspected
    /// container; neither the marker nor a successful callback proves settlement.
    /// A failed or lost reply never permits a second submission.
    pub(in crate::mount_broker) fn submit_start<T>(
        &self,
        id: &FullContainerId,
        submit: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        match read_create_request(&journal, &format!("request-{}", self.grant.attempt())) {
            Ok(request) if request.profile == Some(EngineProfile::PodmanCompat) => {
                return Err(denied());
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let stored = read_marker(&journal, &format!("container-{}", self.grant.attempt()))?;
        if stored.engine != self.engine || stored.container.as_deref() != Some(id.as_str()) {
            return Err(denied());
        }
        match read_marker(&journal, &format!("cancel-{}", self.grant.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        match read_marker(&journal, &format!("remove-{}", self.grant.attempt())) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err(denied()),
        }
        write_marker(
            &journal,
            "start",
            &Marker {
                version: 1,
                attempt: self.grant.attempt().to_owned(),
                engine: self.engine.clone(),
                container: Some(id.as_str().to_owned()),
            },
        )?;
        self.grant.authority.verify(&journal)?;
        submit()
    }
    /// Fence removal and persist absence only after the authenticated callback
    /// acknowledges the exact mutation and observes the exact ID absent.
    pub(in crate::mount_broker) fn settle_absence(
        &self,
        id: &FullContainerId,
        generation: &EngineGeneration,
        remove_and_inspect: impl FnOnce() -> io::Result<()>,
    ) -> io::Result<()> {
        let _gate = self.gate.lock().map_err(|_| denied())?;
        let journal = self.grant.authority.live_journal()?;
        self.grant.authority.verify(&journal)?;
        let stored = read_marker(&journal, &format!("container-{}", self.grant.attempt()))?;
        if self.engine != generation.as_str()
            || stored.engine != self.engine
            || stored.container.as_deref() != Some(id.as_str())
        {
            return Err(denied());
        }
        let marker = Marker {
            version: 1,
            attempt: self.grant.attempt().to_owned(),
            engine: self.engine.clone(),
            container: Some(id.as_str().to_owned()),
        };
        match read_marker(&journal, &format!("remove-{}", self.grant.attempt())) {
            Ok(existing)
                if existing.engine == marker.engine && existing.container == marker.container => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                write_marker(&journal, "remove", &marker)?
            }
            _ => return Err(denied()),
        }
        self.grant.authority.verify(&journal)?;
        remove_and_inspect()?;
        self.grant.authority.verify(&journal)?;
        match read_marker(&journal, &format!("absent-{}", self.grant.attempt())) {
            Ok(existing)
                if existing.engine == marker.engine && existing.container == marker.container => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                write_marker(&journal, "absent", &marker)?
            }
            _ => return Err(denied()),
        }
        self.grant.authority.verify(&journal)
    }
}
