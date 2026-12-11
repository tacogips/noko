//! Generation-scoped serving and bounded admission-control streams.
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::HashMap,
    future::Future,
    io::{self, Write},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt},
    sync::Mutex as AsyncMutex,
    time::{Instant, timeout_at},
};
use tokio_util::sync::CancellationToken;

pub const MAX_FRAME_BYTES: usize = 1024 * 1024;
pub const DEFAULT_LEASE_SECONDS: i64 = 120;
const SHUTDOWN_GRACE: Duration = Duration::from_millis(250);
const ABORT_JOIN_GRACE: Duration = Duration::from_millis(100);

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn shutdown_grace() -> std::time::Duration {
        super::SHUTDOWN_GRACE
    }

    pub fn abort_join_grace() -> std::time::Duration {
        super::ABORT_JOIN_GRACE
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Generation(pub u64);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type")]
pub enum Control {
    #[serde(rename = "admission-close")]
    Close {
        #[serde(rename = "requestId")]
        request_id: String,
        #[serde(rename = "leaseSeconds", skip_serializing_if = "Option::is_none")]
        lease_seconds: Option<i64>,
    },
    #[serde(rename = "admission-confirm")]
    Confirm {
        #[serde(rename = "requestId")]
        request_id: String,
    },
    #[serde(rename = "admission-open")]
    Open {
        #[serde(rename = "requestId")]
        request_id: String,
    },
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum AdmissionState {
    Open,
    Closed,
    Expired,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Acknowledgement {
    #[serde(rename = "type")]
    kind: AckType,
    #[serde(rename = "requestId")]
    pub request_id: String,
    pub state: AdmissionState,
    pub running: usize,
    pub queued: usize,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
enum AckType {
    #[serde(rename = "admission-ack")]
    Ack,
}

/// Encode a whole line, including its newline, within the protocol limit.
pub fn encode<T: Serialize>(value: &T) -> io::Result<Vec<u8>> {
    struct Bounded(Vec<u8>);
    impl Write for Bounded {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            if bytes.len() > MAX_FRAME_BYTES - 1 - self.0.len() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "frame too large",
                ));
            }
            self.0.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let mut data = Bounded(Vec::new());
    serde_json::to_writer(&mut data, value).map_err(io::Error::other)?;
    data.0.push(b'\n');
    Ok(data.0)
}
/// Reads a single newline-terminated frame without accumulating more than the frame limit.
pub async fn read_frame<R: AsyncBufRead + Unpin, T: DeserializeOwned>(
    reader: &mut R,
) -> io::Result<Option<T>> {
    let mut bytes = Vec::new();
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return if bytes.is_empty() {
                Ok(None)
            } else {
                Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "unterminated frame",
                ))
            };
        }
        let n = available
            .iter()
            .position(|b| *b == b'\n')
            .map_or(available.len(), |i| i + 1);
        if bytes.len() + n > MAX_FRAME_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "frame too large",
            ));
        }
        let complete = available[n - 1] == b'\n';
        bytes.extend_from_slice(&available[..n]);
        reader.consume(n);
        if complete {
            return serde_json::from_slice(&bytes)
                .map(Some)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e));
        }
    }
}
pub async fn write_frame<W: AsyncWrite + Unpin, T: Serialize>(
    writer: &mut W,
    frame: &T,
) -> io::Result<()> {
    writer.write_all(&encode(frame)?).await?;
    writer.flush().await
}

/// Owns asynchronous work for one serving generation.
///
/// Registered futures must yield to the runtime. Tokio cannot interrupt a
/// synchronous poll or stop independently spawned blocking work.
#[derive(Clone, Default)]
pub struct GenerationScope {
    token: CancellationToken,
    tasks: Arc<Mutex<Vec<tokio::task::JoinHandle<()>>>>,
}
impl GenerationScope {
    pub fn cancellation_token(&self) -> CancellationToken {
        self.token.clone()
    }
    pub fn spawn<F>(&self, future: F) -> Result<(), ControllerError>
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let mut tasks = self.tasks.lock().unwrap_or_else(|e| e.into_inner());
        if self.token.is_cancelled() {
            return Err(ControllerError::Stale);
        }
        tasks.push(tokio::spawn(future));
        Ok(())
    }
    fn begin_shutdown(&self) -> PendingTasks {
        let mut tasks = self.tasks.lock().unwrap_or_else(|e| e.into_inner());
        self.token.cancel();
        PendingTasks(std::mem::take(&mut *tasks))
    }
    async fn shutdown(&self) {
        let mut pending = self.begin_shutdown();
        if !pending.join_until(Instant::now() + SHUTDOWN_GRACE).await {
            pending.abort();
            let _ = pending.join_until(Instant::now() + ABORT_JOIN_GRACE).await;
        }
    }
}
struct PendingTasks(Vec<tokio::task::JoinHandle<()>>);
impl PendingTasks {
    async fn join_until(&mut self, deadline: Instant) -> bool {
        while let Some(task) = self.0.last_mut() {
            if timeout_at(deadline, task).await.is_err() {
                return false;
            }
            self.0.pop();
        }
        true
    }

    fn abort(&self) {
        for task in &self.0 {
            task.abort();
        }
    }
}
impl Drop for PendingTasks {
    fn drop(&mut self) {
        self.abort();
    }
}
struct StartupGuard(Option<GenerationScope>);
impl Drop for StartupGuard {
    fn drop(&mut self) {
        if let Some(scope) = &self.0 {
            drop(scope.begin_shutdown());
        }
    }
}

#[derive(Default)]
struct State {
    current: Option<GenerationState>,
    next: u64,
}
struct GenerationState {
    id: Generation,
    scope: GenerationScope,
    lease: Option<(String, Instant)>,
    sessions: HashMap<u64, SessionKind>,
    next_session: u64,
}
#[derive(Clone, Copy)]
enum SessionKind {
    Queued,
    Running,
}
#[derive(Clone, Default)]
pub struct ServingController {
    state: Arc<Mutex<State>>,
    transition: Arc<AsyncMutex<()>>,
    instance_identity: Arc<Mutex<Option<String>>>,
}
#[derive(Debug, thiserror::Error)]
pub enum ControllerError {
    #[error("controller instance identity mismatch")]
    IdentityMismatch,
    #[error("generation is not current")]
    Stale,
    #[error("admission is closed")]
    Closed,
    #[error("generation or session identifier exhausted")]
    Exhausted,
}
/// Current generation state observed atomically without changing controller transitions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServingObservation {
    pub generation: Generation,
    pub admission_open: bool,
    pub running: usize,
    pub queued: usize,
}
impl ServingController {
    /// Associate this live controller with one canonical instance for its lifetime.
    pub fn bind_instance(&self, identity: &str) -> Result<(), ControllerError> {
        if identity.is_empty() || identity.trim() != identity {
            return Err(ControllerError::IdentityMismatch);
        }
        let mut bound = self
            .instance_identity
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        match bound.as_deref() {
            Some(existing) if existing != identity => Err(ControllerError::IdentityMismatch),
            Some(_) => Ok(()),
            None => {
                *bound = Some(identity.to_owned());
                Ok(())
            }
        }
    }
    pub(crate) fn bound_to(&self, identity: &str) -> bool {
        self.instance_identity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_deref()
            == Some(identity)
    }
    pub(crate) fn same_handle(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.state, &other.state)
    }
    /// Start a replacement before publishing it; failures leave the old generation active.
    /// Once published, the replacement fences the previous generation, even if
    /// the caller cancels while old work is shutting down.
    pub async fn reload<F, Fut, E>(&self, start: F) -> Result<Generation, E>
    where
        F: FnOnce(Generation, GenerationScope) -> Fut,
        Fut: Future<Output = Result<(), E>>,
        E: From<ControllerError>,
    {
        let _transition = self.transition.lock().await;
        let (id, scope) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.next = state
                .next
                .checked_add(1)
                .ok_or(ControllerError::Exhausted)?;
            (Generation(state.next), GenerationScope::default())
        };
        let mut startup_guard = StartupGuard(Some(scope.clone()));
        if let Err(error) = start(id, scope.clone()).await {
            scope.shutdown().await;
            startup_guard.0 = None;
            return Err(error);
        }
        let old = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.current.replace(GenerationState {
                id,
                scope,
                lease: None,
                sessions: HashMap::new(),
                next_session: 0,
            })
        };
        startup_guard.0 = None;
        if let Some(old) = old {
            old.scope.shutdown().await;
        }
        Ok(id)
    }
    /// Fence the current generation and give its tasks a bounded shutdown period.
    /// Completion means the controller stopped waiting for any overdue task.
    pub async fn stop(&self) {
        let _transition = self.transition.lock().await;
        let old = self
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .current
            .take();
        if let Some(old) = old {
            old.scope.shutdown().await;
        }
    }
    #[must_use]
    pub fn observe(&self) -> Option<ServingObservation> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let generation = state.current.as_ref()?;
        let running = generation
            .sessions
            .values()
            .filter(|kind| matches!(kind, SessionKind::Running))
            .count();
        let queued = generation.sessions.len() - running;
        Some(ServingObservation {
            generation: generation.id,
            admission_open: !generation
                .lease
                .as_ref()
                .is_some_and(|(_, deadline)| Instant::now() < *deadline),
            running,
            queued,
        })
    }
    pub fn current(&self) -> Option<Generation> {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .current
            .as_ref()
            .map(|g| g.id)
    }
    pub fn control(
        &self,
        id: Generation,
        frame: Control,
    ) -> Result<Acknowledgement, ControllerError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let generation = state
            .current
            .as_mut()
            .filter(|g| g.id == id)
            .ok_or(ControllerError::Stale)?;
        if generation
            .lease
            .as_ref()
            .is_some_and(|(_, deadline)| Instant::now() >= *deadline)
        {
            generation.lease = None;
        }
        let (request_id, result) = match frame {
            Control::Close {
                request_id,
                lease_seconds,
            } => {
                let seconds = lease_seconds.unwrap_or(DEFAULT_LEASE_SECONDS).clamp(1, 600) as u64;
                generation.lease = Some((
                    request_id.clone(),
                    Instant::now() + Duration::from_secs(seconds),
                ));
                (request_id, AdmissionState::Closed)
            }
            Control::Confirm { request_id } => {
                let result = if generation
                    .lease
                    .as_ref()
                    .is_some_and(|(owner, _)| *owner == request_id)
                {
                    AdmissionState::Closed
                } else {
                    AdmissionState::Expired
                };
                (request_id, result)
            }
            Control::Open { request_id } => {
                generation.lease = None;
                (request_id, AdmissionState::Open)
            }
        };
        let running = generation
            .sessions
            .values()
            .filter(|v| matches!(v, SessionKind::Running))
            .count();
        let queued = generation.sessions.len() - running;
        Ok(Acknowledgement {
            kind: AckType::Ack,
            request_id,
            state: result,
            running,
            queued,
        })
    }
    /// Register actual queued work. Dropping the returned guard removes it.
    pub fn queue(&self, id: Generation) -> Result<Session, ControllerError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let generation = state
            .current
            .as_mut()
            .filter(|g| g.id == id)
            .ok_or(ControllerError::Stale)?;
        generation.next_session = generation
            .next_session
            .checked_add(1)
            .ok_or(ControllerError::Exhausted)?;
        let session_id = generation.next_session;
        generation.sessions.insert(session_id, SessionKind::Queued);
        Ok(Session {
            state: self.state.clone(),
            generation: id,
            id: session_id,
            token: generation.scope.token.child_token(),
        })
    }
    /// Run a control stream for one generation; stale streams terminate with an error.
    pub async fn serve<R: AsyncBufRead + Unpin, W: AsyncWrite + Unpin>(
        &self,
        id: Generation,
        reader: &mut R,
        writer: &mut W,
    ) -> io::Result<()> {
        let token = {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state
                .current
                .as_ref()
                .filter(|g| g.id == id)
                .ok_or_else(|| io::Error::other(ControllerError::Stale))?
                .scope
                .cancellation_token()
        };
        loop {
            let frame = tokio::select! {
                () = token.cancelled() => return Err(io::Error::other(ControllerError::Stale)),
                frame = read_frame(reader) => frame?,
            };
            let Some(frame) = frame else { break };
            let ack = self.control(id, frame).map_err(io::Error::other)?;
            tokio::select! {
                () = token.cancelled() => return Err(io::Error::other(ControllerError::Stale)),
                result = write_frame(writer, &ack) => result?,
            }
        }
        Ok(())
    }
}
/// A generation-owned unit of actual queued or running work.
pub struct Session {
    state: Arc<Mutex<State>>,
    generation: Generation,
    id: u64,
    token: CancellationToken,
}
impl Session {
    pub fn cancellation_token(&self) -> CancellationToken {
        self.token.clone()
    }
    pub fn start(&mut self) -> Result<(), ControllerError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let generation = state
            .current
            .as_mut()
            .filter(|g| g.id == self.generation)
            .ok_or(ControllerError::Stale)?;
        if generation
            .lease
            .as_ref()
            .is_some_and(|(_, deadline)| Instant::now() >= *deadline)
        {
            generation.lease = None;
        }
        if generation.lease.is_some() {
            return Err(ControllerError::Closed);
        }
        *generation
            .sessions
            .get_mut(&self.id)
            .ok_or(ControllerError::Stale)? = SessionKind::Running;
        Ok(())
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(generation) = state.current.as_mut().filter(|g| g.id == self.generation) {
            generation.sessions.remove(&self.id);
        }
        self.token.cancel();
    }
}

#[cfg(test)]
mod tests;
