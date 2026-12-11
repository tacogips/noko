//! Bounded Yamux transport primitives.
use crate::framing::{MeshLimits, StreamClass};
use std::{
    io,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::sync::{Notify, OwnedMutexGuard, OwnedSemaphorePermit, Semaphore};

/// Per-connection stream accounting, with reserved control capacity.
#[derive(Debug, Clone)]
pub struct StreamBudget {
    inner: Arc<Mutex<Usage>>,
    limits: MeshLimits,
    rejected: Arc<AtomicUsize>,
}
#[derive(Debug, Default)]
struct Usage {
    control: usize,
    data: usize,
    unclassified: usize,
}
/// A live reservation, released automatically on drop.
pub struct StreamPermit {
    budget: StreamBudget,
    class: Option<StreamClass>,
}
impl StreamBudget {
    /// Construct an empty budget.
    pub fn new(limits: MeshLimits) -> Self {
        Self {
            inner: Arc::new(Mutex::new(Usage::default())),
            limits,
            rejected: Arc::new(AtomicUsize::new(0)),
        }
    }
    /// Reserve one stream or record an excess stream.
    pub fn try_acquire(&self, class: StreamClass) -> Option<StreamPermit> {
        let mut usage = self
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (count, limit) = if class == StreamClass::Control {
            (&mut usage.control, self.limits.max_control_streams)
        } else {
            (&mut usage.data, self.limits.max_data_streams)
        };
        if *count >= limit {
            self.rejected.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        *count += 1;
        Some(StreamPermit {
            budget: self.clone(),
            class: Some(class),
        })
    }
    fn try_acquire_open(&self) -> Option<StreamPermit> {
        let mut usage = self
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if usage.unclassified >= self.limits.max_data_streams {
            self.rejected.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        usage.unclassified += 1;
        Some(StreamPermit {
            budget: self.clone(),
            class: None,
        })
    }
    /// Number of streams rejected by the budget.
    pub fn rejected(&self) -> usize {
        self.rejected.load(Ordering::Relaxed)
    }
}
impl StreamPermit {
    fn classify(&mut self, class: StreamClass) -> bool {
        let mut usage = self
            .budget
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (count, limit) = if class == StreamClass::Control {
            (usage.control, self.budget.limits.max_control_streams)
        } else {
            (usage.data, self.budget.limits.max_data_streams)
        };
        if count >= limit {
            self.budget.rejected.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        usage.unclassified -= 1;
        if class == StreamClass::Control {
            usage.control += 1;
        } else {
            usage.data += 1;
        }
        self.class = Some(class);
        true
    }
}
impl Drop for StreamPermit {
    fn drop(&mut self) {
        let mut usage = self
            .budget
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let count = match self.class {
            Some(StreamClass::Control) => &mut usage.control,
            Some(_) => &mut usage.data,
            None => &mut usage.unclassified,
        };
        *count = count.saturating_sub(1);
    }
}

/// Bounded arbitration of control frames and data chunks.
#[derive(Debug, Clone)]
pub struct PriorityGate {
    inner: Arc<GateInner>,
}
#[derive(Debug)]
struct GateInner {
    control: Arc<Semaphore>,
    data: Arc<Semaphore>,
    writer: Arc<tokio::sync::Mutex<()>>,
    pending: AtomicUsize,
    notify: Notify,
}
/// A frame or chunk may be written while this permit remains alive.
pub struct PriorityPermit {
    _queue: OwnedSemaphorePermit,
    _writer: Option<OwnedMutexGuard<()>>,
}
struct PendingControl(Arc<GateInner>);
impl Drop for PendingControl {
    fn drop(&mut self) {
        self.0.pending.fetch_sub(1, Ordering::SeqCst);
        self.0.notify.notify_waiters();
    }
}
impl PriorityGate {
    /// Create a gate with bounded queues from the connection limits.
    pub fn new(limits: &MeshLimits) -> Self {
        Self {
            inner: Arc::new(GateInner {
                control: Arc::new(Semaphore::new(limits.control_queue_capacity)),
                data: Arc::new(Semaphore::new(limits.data_queue_capacity)),
                writer: Arc::new(tokio::sync::Mutex::new(())),
                pending: AtomicUsize::new(0),
                notify: Notify::new(),
            }),
        }
    }
    /// Acquire priority for one control frame.
    pub async fn control(&self) -> io::Result<PriorityPermit> {
        let queue = self
            .inner
            .control
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| io::Error::other("priority gate closed"))?;
        self.inner.pending.fetch_add(1, Ordering::SeqCst);
        let pending = PendingControl(self.inner.clone());
        let writer = self.inner.writer.clone().lock_owned().await;
        drop(pending);
        Ok(PriorityPermit {
            _queue: queue,
            _writer: Some(writer),
        })
    }
    /// Acquire permission for one data chunk of at most 64 KiB.
    pub async fn data(&self) -> io::Result<PriorityPermit> {
        let queue = self
            .inner
            .data
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| io::Error::other("priority gate closed"))?;
        loop {
            let notified = self.inner.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let writer = self.inner.writer.clone().lock_owned().await;
            if self.inner.pending.load(Ordering::SeqCst) == 0 {
                drop(writer);
                return Ok(PriorityPermit {
                    _queue: queue,
                    _writer: None,
                });
            }
            drop(writer);
            notified.await;
        }
    }
}

use crate::{
    framing::{read_class_tag, read_frame, write_class_tag, write_frame},
    handshake::HandshakeStore,
    identity::{BoxFuture, ListenPolicy, PeerIdentityResolver},
    ids::TailcatPeerId,
    ingress::{ConnPhase, MeshIngress, check_mesh_v2_ingress, dispatch_rpc},
    rpc::{self, NodeRole, ResponseBody, RpcError, WireMethod},
};
use serde_json::Value;
use std::{future::poll_fn, net::SocketAddr, task::Poll, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{RwLock, mpsc, oneshot},
};
use tokio_util::compat::{Compat, FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};

type MeshStream = Compat<yamux::Stream>;
type OpenReply = oneshot::Sender<io::Result<MeshStream>>;
type InboundStream = (MeshStream, StreamClass, StreamPermit);

fn encode_request(mut message: rpc::Request) -> io::Result<Vec<u8>> {
    message.params.sort_all_objects();
    serde_json::to_vec(&message).map_err(io::Error::other)
}

fn encode_notification(mut message: rpc::Notification) -> io::Result<Vec<u8>> {
    message.params.sort_all_objects();
    serde_json::to_vec(&message).map_err(io::Error::other)
}

fn encode_response(mut message: rpc::Response) -> io::Result<Vec<u8>> {
    match &mut message.body {
        ResponseBody::Result { result } => result.sort_all_objects(),
        ResponseBody::Error { error } => {
            if let Some(data) = &mut error.data {
                data.sort_all_objects();
            }
        }
    }
    serde_json::to_vec(&message).map_err(io::Error::other)
}
/// Request metadata delivered to a mesh handler.
pub struct InboundCtx {
    /// Opaque identity shared by streams on this authenticated connection.
    pub connection_id: uuid::Uuid,
    pub session: ConnPhase,
    pub class: StreamClass,
    pub method: WireMethod,
    pub params: Value,
    pub artifact: Option<tokio::io::ReadHalf<MeshStream>>,
}
/// Application-level handler for authenticated requests.
pub trait InboundHandler: Send + Sync {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>>;
}
/// A raw artifact stream; write each chunk through the priority gate.
pub struct ArtifactWriter {
    connection: MeshConnection,
    header: crate::framing::ArtifactHeader,
    remaining: u64,
    digest: ring::digest::Context,
    staged: tokio::fs::File,
}
#[path = "transport_artifact.rs"]
mod transport_artifact;
/// A multiplexed connection with one owner for the Yamux state machine.
#[derive(Clone)]
pub struct MeshConnection {
    connection_id: uuid::Uuid,
    opens: mpsc::Sender<OpenReply>,
    inbound: Arc<tokio::sync::Mutex<Option<mpsc::Receiver<InboundStream>>>>,
    phase: Arc<RwLock<ConnPhase>>,
    peer: TailcatPeerId,
    store: HandshakeStore,
    role: NodeRole,
    limits: MeshLimits,
    budget: StreamBudget,
    gate: PriorityGate,
}
impl MeshConnection {
    fn from_stream<T>(
        stream: T,
        role: NodeRole,
        peer: TailcatPeerId,
        store: HandshakeStore,
        limits: MeshLimits,
    ) -> io::Result<Self>
    where
        T: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        limits.validate()?;
        let mode = if role == NodeRole::Main {
            yamux::Mode::Client
        } else {
            yamux::Mode::Server
        };
        let mut connection =
            yamux::Connection::new(stream.compat(), yamux::Config::default(), mode);
        let (opens, mut open_rx) = mpsc::channel::<OpenReply>(256);
        let (in_tx, inbound) = mpsc::channel(256);
        let budget = StreamBudget::new(limits.clone());
        let driver_budget = budget.clone();
        tokio::spawn(async move {
            let mut pending: Option<OpenReply> = None;
            let mut classifiers: std::collections::VecDeque<tokio::task::JoinHandle<()>> =
                std::collections::VecDeque::new();
            loop {
                let event = poll_fn(|cx| {
                    if let Some(request) = pending.as_mut()
                        && request.poll_closed(cx).is_ready()
                    {
                        pending = None;
                    }
                    if pending.is_none() {
                        match open_rx.poll_recv(cx) {
                            Poll::Ready(Some(req)) => pending = Some(req),
                            Poll::Ready(None) => return Poll::Ready(None),
                            Poll::Pending => {}
                        }
                    }
                    if pending.is_some()
                        && let Poll::Ready(result) = connection.poll_new_outbound(cx)
                    {
                        return Poll::Ready(Some((true, result.map(Some))));
                    }
                    match connection.poll_next_inbound(cx) {
                        Poll::Ready(Some(result)) => Poll::Ready(Some((false, result.map(Some)))),
                        Poll::Ready(None) => Poll::Ready(None),
                        Poll::Pending => Poll::Pending,
                    }
                })
                .await;
                match event {
                    Some((true, result)) => {
                        if let Some(reply) = pending.take() {
                            let _ = reply.send(
                                result
                                    .map(|s| s.expect("outbound stream").compat())
                                    .map_err(io::Error::other),
                            );
                        }
                    }
                    Some((false, Ok(Some(stream)))) => {
                        let mut stream = stream.compat();
                        let mut tag = [0u8; 1];
                        let mut buf = tokio::io::ReadBuf::new(&mut tag);
                        let read = poll_fn(|cx| {
                            Poll::Ready(std::pin::Pin::new(&mut stream).poll_read(cx, &mut buf))
                        })
                        .await;
                        match read {
                            Poll::Ready(Ok(())) => {
                                if buf.filled().len() == 1 {
                                    let class = match tag[0] {
                                        1 => Some(StreamClass::Control),
                                        2 => Some(StreamClass::Task),
                                        3 => Some(StreamClass::Artifact),
                                        _ => None,
                                    };
                                    if let Some(class) = class
                                        && let Some(permit) = driver_budget.try_acquire(class)
                                    {
                                        let _ = in_tx.try_send((stream, class, permit));
                                    }
                                }
                                continue;
                            }
                            Poll::Ready(Err(_)) => continue,
                            Poll::Pending => {}
                        }
                        classifiers.retain(|task| !task.is_finished());
                        let permit = match driver_budget.try_acquire_open() {
                            Some(permit) => Some(permit),
                            None => {
                                if let Some(oldest) = classifiers.pop_front() {
                                    oldest.abort();
                                    let _ = oldest.await;
                                }
                                driver_budget.try_acquire_open()
                            }
                        };
                        if let Some(mut permit) = permit {
                            let sender = in_tx.clone();
                            classifiers.push_back(tokio::spawn(async move {
                                let mut stream = stream;
                                if let Ok(Ok(class)) = tokio::time::timeout(
                                    Duration::from_secs(5),
                                    read_class_tag(&mut stream),
                                )
                                .await
                                    && permit.classify(class)
                                {
                                    let _ = sender.try_send((stream, class, permit));
                                }
                            }));
                            tokio::task::yield_now().await;
                        }
                    }
                    _ => break,
                }
            }
            for task in classifiers {
                task.abort();
                let _ = task.await;
            }
        });
        Ok(Self {
            connection_id: uuid::Uuid::now_v7(),
            opens,
            inbound: Arc::new(tokio::sync::Mutex::new(Some(inbound))),
            phase: Arc::new(RwLock::new(ConnPhase::Unauthenticated)),
            peer,
            store,
            role,
            budget,
            gate: PriorityGate::new(&limits),
            limits,
        })
    }
    /// Connect as Main after resolving the remote identity.
    pub async fn dial(
        addr: SocketAddr,
        resolver: &dyn PeerIdentityResolver,
        store: HandshakeStore,
        limits: MeshLimits,
    ) -> io::Result<Self> {
        let stream = tokio::time::timeout(Duration::from_secs(10), TcpStream::connect(addr))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "mesh dial timeout"))??;
        let peer = resolver.resolve(addr).await.map_err(io::Error::other)?;
        if !store.is_enrolled(&peer).map_err(io::Error::other)? {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "peer not enrolled",
            ));
        }
        Self::from_stream(stream, NodeRole::Main, peer, store, limits)
    }
    /// Admit and authenticate the peer before creating Yamux state.
    pub async fn accept(
        listener: &TcpListener,
        policy: ListenPolicy,
        resolver: &dyn PeerIdentityResolver,
        store: HandshakeStore,
        limits: MeshLimits,
    ) -> io::Result<Self> {
        let (stream, addr) = listener.accept().await?;
        policy.admit_source(addr).map_err(io::Error::other)?;
        let peer = resolver.resolve(addr).await.map_err(io::Error::other)?;
        if !store.is_enrolled(&peer).map_err(io::Error::other)? {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "peer not enrolled",
            ));
        }
        Self::from_stream(stream, NodeRole::Sub, peer, store, limits)
    }
    /// Open a tagged stream for lower-level protocol operations.
    pub async fn open_stream(&self, class: StreamClass) -> io::Result<MeshStream> {
        let (tx, rx) = oneshot::channel();
        self.opens
            .send(tx)
            .await
            .map_err(|_| io::Error::other("connection closed"))?;
        let mut stream = rx
            .await
            .map_err(|_| io::Error::other("connection closed"))??;
        write_class_tag(&mut stream, class).await?;
        Ok(stream)
    }
    /// Number of inbound streams rejected by the configured budget.
    pub fn rejected_streams(&self) -> usize {
        self.budget.rejected()
    }
    async fn write_scheduled(
        &self,
        stream: &mut MeshStream,
        class: StreamClass,
        bytes: &[u8],
    ) -> io::Result<()> {
        let deadline = tokio::time::Instant::now() + self.limits.control_write_timeout;
        tokio::time::timeout_at(deadline, async {
            if class == StreamClass::Control {
                let _permit = self.gate.control().await?;
                write_frame(stream, bytes, deadline).await
            } else {
                let len = u32::try_from(bytes.len()).map_err(io::Error::other)?;
                if len == 0 || len > self.limits.max_frame_bytes {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid frame length",
                    ));
                }
                stream.write_u32(len).await?;
                for chunk in bytes.chunks(64 * 1024) {
                    let _permit = self.gate.data().await?;
                    stream.write_all(chunk).await?;
                }
                Ok(())
            }
        })
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "write deadline exceeded"))?
    }
    /// Send one request and receive one response.
    pub async fn request(&self, method: WireMethod, params: Value) -> io::Result<Value> {
        let future = async {
            let class = rpc::method_stream_class(method);
            let mut stream = self.open_stream(class).await?;
            let message = rpc::Request {
                jsonrpc: "2.0".into(),
                id: 1,
                method: method.as_str().into(),
                params,
            };
            let frame = encode_request(message)?;
            self.write_scheduled(&mut stream, class, &frame).await?;
            let response = read_frame(
                &mut stream,
                &self.limits,
                tokio::time::Instant::now() + self.limits.handler_timeout,
            )
            .await?;
            match rpc::parse_message(&response)
                .map_err(|e| io::Error::other(format!("RPC error: {e:?}")))?
            {
                rpc::Message::Response(response) if response.id == 1 => match response.body {
                    ResponseBody::Result { result } => {
                        if method == WireMethod::AgentHello {
                            let hello: rpc::HelloResult =
                                serde_json::from_value(result.clone()).map_err(io::Error::other)?;
                            let mut phase = self.phase.write().await;
                            match self.store.validate_result(&phase, &self.peer, &hello) {
                                Ok(ready) => *phase = ready,
                                Err(error) => {
                                    *phase = ConnPhase::Closed;
                                    return Err(io::Error::other(error));
                                }
                            }
                        }
                        Ok(result)
                    }
                    ResponseBody::Error { error } => {
                        if method == WireMethod::AgentHello {
                            *self.phase.write().await = ConnPhase::Closed;
                        }
                        Err(io::Error::other(error.message))
                    }
                },
                _ => Err(io::Error::other("invalid response")),
            }
        };
        tokio::time::timeout(self.limits.handler_timeout, future)
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "request deadline exceeded"))?
    }
    /// Send a notification without a response.
    pub async fn notify(&self, method: WireMethod, params: Value) -> io::Result<()> {
        tokio::time::timeout(self.limits.control_write_timeout, async {
            let class = rpc::method_stream_class(method);
            let mut stream = self.open_stream(class).await?;
            let frame = encode_notification(rpc::Notification {
                jsonrpc: "2.0".into(),
                method: method.as_str().into(),
                params,
            })?;
            self.write_scheduled(&mut stream, class, &frame).await?;
            stream.shutdown().await
        })
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "notification timed out"))?
    }
    /// Open a raw artifact stream and send its header.
    pub async fn open_artifact(
        &self,
        header: &crate::framing::ArtifactHeader,
    ) -> io::Result<ArtifactWriter> {
        if header.byte_len > self.limits.max_artifact_bytes
            || (header.purpose == crate::framing::ArtifactPurpose::Bundle
                && header.byte_len > self.limits.max_bundle_bytes)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "artifact exceeds size limit",
            ));
        }
        crate::framing::validate_digest(&header.sha256)?;
        Ok(ArtifactWriter {
            connection: self.clone(),
            header: header.clone(),
            remaining: header.byte_len,
            digest: ring::digest::Context::new(&ring::digest::SHA256),
            staged: tokio::fs::File::from_std(
                tokio::task::spawn_blocking(tempfile::tempfile)
                    .await
                    .map_err(io::Error::other)??,
            ),
        })
    }
    /// Start processing inbound streams using the supplied handler.
    pub async fn serve_inbound(&self, handler: Arc<dyn InboundHandler>) -> io::Result<()> {
        let mut rx = self
            .inbound
            .lock()
            .await
            .take()
            .ok_or_else(|| io::Error::other("inbound already served"))?;
        while let Some((stream, class, permit)) = rx.recv().await {
            let conn = self.clone();
            let handler = handler.clone();
            tokio::spawn(async move {
                let _ = conn.handle_stream(stream, class, permit, handler).await;
            });
        }
        Ok(())
    }
    async fn reject_request(
        &self,
        stream: &mut MeshStream,
        class: StreamClass,
        id: Option<u64>,
        code: rpc::ErrorCode,
    ) -> io::Result<()> {
        if let Some(id) = id {
            let response = rpc::Response {
                jsonrpc: "2.0".into(),
                id,
                body: ResponseBody::Error {
                    error: RpcError {
                        code: code.as_i64(),
                        message: format!("{code:?}"),
                        data: None,
                    },
                },
            };
            let bytes = encode_response(response)?;
            self.write_scheduled(stream, class, &bytes).await?;
        }
        stream.shutdown().await
    }
    async fn handle_stream(
        &self,
        mut stream: MeshStream,
        class: StreamClass,
        _permit: StreamPermit,
        handler: Arc<dyn InboundHandler>,
    ) -> io::Result<()> {
        let frame = read_frame(
            &mut stream,
            &self.limits,
            tokio::time::Instant::now() + self.limits.handler_timeout,
        )
        .await?;
        if class == StreamClass::Artifact {
            let phase = self.phase.read().await.clone();
            let (env, bot, epoch) = match &phase {
                ConnPhase::Ready {
                    version: 2,
                    peer_env,
                    peer_bot,
                    peer_epoch,
                } => (peer_env, peer_bot, peer_epoch),
                _ => {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "session not ready",
                    ));
                }
            };
            let binding = self
                .store
                .binding(env)
                .map_err(io::Error::other)?
                .ok_or_else(|| {
                    io::Error::new(io::ErrorKind::PermissionDenied, "peer not enrolled")
                })?;
            let header: crate::framing::ArtifactHeader = serde_json::from_slice(&frame)
                .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
            let method = match header.purpose {
                crate::framing::ArtifactPurpose::Bundle => WireMethod::WorkflowBundlePush,
                crate::framing::ArtifactPurpose::Workspace => WireMethod::DroneDelegate,
                crate::framing::ArtifactPurpose::Patch if self.role == NodeRole::Sub => {
                    WireMethod::DroneDelegate
                }
                crate::framing::ArtifactPurpose::Output
                | crate::framing::ArtifactPurpose::Patch => WireMethod::DroneResult,
            };
            if binding.active_bot.as_ref() != Some(bot) || binding.known_epoch != *epoch {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "stale session",
                ));
            }
            let sender_role = if self.role == NodeRole::Main {
                NodeRole::Sub
            } else {
                NodeRole::Main
            };
            check_mesh_v2_ingress(&MeshIngress {
                peer_authenticated: true,
                session_ready: true,
                negotiated_v2: true,
                sender_role,
                receiver_role: self.role,
                method,
                // The artifact payload accompanies this method; its policy class is
                // the class of the corresponding RPC, while its wire tag is Artifact.
                stream_class: rpc::method_stream_class(method),
                hop_count: 0,
                msg_epoch: *epoch,
                known_epoch: binding.known_epoch,
            })
            .map_err(|e| io::Error::other(format!("ingress rejected: {e:?}")))?;
            let acknowledge = matches!(
                header.purpose,
                crate::framing::ArtifactPurpose::Bundle
                    | crate::framing::ArtifactPurpose::Workspace
                    | crate::framing::ArtifactPurpose::Patch
            );
            let params = serde_json::to_value(header).map_err(io::Error::other)?;
            let (reader, mut writer) = tokio::io::split(stream);
            let ctx = InboundCtx {
                connection_id: self.connection_id,
                session: phase,
                class,
                method,
                params,
                artifact: Some(reader),
            };
            let result = tokio::time::timeout(self.limits.handler_timeout, handler.handle(ctx))
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "handler deadline exceeded"))?
                .map(|_| ())
                .map_err(|error| io::Error::other(error.message));
            if acknowledge {
                writer.write_all(&[u8::from(result.is_ok())]).await?;
                writer.shutdown().await?;
            }
            return result;
        }
        let msg = rpc::parse_message(&frame)
            .map_err(|e| io::Error::other(format!("invalid RPC: {e:?}")))?;
        let (id, name, params) = match msg {
            rpc::Message::Request(r) => (Some(r.id), r.method, r.params),
            rpc::Message::Notification(n) => (None, n.method, n.params),
            _ => return Err(io::Error::other("unexpected response")),
        };
        let method: WireMethod = match name.parse() {
            Ok(method) => method,
            Err(error) => return self.reject_request(&mut stream, class, id, error).await,
        };
        let phase = self.phase.read().await.clone();
        let env = match &phase {
            ConnPhase::Ready { peer_env, .. } => peer_env.as_str(),
            _ => params.get("env_id").and_then(Value::as_str).unwrap_or(""),
        };
        let binding = match self.store.binding(env) {
            Ok(binding) => binding,
            Err(_) => {
                return self
                    .reject_request(&mut stream, class, id, rpc::ErrorCode::InternalError)
                    .await;
            }
        }
        .unwrap_or(crate::ingress::PeerBinding {
            env_id: env.into(),
            active_bot: None,
            known_epoch: 0,
        });
        let dispatch = dispatch_rpc(
            self.limits.max_frame_bytes.into(),
            &binding,
            &phase,
            class,
            frame.len() as u64,
            method,
        );
        if let Some(mut error) = dispatch.error_code() {
            if error == rpc::ErrorCode::StaleSession
                && matches!(&phase, ConnPhase::Ready { peer_epoch, .. } if *peer_epoch != binding.known_epoch)
            {
                error = rpc::ErrorCode::StaleEpoch;
            }
            return self.reject_request(&mut stream, class, id, error).await;
        }
        if method != WireMethod::AgentHello {
            let epoch = params
                .get("epoch")
                .and_then(Value::as_u64)
                .unwrap_or(u64::MAX);
            let sender_role = if self.role == NodeRole::Main {
                NodeRole::Sub
            } else {
                NodeRole::Main
            };
            let ingress = check_mesh_v2_ingress(&MeshIngress {
                peer_authenticated: true,
                session_ready: matches!(phase, ConnPhase::Ready { .. }),
                negotiated_v2: matches!(phase, ConnPhase::Ready { version: 2, .. }),
                sender_role,
                receiver_role: self.role,
                method,
                stream_class: class,
                hop_count: params.get("hop_count").and_then(Value::as_u64).unwrap_or(0),
                msg_epoch: epoch,
                known_epoch: binding.known_epoch,
            });
            if let Err(error) = ingress {
                return self
                    .reject_request(&mut stream, class, id, error.error_code())
                    .await;
            }
        }
        let result = if method == WireMethod::AgentHello {
            let hello: rpc::HelloParams = match serde_json::from_value(params) {
                Ok(hello) => hello,
                Err(_) => {
                    return self
                        .reject_request(&mut stream, class, id, rpc::ErrorCode::InvalidParams)
                        .await;
                }
            };
            let mut live_phase = self.phase.write().await;
            match self.store.handle_hello(&live_phase, &self.peer, &hello) {
                Ok((new_phase, reply)) => {
                    *live_phase = new_phase;
                    Ok(serde_json::to_value(reply).map_err(io::Error::other)?)
                }
                Err(error) => {
                    *live_phase = ConnPhase::Closed;
                    let code = match error {
                        crate::handshake::HandshakeError::AuthRequired => {
                            rpc::ErrorCode::AuthRequired
                        }
                        crate::handshake::HandshakeError::StaleEpoch => rpc::ErrorCode::StaleEpoch,
                        crate::handshake::HandshakeError::ConflictingBotAtEpoch => {
                            rpc::ErrorCode::ConflictingBotAtEpoch
                        }
                        crate::handshake::HandshakeError::UnsupportedVersion => {
                            rpc::ErrorCode::UnsupportedVersion
                        }
                        crate::handshake::HandshakeError::RoleForbidden => {
                            rpc::ErrorCode::RoleForbidden
                        }
                        crate::handshake::HandshakeError::Storage(_)
                        | crate::handshake::HandshakeError::Database(_)
                        | crate::handshake::HandshakeError::Lock(_)
                        | crate::handshake::HandshakeError::InvalidState => {
                            rpc::ErrorCode::InternalError
                        }
                        _ => rpc::ErrorCode::PreReady,
                    };
                    Err(RpcError {
                        code: code.as_i64(),
                        message: error.to_string(),
                        data: None,
                    })
                }
            }
        } else {
            let ctx = InboundCtx {
                connection_id: self.connection_id,
                session: phase,
                class,
                method,
                params,
                artifact: None,
            };
            match tokio::time::timeout(self.limits.handler_timeout, handler.handle(ctx)).await {
                Ok(result) => result,
                Err(_) => Err(RpcError {
                    code: rpc::ErrorCode::InternalError.as_i64(),
                    message: "handler deadline exceeded".into(),
                    data: None,
                }),
            }
        };
        if let Some(id) = id {
            let body = match result {
                Ok(result) => ResponseBody::Result { result },
                Err(error) => ResponseBody::Error { error },
            };
            let response = rpc::Response {
                jsonrpc: "2.0".into(),
                id,
                body,
            };
            let bytes = encode_response(response)?;
            self.write_scheduled(&mut stream, class, &bytes).await?;
        }
        stream.shutdown().await
    }
}
#[cfg(test)]
#[path = "transport_driver_tests.rs"]
mod driver_tests;

#[cfg(test)]
mod json_order_tests {
    use super::*;

    #[test]
    fn rpc_embedded_values_use_feature_off_bytes() {
        let value: Value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        let request = rpc::Request {
            jsonrpc: "2.0".into(),
            id: 1,
            method: "m".into(),
            params: value.clone(),
        };
        assert_eq!(
            encode_request(request).unwrap(),
            br#"{"jsonrpc":"2.0","id":1,"method":"m","params":{"a":0,"z":{"a":2,"z":1}}}"#
        );
        let notification = rpc::Notification {
            jsonrpc: "2.0".into(),
            method: "m".into(),
            params: value.clone(),
        };
        assert_eq!(
            encode_notification(notification).unwrap(),
            br#"{"jsonrpc":"2.0","method":"m","params":{"a":0,"z":{"a":2,"z":1}}}"#
        );
        let response = rpc::Response {
            jsonrpc: "2.0".into(),
            id: 1,
            body: ResponseBody::Result {
                result: value.clone(),
            },
        };
        assert_eq!(
            encode_response(response).unwrap(),
            br#"{"jsonrpc":"2.0","id":1,"result":{"a":0,"z":{"a":2,"z":1}}}"#
        );
        let error = RpcError {
            code: -1,
            message: "error".into(),
            data: Some(value),
        };
        let response = rpc::Response {
            jsonrpc: "2.0".into(),
            id: 1,
            body: ResponseBody::Error { error },
        };
        assert_eq!(encode_response(response).unwrap(), br#"{"jsonrpc":"2.0","id":1,"error":{"code":-1,"message":"error","data":{"a":0,"z":{"a":2,"z":1}}}}"#);
    }
}
