//! Minimal authenticated Docker API transport for exact-ID reconciliation.
//!
//! A response or disconnect is not a completion barrier for an earlier request.
//! This transport therefore does not release custody or retry mutations.
#[path = "executor_codec.rs"]
mod codec;
pub(in crate::mount_broker) mod podman;

use super::custody::{CreateMount, CreateSpec, EngineProfile, Workload, verify_effective};
use super::engine_io::{ControlledStream, EngineIoControl};
use super::{FullContainerId, HostEngineConfig, Rights, StageBinding};
use serde_json::Value;
use std::{
    io::{self, Read, Write},
    path::{Component, Path},
    sync::Mutex,
    time::{Duration, Instant},
};

const LIMIT: u64 = 1024 * 1024;
fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid engine response")
}

fn serialize_create_body(mut body: Value) -> io::Result<Vec<u8>> {
    body.sort_all_objects();
    serde_json::to_vec(&body).map_err(|_| invalid())
}

/// An authenticated, host-configured local Docker API endpoint.
/// Each request opens and authenticates a fresh connection.
pub struct DockerEngine<'a> {
    config: &'a HostEngineConfig,
    profile: EngineProfile,
    control: EngineIoControl,
}
impl<'a> DockerEngine<'a> {
    /// Negotiate a supported API before exposing any operation.
    pub fn connect(config: &'a HostEngineConfig) -> io::Result<Self> {
        Self::connect_with_control(
            config,
            EngineIoControl::new(Instant::now() + Duration::from_secs(10)),
        )
    }

    /// Negotiate using the same absolute deadline and cancellation as execution.
    pub fn connect_with_control(
        config: &'a HostEngineConfig,
        control: EngineIoControl,
    ) -> io::Result<Self> {
        let mut engine = Self {
            config,
            profile: EngineProfile::Docker,
            control,
        };
        let (status, body) = engine.request("GET", "/version", None)?;
        if status != 200 {
            return Err(invalid());
        }
        let version: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
        let parse = |key: &str| -> io::Result<(u32, u32)> {
            let s = version
                .get(key)
                .and_then(Value::as_str)
                .ok_or_else(invalid)?;
            let (major, minor) = s.split_once('.').ok_or_else(invalid)?;
            Ok((
                major.parse().map_err(|_| invalid())?,
                minor.parse().map_err(|_| invalid())?,
            ))
        };
        if parse("ApiVersion")? < (1, 41) || parse("MinAPIVersion")? > (1, 41) {
            return Err(invalid());
        }
        let components = version
            .get("Components")
            .and_then(Value::as_array)
            .ok_or_else(invalid)?;
        let docker = components
            .iter()
            .any(|v| v.get("Name").and_then(Value::as_str) == Some("Engine"));
        let podman = components
            .iter()
            .any(|v| v.get("Name").and_then(Value::as_str) == Some("Podman Engine"));
        engine.profile = match (docker, podman) {
            (true, false) => EngineProfile::Docker,
            (false, true) => EngineProfile::PodmanCompat,
            _ => return Err(invalid()),
        };
        Ok(engine)
    }
    /// Runtime profile authenticated during API negotiation.
    pub fn runtime(&self) -> crate::ContainerRuntime {
        match self.profile {
            EngineProfile::Docker => crate::ContainerRuntime::Docker,
            EngineProfile::PodmanCompat => crate::ContainerRuntime::Podman,
        }
    }

    pub(super) fn profile(&self) -> EngineProfile {
        self.profile
    }

    // Podman needs an explicitly bound store authenticated against native info.
    // This is only a preflight: it does not authorize create or execution.
    pub(in crate::mount_broker) fn preflight_podman(&self) -> io::Result<()> {
        if self.profile != EngineProfile::PodmanCompat {
            return Err(invalid());
        }
        let storage = self.config.podman_storage().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Podman storage is not bound",
            )
        })?;
        let (status, body) = self.request("GET", codec::PODMAN_INFO_PATH, None)?;
        if status != 200 {
            return Err(invalid());
        }
        let info: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
        storage.verify_engine_info(&info)
    }

    /// Inspect exactly the immutable ID. `None` represents only this query's 404;
    /// it cannot settle a request whose completion is unknown.
    pub fn inspect_exact(&self, id: &FullContainerId) -> io::Result<Option<Value>> {
        let (status, body) = self.request(
            "GET",
            &format!("/v1.41/containers/{}/json", id.as_str()),
            None,
        )?;
        if status == 404 {
            return Ok(None);
        }
        if status != 200 {
            return Err(invalid());
        }
        let value: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
        if value.get("Id").and_then(Value::as_str) != Some(id.as_str()) {
            return Err(invalid());
        }
        Ok(Some(value))
    }

    fn attach_stdin(&self, id: &FullContainerId) -> io::Result<ControlledStream> {
        self.attach(id, true)
    }

    fn attach(&self, id: &FullContainerId, stdin: bool) -> io::Result<ControlledStream> {
        let mut stream = self.stream()?;
        let query = if stdin {
            "stdin=1&stdout=0&stderr=0"
        } else {
            "stdin=0&stdout=1&stderr=1"
        };
        write!(
            stream,
            "POST /v1.41/containers/{}/attach?stream=1&{} HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: 0\r\n\r\n",
            id.as_str(),
            query
        )?;
        let mut header = Vec::new();
        while !header.ends_with(b"\r\n\r\n") {
            if header.len() >= 8192 {
                return Err(invalid());
            }
            let mut byte = [0];
            stream.read_exact(&mut byte)?;
            header.push(byte[0]);
        }
        let header = std::str::from_utf8(&header).map_err(|_| invalid())?;
        let mut lines = header.split("\r\n");
        if lines.next() != Some("HTTP/1.1 101 UPGRADED") {
            return Err(invalid());
        }
        let mut connection = false;
        let mut upgrade = false;
        for line in lines.filter(|line| !line.is_empty()) {
            let (name, value) = line.split_once(':').ok_or_else(invalid)?;
            if name.eq_ignore_ascii_case("connection") {
                if connection || !value.trim().eq_ignore_ascii_case("upgrade") {
                    return Err(invalid());
                }
                connection = true;
            } else if name.eq_ignore_ascii_case("upgrade") {
                if upgrade || !value.trim().eq_ignore_ascii_case("tcp") {
                    return Err(invalid());
                }
                upgrade = true;
            } else if name.eq_ignore_ascii_case("content-length")
                || name.eq_ignore_ascii_case("transfer-encoding")
            {
                return Err(invalid());
            }
        }
        if !connection || !upgrade {
            return Err(invalid());
        }
        Ok(stream)
    }

    fn stream(&self) -> io::Result<ControlledStream> {
        self.control.check()?;
        let stream = self
            .config
            .connect_interruptible(&self.control)?
            .into_stream();
        self.control.check()?;
        Ok(ControlledStream::new(stream, self.control.clone()))
    }

    pub(super) fn request(
        &self,
        method: &str,
        path: &str,
        body: Option<&[u8]>,
    ) -> io::Result<(u16, Vec<u8>)> {
        let mut stream = self.stream()?;
        let body = body.unwrap_or_default();
        write!(
            stream,
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n",
            body.len()
        )?;
        stream.write_all(body)?;
        let mut bytes = Vec::new();
        stream.take(LIMIT + 1).read_to_end(&mut bytes)?;
        codec::parse_response(bytes, method, path)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn multiplexed_logs_enforce_framing_and_limits() {
        let frame = [
            1, 0, 0, 0, 0, 0, 0, 2, b'o', b'k', 2, 0, 0, 0, 0, 0, 0, 1, b'e',
        ];
        assert_eq!(
            super::decode_logs(&frame, 2, 1, 3).unwrap(),
            (b"ok".to_vec(), b"e".to_vec())
        );
        assert!(super::decode_logs(&frame, 1, 1, 3).is_err());
        assert!(super::decode_logs(&frame, 2, 1, 2).is_err());
        assert!(super::decode_logs(&frame[..frame.len() - 1], 2, 1, 3).is_err());
        let mut bad = frame;
        bad[1] = 1;
        assert!(super::decode_logs(&bad, 2, 1, 3).is_err());
    }
}

fn valid_destination(destination: &str) -> bool {
    let path = Path::new(destination);
    path.is_absolute()
        && path
            .components()
            .all(|c| matches!(c, Component::RootDir | Component::Normal(_)))
        && destination != "/"
}

/// Write stdin beside output consumption, so a node that produces output before
/// reading cannot deadlock. A node need not read its input, so delivery errors
/// are ignored; the stream's deadline and cancellation bound the thread.
fn deliver_stdin(mut stream: ControlledStream, input: Vec<u8>) -> io::Result<()> {
    std::thread::Builder::new()
        .name("noko-container-stdin".into())
        .spawn(move || {
            let _ = stream.write_all(&input);
            let _ = stream.shutdown(std::net::Shutdown::Write);
        })?;
    Ok(())
}

/// A broker grant bound to the peer credentials of one executor connection.
/// Dropping this value leaves the durable attempt charged.
pub struct ScopedAttempt<'a> {
    intent: super::EngineIntent,
    principal: std::os::unix::net::UnixStream,
    peer: (u32, u32, i32),
    config: super::owned_config::AttemptConfig<'a>,
    created: Mutex<Option<(FullContainerId, bool, bool)>>,
    podman: Mutex<Option<Box<podman::Witness>>>,
    profile: Mutex<Option<EngineProfile>>,
    stdin: Mutex<Option<Vec<u8>>>,
    output: Mutex<Option<super::output::OutputStream>>,
    control: EngineIoControl,
}

/// Setup failure returns the original grant even if intent publication was uncertain.
pub struct AttemptSetupFailure {
    pub error: io::Error,
    pub grant: super::Grant,
}
impl std::fmt::Debug for AttemptSetupFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AttemptSetupFailure")
            .field("error", &self.error)
            .finish_non_exhaustive()
    }
}

/// Completed workload output, observed before verified retirement.
pub struct ContainerObservation {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
    pub truncated: bool,
}

#[cfg(test)]
fn decode_logs(
    mut body: &[u8],
    stdout_limit: usize,
    stderr_limit: usize,
    total_limit: usize,
) -> io::Result<(Vec<u8>, Vec<u8>)> {
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    while !body.is_empty() {
        if body.len() < 8 || body[1..4] != [0, 0, 0] {
            return Err(invalid());
        }
        let length = u32::from_be_bytes(body[4..8].try_into().map_err(|_| invalid())?) as usize;
        let (header, rest) = body.split_at(8);
        if length > rest.len()
            || stdout
                .len()
                .saturating_add(stderr.len())
                .saturating_add(length)
                > total_limit
        {
            return Err(invalid());
        }
        let target = match header[0] {
            1 if stdout.len().saturating_add(length) <= stdout_limit => &mut stdout,
            2 if stderr.len().saturating_add(length) <= stderr_limit => &mut stderr,
            _ => return Err(invalid()),
        };
        target.extend_from_slice(&rest[..length]);
        body = &rest[length..];
    }
    Ok((stdout, stderr))
}

fn verify_principal(socket: impl std::os::fd::AsFd, expected: (u32, u32, i32)) -> io::Result<()> {
    let peer = rustix::net::sockopt::socket_peercred(socket)?;
    if (peer.uid.as_raw(), peer.gid.as_raw(), peer.pid.as_raw_pid()) != expected {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "executor principal mismatch",
        ));
    }
    Ok(())
}

impl<'a> ScopedAttempt<'a> {
    /// Authenticate the broker request's connected executor, negotiate the local
    /// engine and durably bind the grant to its host-configured generation.
    pub fn new(
        grant: super::Grant,
        principal: &std::os::unix::net::UnixStream,
        config: &'a HostEngineConfig,
    ) -> Result<Self, Box<AttemptSetupFailure>> {
        Self::new_with_control(
            grant,
            principal,
            config,
            EngineIoControl::new(Instant::now() + Duration::from_secs(3600)),
        )
    }

    /// Create an attempt with an explicit execution deadline and cancellation handle.
    pub fn new_with_control(
        grant: super::Grant,
        principal: &std::os::unix::net::UnixStream,
        config: &'a HostEngineConfig,
        control: EngineIoControl,
    ) -> Result<Self, Box<AttemptSetupFailure>> {
        Self::new_with_config(
            grant,
            principal,
            super::owned_config::AttemptConfig::Borrowed(config),
            control,
        )
    }

    /// Transfer the engine configuration into an independently retainable attempt.
    pub fn new_owned(
        grant: super::Grant,
        principal: &std::os::unix::net::UnixStream,
        config: std::sync::Arc<HostEngineConfig>,
        control: EngineIoControl,
    ) -> Result<ScopedAttempt<'static>, Box<AttemptSetupFailure>> {
        ScopedAttempt::new_with_config(
            grant,
            principal,
            super::owned_config::AttemptConfig::Owned(config),
            control,
        )
    }

    fn new_with_config(
        grant: super::Grant,
        principal: &std::os::unix::net::UnixStream,
        config: super::owned_config::AttemptConfig<'a>,
        control: EngineIoControl,
    ) -> Result<Self, Box<AttemptSetupFailure>> {
        let peer = grant.peer();
        let prepared = (|| {
            verify_principal(principal, peer)?;
            let principal = principal.try_clone()?;
            DockerEngine::connect_with_control(&config, control.clone())?;
            verify_principal(&principal, peer)?;
            grant.prepare_engine_intent(config.generation())?;
            Ok(principal)
        })();
        let principal = match prepared {
            Ok(principal) => principal,
            Err(error) => return Err(Box::new(AttemptSetupFailure { error, grant })),
        };
        Ok(Self {
            intent: grant.into_engine_intent(config.generation()),
            principal,
            peer,
            config,
            created: Mutex::new(None),
            podman: Mutex::new(None),
            profile: Mutex::new(None),
            stdin: Mutex::new(None),
            output: Mutex::new(None),
            control,
        })
    }

    pub(crate) fn verify_helper_peer(&self, socket: impl std::os::fd::AsFd) -> io::Result<()> {
        verify_principal(&self.principal, self.peer)?;
        verify_principal(socket, self.peer)
    }

    /// Submit one stopped container using only the grant's verified stage paths.
    /// Any failure after submission keeps the attempt charged and cannot be retried.
    pub fn create_stopped(
        &self,
        bindings: &[StageBinding<'_>],
        destinations: &[&str],
        image: &str,
        uid: u32,
        gid: u32,
    ) -> io::Result<FullContainerId> {
        let _ = (bindings, destinations, image, uid, gid);
        // An unqualified legacy launch lacks the working directory and ceilings.
        Err(invalid())
    }

    /// Create using an immutable host-provided workload; protocol packets cannot alter it.
    pub fn create_stopped_with_workload(
        &self,
        bindings: &[StageBinding<'_>],
        destinations: &[&str],
        image: &str,
        uid: u32,
        gid: u32,
        workload: &Workload,
    ) -> io::Result<FullContainerId> {
        if !workload.valid() || workload.stdin.as_ref().map(Vec::len) != workload.stdin_len {
            return Err(invalid());
        }
        self.create_with_workload(bindings, destinations, image, uid, gid, Some(workload))
    }

    fn create_with_workload(
        &self,
        bindings: &[StageBinding<'_>],
        destinations: &[&str],
        image: &str,
        uid: u32,
        gid: u32,
        workload: Option<&Workload>,
    ) -> io::Result<FullContainerId> {
        verify_principal(&self.principal, self.peer)?;
        if uid == 0
            || uid != self.peer.0
            || gid == 0
            || gid != self.peer.1
            || bindings.is_empty()
            || bindings.len() != destinations.len()
            || !image
                .strip_prefix("sha256:")
                .is_some_and(|s| FullContainerId::new(s).is_ok())
            || destinations.iter().any(|d| !valid_destination(d))
            || destinations
                .iter()
                .enumerate()
                .any(|(i, d)| destinations[..i].contains(d))
        {
            return Err(invalid());
        }
        let mut created = self.created.lock().map_err(|_| invalid())?;
        if created.is_some() {
            return Err(invalid());
        }
        let engine = DockerEngine::connect_with_control(&self.config, self.control.clone())?;
        *self.profile.lock().map_err(|_| invalid())? = Some(engine.profile());
        if engine.profile() == EngineProfile::PodmanCompat {
            engine.preflight_podman()?;
            podman::image(&engine, image)?;
        }
        let user = format!("{uid}:{gid}");
        let (id, spec, name, nonce) = self.intent.submit_create(bindings, |paths| {
            let mounts = paths
                .iter()
                .zip(destinations)
                .zip(bindings)
                .map(|((path, destination), binding)| {
                    Ok(CreateMount {
                        source: path.to_str().ok_or_else(invalid)?.to_owned(),
                        target: (*destination).to_owned(),
                        read_only: binding.rights == Rights::ReadOnly,
                    })
                })
                .collect::<io::Result<Vec<_>>>()?;
            let spec = CreateSpec {
                image: image.to_owned(),
                user: user.clone(),
                workload: workload.cloned(),
                mounts,
            };
            let (name, nonce) = self
                .intent
                .record_typed_create_request(spec.clone(), engine.profile())?;
            let body = serialize_create_body(spec.body(self.intent.attempt(), &nonce))?;
            let (status, body) = engine.request(
                "POST",
                &format!("/v1.41/containers/create?name={name}"),
                Some(&body),
            )?;
            if status != 201 {
                return Err(invalid());
            }
            let reply: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
            let id = FullContainerId::new(
                reply
                    .get("Id")
                    .and_then(Value::as_str)
                    .ok_or_else(invalid)?,
            )?;
            Ok((id, spec, name, nonce))
        })?;
        self.intent.record_container_id(id.as_str())?;
        *created = Some((id.clone(), false, false));
        if engine.profile() == EngineProfile::PodmanCompat {
            let inspected = engine.inspect_exact(&id)?.ok_or_else(invalid)?;
            if inspected.pointer("/State/Status").and_then(Value::as_str) != Some("created")
                || inspected.pointer("/State/Running").and_then(Value::as_bool) != Some(false)
                || inspected.get("Image").and_then(Value::as_str) != Some(spec.image.as_str())
                || inspected
                    .pointer("/Config/Labels/io.noko.d22.attempt")
                    .and_then(Value::as_str)
                    != Some(self.intent.attempt())
                || inspected
                    .pointer("/Config/Labels/io.noko.d22.nonce")
                    .and_then(Value::as_str)
                    != Some(nonce.as_str())
            {
                return Err(invalid());
            }
            self.intent
                .record_podman_cold_cleanup(&id, self.config.generation(), || {
                    podman::created_cleanup_paths(&engine, &id, &inspected)
                })?;
            self.intent
                .submit_podman_init(&id, self.config.generation(), || {
                    let (status, _) = engine.request(
                        "POST",
                        &format!("{}{}/init", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
                        None,
                    )?;
                    if status != 204 {
                        return Err(invalid());
                    }
                    Ok(())
                })?;
            let witness = podman::Witness::acquire(&engine, &id, spec)?;
            self.intent
                .verify_podman_init(&id, self.config.generation(), || {
                    witness.durable_record(&engine, &id)
                })?;
            *self.podman.lock().map_err(|_| invalid())? = Some(Box::new(witness));
        } else {
            let inspected = engine.inspect_exact(&id)?.ok_or_else(invalid)?;
            if !verify_effective(
                &spec,
                self.intent.attempt(),
                &nonce,
                &name,
                id.as_str(),
                &inspected,
            ) {
                return Err(invalid());
            }
        }
        *self.stdin.lock().map_err(|_| invalid())? = workload.and_then(|w| w.stdin.clone());
        *created = Some((id.clone(), true, false));
        Ok(id)
    }

    /// Submit at most one start for the verified and durably recorded ID.
    /// A lost response leaves the start marker and custody in place.
    pub fn start(&self) -> io::Result<()> {
        verify_principal(&self.principal, self.peer)?;
        let mut created = self.created.lock().map_err(|_| invalid())?;
        let (id, verified, uncertain) = created.as_mut().ok_or_else(invalid)?;
        if !*verified || *uncertain {
            return Err(invalid());
        }
        let engine = DockerEngine::connect_with_control(&self.config, self.control.clone())?;
        if *self.profile.lock().map_err(|_| invalid())? != Some(engine.profile()) {
            return Err(invalid());
        }
        *uncertain = true;
        let mut output = self.output.lock().map_err(|_| invalid())?;
        if output.is_none() {
            return Err(invalid());
        }
        output
            .as_mut()
            .ok_or_else(invalid)?
            .attach(engine.attach(id, false)?);
        drop(output);
        let input = self.stdin.lock().map_err(|_| invalid())?.take();
        let mut delivery = input
            .map(|input| engine.attach_stdin(id).map(|stream| (stream, input)))
            .transpose()?;
        let submit = || {
            let (status, _) = engine.request(
                "POST",
                &format!("/v1.41/containers/{}/start", id.as_str()),
                None,
            )?;
            if status != 204 {
                return Err(invalid());
            }
            if let Some((stream, input)) = delivery.take() {
                deliver_stdin(stream, input)?;
            }
            Ok(())
        };
        if engine.profile() == EngineProfile::PodmanCompat {
            let witness = self.podman.lock().map_err(|_| invalid())?;
            let witness = witness.as_ref().ok_or_else(invalid)?;
            self.intent.submit_podman_start(
                id,
                self.config.generation(),
                || witness.digest(&engine, id),
                submit,
            )?;
        } else {
            if self.podman.lock().map_err(|_| invalid())?.is_some() {
                return Err(invalid());
            }
            self.intent.submit_start(id, submit)?;
        }
        *uncertain = false;
        Ok(())
    }

    /// Fix output ceilings before start. The live stream is bound to the verified ID.
    pub fn configure_output(&self, stdout: usize, stderr: usize, total: usize) -> io::Result<()> {
        self.configure_output_chunked(stdout, stderr, total, super::output::READ_CHUNK_BYTES)
    }

    /// As `configure_output`, bounding every polled fragment to `chunk` bytes.
    pub(super) fn configure_output_chunked(
        &self,
        stdout: usize,
        stderr: usize,
        total: usize,
        chunk: usize,
    ) -> io::Result<()> {
        verify_principal(&self.principal, self.peer)?;
        let mut output = self.output.lock().map_err(|_| invalid())?;
        let most = crate::StdioLimits::NODE;
        if output.is_some()
            || stdout as u64 > most.stdout
            || stderr as u64 > most.stderr
            || total as u64 > most.total
        {
            return Err(invalid());
        }
        *output = Some(super::output::OutputStream::new(
            stdout, stderr, total, chunk,
        ));
        Ok(())
    }

    /// Consume at most one live output fragment, preserving wire order.
    pub fn poll_output(&self) -> io::Result<super::output::OutputPoll> {
        verify_principal(&self.principal, self.peer)?;
        self.output
            .lock()
            .map_err(|_| invalid())?
            .as_mut()
            .ok_or_else(invalid)?
            .poll()
    }

    /// Inspect the exact container after its attached stream reaches EOF.
    pub fn observe(
        &self,
        _stdout_limit: usize,
        _stderr_limit: usize,
        _total_limit: usize,
    ) -> io::Result<ContainerObservation> {
        verify_principal(&self.principal, self.peer)?;
        let output = self.output.lock().map_err(|_| invalid())?;
        let output = output.as_ref().ok_or_else(invalid)?;
        if !output.finished() {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let created = self.created.lock().map_err(|_| invalid())?;
        let (id, verified, uncertain) = created.as_ref().ok_or_else(invalid)?;
        if !*verified || *uncertain {
            return Err(invalid());
        }
        let engine = DockerEngine::connect_with_control(&self.config, self.control.clone())?;
        let inspected = engine.inspect_exact(id)?.ok_or_else(invalid)?;
        if inspected.pointer("/State/Status").and_then(Value::as_str) != Some("exited") {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        let exit_code = inspected
            .pointer("/State/ExitCode")
            .and_then(Value::as_i64)
            .and_then(|v| i32::try_from(v).ok())
            .ok_or_else(invalid)?;
        Ok(ContainerObservation {
            stdout: output.stdout().to_vec(),
            stderr: output.stderr().to_vec(),
            exit_code,
            truncated: output.truncated(),
        })
    }

    /// Remove the exact verified container and record its observed absence.
    /// An ambiguous reply leaves the grant charged until a later successful retry.
    pub fn remove_and_settle(&self) -> io::Result<()> {
        verify_principal(&self.principal, self.peer)?;
        let created = self.created.lock().map_err(|_| invalid())?;
        let (id, _, _) = created.as_ref().ok_or_else(invalid)?;
        let engine = DockerEngine::connect(&self.config)?;
        if *self.profile.lock().map_err(|_| invalid())? != Some(engine.profile()) {
            return Err(invalid());
        }
        // Output that exceeded its total limit, or was cancelled, is still
        // unread. Detach before removal, as a killed engine client would.
        if let Some(output) = self.output.lock().map_err(|_| invalid())?.as_mut() {
            output.detach();
        }
        self.intent
            .settle_absence(id, self.config.generation(), || {
                let witness = self.podman.lock().map_err(|_| invalid())?;
                if engine.profile() == EngineProfile::PodmanCompat {
                    return witness.as_ref().ok_or_else(invalid)?.remove(&engine, id);
                }
                if witness.is_some() {
                    return Err(invalid());
                }
                let (status, _) = engine.request(
                    "DELETE",
                    &format!("/v1.41/containers/{}?force=1", id.as_str()),
                    None,
                )?;
                if !matches!(status, 204 | 404) || engine.inspect_exact(id)?.is_some() {
                    return Err(invalid());
                }
                Ok(())
            })
    }

    /// Consume the attempt and retire its stages after durable engine absence.
    pub fn retire(self) -> Result<(), super::RetirementFailure> {
        if let Err(error) = verify_principal(&self.principal, self.peer) {
            return Err(self.intent.retirement_failure(error));
        }
        let cleanup = EngineIoControl::new(Instant::now() + Duration::from_secs(10));
        let session = match self.config.connect_interruptible(&cleanup) {
            Ok(session) => session,
            Err(error) => return Err(self.intent.retirement_failure(error)),
        };
        self.intent.retire(&session)
    }

    /// Durably close the local submission gate. The holder may call this method;
    /// socket credentials bind the attempt but do not authenticate each caller.
    pub fn cancel(&self) -> io::Result<()> {
        verify_principal(&self.principal, self.peer)?;
        self.control.cancel();
        self.intent.cancel()
    }
}

#[cfg(test)]
mod principal_tests;

#[cfg(test)]
mod synthetic_engine_tests;

#[cfg(test)]
mod create_body_order_tests {
    #[test]
    fn nested_create_body_uses_feature_off_bytes() {
        let body: serde_json::Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":[{"z":3,"a":4}]}"#).unwrap();
        let bytes = super::serialize_create_body(body).unwrap();
        assert_eq!(bytes, br#"{"a":[{"a":4,"z":3}],"z":{"a":2,"z":1}}"#);
    }
}
