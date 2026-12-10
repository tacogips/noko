//! Node lifecycle and authenticated peer connections.
use crate::{
    framing::MeshLimits,
    handshake::{HandshakeStore, NodeEpochGuard, start_node_epoch},
    heartbeat::{HeartbeatState, PeerHealth, Thresholds},
    identity::{BoxFuture, ListenPolicy, PeerIdentityResolver},
    rpc::{ErrorCode, HelloParams, NodeRole, RpcError, WireMethod},
    transport::{InboundCtx, InboundHandler, MeshConnection},
};
use std::{
    collections::BTreeMap, future::Future, io, net::SocketAddr, path::PathBuf, sync::Arc,
    time::Duration,
};
mod artifact_wait;
#[path = "node_sub_events.rs"]
mod sub_events;

use tokio::{
    net::TcpListener,
    sync::{Mutex, RwLock, watch},
    task::JoinSet,
};

/// An enrolled remote Sub and its dial address.
#[derive(Debug, Clone)]
pub struct NodePeer {
    pub env_id: String,
    pub address: SocketAddr,
}
/// Configuration for a node process.
#[derive(Debug, Clone)]
pub struct NodeConfig {
    pub app_root: PathBuf,
    pub env_id: String,
    pub role: NodeRole,
    pub listen: Option<SocketAddr>,
    pub peers: Vec<NodePeer>,
}
/// A running node owns its epoch lock until dropped.
type SubOutboxConfig = (Arc<Mutex<crate::outbox::Outbox>>, Arc<dyn SubOutboxFactory>);
pub struct NodeBot {
    config: NodeConfig,
    policy: ListenPolicy,
    resolver: Arc<dyn PeerIdentityResolver>,
    handler: Arc<dyn InboundHandler>,
    store: HandshakeStore,
    guard: NodeEpochGuard,
    sessions: Arc<RwLock<BTreeMap<String, MeshConnection>>>,
    telemetry: Arc<RwLock<BTreeMap<String, serde_json::Value>>>,
    telemetry_source: Option<Arc<dyn TelemetrySource>>,
    sub_outbox: Option<SubOutboxConfig>,
    main_lifecycle: Option<Arc<dyn MainNodeLifecycle>>,
    sub_executor: Option<Arc<crate::delegate_sub::SubExecutor>>,
    sub_progress: Option<Arc<sub_events::SessionProgress>>,
}
/// Build a node and acquire its persistent epoch lock before starting any network activity.
///
/// The specification sketches a launcher argument here. This lower-level builder
/// instead accepts an inbound handler so both roles and custom routers share the
/// lifecycle; `build_sub_node` accepts the launcher and composes Sub handlers.
pub fn build_node(
    config: NodeConfig,
    policy: ListenPolicy,
    resolver: Arc<dyn PeerIdentityResolver>,
    handler: Arc<dyn InboundHandler>,
) -> io::Result<NodeBot> {
    if config.role == NodeRole::Sub {
        let listen = config.listen.ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidInput, "Sub requires a listen address")
        })?;
        policy
            .validate_listener(listen)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    }
    let guard = start_node_epoch(&config.app_root).map_err(io::Error::other)?;
    let store = HandshakeStore::open(&config.app_root, config.role, &config.env_id)
        .map_err(io::Error::other)?;
    Ok(NodeBot {
        config,
        policy,
        resolver,
        handler,
        store,
        guard,
        sessions: Arc::new(RwLock::new(BTreeMap::new())),
        telemetry: Arc::new(RwLock::new(BTreeMap::new())),
        telemetry_source: None,
        sub_outbox: None,
        main_lifecycle: None,
        sub_executor: None,
        sub_progress: None,
    })
}
struct Router(Arc<dyn InboundHandler>);
/// Creates a delivery adapter for an authenticated Sub connection.
pub trait SubOutboxFactory: Send + Sync {
    fn create(
        &self,
        connection: MeshConnection,
    ) -> io::Result<Arc<dyn crate::delegate_sub::SubOutboxTransport>>;
}

/// Receives authenticated Main session and liveness changes.
pub trait MainNodeLifecycle: Send + Sync {
    /// Restore pending lifecycle work before connections are started.
    fn startup(&self) {}
    fn connected(
        &self,
        node: &str,
        connection: MeshConnection,
        telemetry: Option<crate::rpc::NodeTelemetry>,
    );
    fn offline(&self, node: &str);
    fn tick(&self, node: &str);
    fn disconnected(&self, node: &str);
}

type StagedResultArtifacts = BTreeMap<
    (String, u64, String, u64, u8),
    (
        crate::framing::ArtifactHeader,
        Vec<u8>,
        tokio::time::Instant,
    ),
>;

/// Routes authenticated remote progress and escalations to a Main delegator.
/// The receiver belongs to the bot host, which delivers signals to its supervisor.
pub struct MainDelegateAdapter {
    pub delegator: Arc<crate::delegate_main::MainDelegator>,
    pub builder: Arc<dyn DelegateRequestBuilder>,
    pub handshake: HandshakeStore,
    pub drones: std::sync::Mutex<noko_orchestrator::state::DroneStore>,
    pub epoch: u64,
    pub signals: tokio::sync::mpsc::UnboundedSender<crate::delegate_main::HealthSignal>,
    /// Main output store used to commit authenticated results.
    pub outputs: tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>,
    /// Bounded, independently keyed artifacts awaiting their result requests.
    pub result_artifacts: tokio::sync::Mutex<StagedResultArtifacts>,
}

impl MainDelegateAdapter {
    fn replay_escalations(&self) {
        if let Ok(store) = self.drones.lock() {
            self.emit(self.delegator.replay_node_escalations(&store));
        }
    }

    fn mark_offline(&self, node: &str) {
        if let Ok(signals) = self.delegator.node_offline(node, now_ms()) {
            for signal in signals {
                if !matches!(
                    &signal.2,
                    noko_orchestrator::launcher::DroneSignal::Escalation {
                        kind: noko_orchestrator::state::EscalationKind::NodeDisconnected { .. },
                        ..
                    }
                ) {
                    let _ = self.signals.send(signal);
                }
            }
        }
        self.replay_escalations();
    }

    fn emit(
        &self,
        signals: Result<
            Vec<crate::delegate_main::HealthSignal>,
            noko_orchestrator::launcher::RemoteError,
        >,
    ) {
        if let Ok(signals) = signals {
            for signal in signals {
                let _ = self.signals.send(signal);
            }
        }
    }
}

fn now_ms() -> i64 {
    let millis = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    i64::try_from(millis).unwrap_or(i64::MAX)
}

impl MainNodeLifecycle for MainDelegateAdapter {
    fn startup(&self) {
        self.replay_escalations();
    }
    fn connected(
        &self,
        node: &str,
        connection: MeshConnection,
        telemetry: Option<crate::rpc::NodeTelemetry>,
    ) {
        self.replay_escalations();
        let session = Arc::new(MeshMainSession::new(
            connection,
            self.epoch,
            self.builder.clone(),
        ));
        if self.delegator.set_session(node.to_owned(), session).is_ok() {
            let _ = self.delegator.node_connection_restored(node);
            if let Some(snapshot) = telemetry {
                self.emit(
                    self.delegator
                        .node_reconnected(node, &snapshot.active_tasks),
                );
            }
        }
    }
    fn offline(&self, node: &str) {
        self.mark_offline(node);
    }
    fn tick(&self, node: &str) {
        self.replay_escalations();
        self.emit(self.delegator.node_grace_expired(node, now_ms()));
    }
    fn disconnected(&self, node: &str) {
        let _ = self.delegator.remove_session(node);
        self.mark_offline(node);
    }
}

impl InboundHandler for MainDelegateAdapter {
    fn handle(&self, mut ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
        Box::pin(async move {
            let invalid = || RpcError {
                code: ErrorCode::InvalidParams.as_i64(),
                message: "invalid delegation message".into(),
                data: None,
            };
            let (peer, epoch) = match &ctx.session {
                crate::ingress::ConnPhase::Ready {
                    peer_env,
                    peer_epoch,
                    ..
                } => (peer_env, *peer_epoch),
                _ => return Err(invalid()),
            };
            let binding = self
                .handshake
                .binding(peer)
                .map_err(|_| invalid())?
                .ok_or_else(invalid)?;
            if !matches!(&ctx.session, crate::ingress::ConnPhase::Ready { version: 2, peer_bot, peer_epoch, .. }
                if binding.active_bot.as_ref() == Some(peer_bot) && binding.known_epoch == *peer_epoch)
            {
                return Err(invalid());
            }
            if let Some(mut artifact) = ctx.artifact.take() {
                use tokio::io::AsyncReadExt;
                let header: crate::framing::ArtifactHeader =
                    serde_json::from_value(ctx.params).map_err(|_| invalid())?;
                if ctx.method != WireMethod::DroneResult
                    || !matches!(
                        header.purpose,
                        crate::framing::ArtifactPurpose::Output
                            | crate::framing::ArtifactPurpose::Patch
                    )
                    || header.byte_len > MeshLimits::default().max_artifact_bytes
                {
                    return Err(invalid());
                }
                let mut staged = self.result_artifacts.lock().await;
                staged.retain(|_, (_, _, received)| received.elapsed() < Duration::from_secs(300));
                let key = (
                    peer.clone(),
                    epoch,
                    header.task_id.clone(),
                    header.attempt_id,
                    u8::from(header.purpose == crate::framing::ArtifactPurpose::Patch),
                );
                let total: u64 = staged
                    .values()
                    .map(|(_, bytes, _)| bytes.len() as u64)
                    .sum();
                let old = staged
                    .get(&key)
                    .map_or(0, |(_, bytes, _)| bytes.len() as u64);
                if (!staged.contains_key(&key) && staged.len() >= 64)
                    || total.saturating_sub(old).saturating_add(header.byte_len)
                        > MeshLimits::default().max_artifact_bytes
                {
                    return Err(invalid());
                }
                let capacity = usize::try_from(header.byte_len).map_err(|_| invalid())?;
                let mut bytes = vec![0; capacity];
                tokio::time::timeout(MeshLimits::default().handler_timeout, async {
                    artifact.read_exact(&mut bytes).await?;
                    let mut extra = [0_u8; 1];
                    if artifact.read(&mut extra).await? != 0 {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "trailing artifact bytes",
                        ));
                    }
                    Ok::<_, io::Error>(())
                })
                .await
                .map_err(|_| invalid())?
                .map_err(|_| invalid())?;
                let mut verification_header = header.clone();
                verification_header.purpose = crate::framing::ArtifactPurpose::Output;
                crate::delegate_main::verify_result_artifact(
                    &verification_header,
                    &header.task_id,
                    header.attempt_id,
                    &bytes,
                )
                .map_err(|_| invalid())?;
                staged.insert(key, (header, bytes, tokio::time::Instant::now()));
                return Ok(serde_json::json!({}));
            }
            let ingress = crate::ingress::MeshIngress {
                peer_authenticated: true,
                session_ready: true,
                negotiated_v2: true,
                sender_role: NodeRole::Sub,
                receiver_role: NodeRole::Main,
                method: ctx.method,
                stream_class: ctx.class,
                hop_count: 0,
                msg_epoch: epoch,
                known_epoch: binding.known_epoch,
            };
            let session = crate::delegate_main::InboundSession {
                ingress: &ingress,
                phase: &ctx.session,
                binding: &binding,
            };
            match ctx.method {
                WireMethod::DroneProgress => {
                    let msg = serde_json::from_value(ctx.params).map_err(|_| invalid())?;
                    let signal = self
                        .delegator
                        .inbound_progress(&session, &msg)
                        .map_err(|_| invalid())?;
                    self.signals
                        .send((
                            signal.0,
                            signal.1,
                            noko_orchestrator::launcher::DroneSignal::Event(
                                noko_orchestrator::state::DroneEvent::FirstProgress,
                            ),
                        ))
                        .map_err(|_| invalid())?;
                    self.signals.send(signal).map_err(|_| invalid())?;
                    Ok(serde_json::json!({}))
                }
                WireMethod::DroneEscalate => {
                    let msg: crate::rpc::EscalateParams =
                        serde_json::from_value(ctx.params).map_err(|_| invalid())?;
                    let store = self.drones.lock().map_err(|_| invalid())?;
                    let (result, notify) = self
                        .delegator
                        .inbound_escalation(&session, &msg, &store)
                        .map_err(|_| invalid())?;
                    if notify {
                        let task: crate::ids::MeshTaskId =
                            msg.task_id.parse().map_err(|_| invalid())?;
                        let attempt = msg.attempt_id.try_into().map_err(|_| invalid())?;
                        let request_id = msg.request_id.parse().map_err(|_| invalid())?;
                        let persisted = store
                            .get_escalation(task.drone, attempt, &request_id)
                            .map_err(|_| invalid())?
                            .ok_or_else(invalid)?;
                        let signal = noko_orchestrator::launcher::DroneSignal::Escalation {
                            request_id,
                            kind: persisted.kind,
                        };
                        self.signals
                            .send((task.drone, attempt, signal))
                            .map_err(|_| invalid())?;
                    }
                    serde_json::to_value(result).map_err(|_| invalid())
                }
                WireMethod::DroneResult => {
                    let msg: crate::rpc::ResultParams =
                        serde_json::from_value(ctx.params).map_err(|_| invalid())?;
                    if msg.task_id != msg.output.task_id || msg.attempt_id != msg.output.attempt_id
                    {
                        return Err(invalid());
                    }
                    let task: crate::ids::MeshTaskId =
                        msg.task_id.parse().map_err(|_| invalid())?;
                    let attempt = msg.attempt_id.try_into().map_err(|_| invalid())?;
                    let record = self
                        .drones
                        .lock()
                        .map_err(|_| invalid())?
                        .get(task.drone)
                        .map_err(|_| invalid())?
                        .ok_or_else(invalid)?;
                    if record.attempt != attempt {
                        return Err(invalid());
                    }
                    let status: noko_orchestrator::receipt::DroneTerminalStatus =
                        serde_json::from_value(serde_json::Value::String(msg.receipt.status))
                            .map_err(|_| invalid())?;
                    let receipt = noko_orchestrator::receipt::DroneCompletionReceipt {
                        drone_id: task.drone,
                        topic: record.topic.clone(),
                        status,
                        exit_code: msg.receipt.exit_code,
                        steps_completed: msg
                            .receipt
                            .steps_completed
                            .try_into()
                            .map_err(|_| invalid())?,
                        artifact_count: msg
                            .receipt
                            .artifact_count
                            .try_into()
                            .map_err(|_| invalid())?,
                        output_ref: uuid::Uuid::nil().try_into().map_err(|_| invalid())?,
                    };
                    let key = (peer.clone(), epoch, msg.task_id.clone(), msg.attempt_id, 0);
                    let patch_key = (peer.clone(), epoch, msg.task_id.clone(), msg.attempt_id, 1);
                    let mut staged = artifact_wait::wait_for_output(&self.result_artifacts, &key)
                        .await
                        .ok_or_else(invalid)?;
                    let patch_path = if let Some(expected) = &msg.patch {
                        let (header, bytes, _) = staged.get(&patch_key).ok_or_else(invalid)?;
                        if header != expected {
                            return Err(invalid());
                        }
                        Some(
                            self.delegator
                                .stage_result_patch(bytes)
                                .map_err(|_| invalid())?,
                        )
                    } else {
                        None
                    };
                    let (header, bytes, _) = staged.get(&key).ok_or_else(invalid)?;
                    if header != &msg.output {
                        return Err(invalid());
                    }
                    let ack = self
                        .delegator
                        .commit_result(
                            &session,
                            msg.epoch,
                            patch_path.as_deref(),
                            header,
                            bytes,
                            &record.topic,
                            receipt,
                            &mut *self.outputs.lock().await,
                        )
                        .await;
                    if let Some(path) = &patch_path {
                        let _ = std::fs::remove_file(path);
                    }
                    let ack = ack.map_err(|_| invalid())?;
                    let event = match status {
                        noko_orchestrator::receipt::DroneTerminalStatus::Completed => {
                            noko_orchestrator::state::DroneEvent::CompleteOk
                        }
                        noko_orchestrator::receipt::DroneTerminalStatus::Cancelled => {
                            noko_orchestrator::state::DroneEvent::CancelTeardownConfirmed
                        }
                        _ => noko_orchestrator::state::DroneEvent::FailError,
                    };
                    self.signals
                        .send((
                            task.drone,
                            attempt,
                            noko_orchestrator::launcher::DroneSignal::Event(event),
                        ))
                        .map_err(|_| invalid())?;
                    staged.remove(&key);
                    if patch_path.is_some() {
                        staged.remove(&patch_key);
                    }
                    serde_json::to_value(ack).map_err(|_| invalid())
                }
                _ => Err(invalid()),
            }
        })
    }
}

struct SubRouter {
    inner: Arc<dyn InboundHandler>,
    peer: Arc<RwLock<Option<(String, uuid::Uuid)>>>,
    progress: Option<Arc<sub_events::SessionProgress>>,
    connection: MeshConnection,
    outbox: Option<SubOutboxConfig>,
}
impl InboundHandler for SubRouter {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
        Box::pin(async move {
            if let crate::ingress::ConnPhase::Ready { peer_env, .. } = &ctx.session {
                let mut peer = self.peer.write().await;
                if peer.is_none() {
                    *peer = Some((peer_env.clone(), ctx.connection_id));
                    drop(peer);
                    if let Some(progress) = &self.progress {
                        progress
                            .bind(peer_env, ctx.connection_id, self.connection.clone())
                            .await;
                    }
                    if let Some((outbox, _)) = &self.outbox {
                        let _ = outbox.lock().await.resume_target(peer_env, now_ms());
                    }
                }
            }
            self.inner.handle(ctx).await
        })
    }
}
struct MainRouter {
    inner: Arc<dyn InboundHandler>,
    app_root: PathBuf,
    telemetry: Arc<RwLock<BTreeMap<String, serde_json::Value>>>,
}

fn cache_telemetry(
    root: &std::path::Path,
    env: &str,
    epoch: u64,
    value: &serde_json::Value,
) -> io::Result<()> {
    let snapshot: crate::rpc::NodeTelemetry =
        serde_json::from_value(value.clone()).map_err(io::Error::other)?;
    if snapshot.node_id != env || snapshot.epoch != epoch || snapshot.role != NodeRole::Sub {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "telemetry identity mismatch",
        ));
    }
    let db = crate::db::open(&root.join("mesh/mesh.sqlite"), &noko_clock::SystemClock)
        .map_err(io::Error::other)?;
    let cache = crate::telemetry::TelemetryCache::new(db).map_err(io::Error::other)?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64;
    cache.put(env, &snapshot, now).map_err(io::Error::other)
}

impl InboundHandler for MainRouter {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
        Box::pin(async move {
            if ctx.method == WireMethod::NodeTelemetry
                && let crate::ingress::ConnPhase::Ready {
                    peer_env,
                    peer_epoch,
                    ..
                } = &ctx.session
            {
                cache_telemetry(&self.app_root, peer_env, *peer_epoch, &ctx.params).map_err(
                    |_| RpcError {
                        code: ErrorCode::InvalidParams.as_i64(),
                        message: "invalid telemetry".into(),
                        data: None,
                    },
                )?;
                self.telemetry
                    .write()
                    .await
                    .insert(peer_env.clone(), ctx.params);
                return Ok(serde_json::json!({}));
            }
            self.inner.handle(ctx).await
        })
    }
}
/// Dispatches bundle, delegation, and telemetry requests to their respective handlers.
pub struct NodeHandlers {
    pub bundle: Arc<dyn InboundHandler>,
    pub delegation: Arc<dyn InboundHandler>,
    pub telemetry: Arc<dyn InboundHandler>,
}

/// Dependencies needed to construct the built-in Sub delegation router.
pub struct SubNodeComponents {
    pub store: Arc<Mutex<crate::delegate_sub::SubTaskStore>>,
    pub outputs: Arc<Mutex<noko_orchestrator::output_ref::OutputStore>>,
    pub outbox: Arc<Mutex<crate::outbox::Outbox>>,
    pub quota: Arc<dyn crate::telemetry::QuotaProbe>,
    pub caps: crate::telemetry::CapabilityConfig,
    pub ceiling: noko_tasks::TopicSandboxCeiling,
    pub max_drones: u64,
    pub workspace: Arc<dyn crate::delegate_sub::WorkspaceImporter>,
    pub cache: Arc<crate::bundle::BundleCache>,
    pub redactor: Arc<noko_redact::Redactor>,
    pub progress: Option<Arc<dyn crate::delegate_sub::SubProgress>>,
    pub bundle: Arc<dyn InboundHandler>,
    pub telemetry: Arc<dyn InboundHandler>,
}

/// Build a Sub with a launcher and the standard delegation, bundle and telemetry routes.
pub fn build_sub_node(
    config: NodeConfig,
    policy: ListenPolicy,
    resolver: Arc<dyn PeerIdentityResolver>,
    launcher: Arc<dyn noko_orchestrator::launcher::DroneLauncher>,
    components: SubNodeComponents,
) -> io::Result<NodeBot> {
    if config.role != NodeRole::Sub {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Sub role required",
        ));
    }
    let progress = Arc::new(sub_events::SessionProgress {
        fallback: components.progress,
        ..Default::default()
    });
    let executor = Arc::new(crate::delegate_sub::SubExecutor::new(
        components.store,
        launcher,
        components.outputs,
        components.outbox,
        components.quota,
        components.caps,
        components.ceiling,
        components.max_drones,
        components.workspace,
        components.cache,
        config.app_root.clone(),
        components.redactor,
        Some(progress.clone()),
    ));
    let mut node = build_node(
        config,
        policy,
        resolver,
        Arc::new(NodeHandlers {
            bundle: components.bundle,
            delegation: executor.clone(),
            telemetry: components.telemetry,
        }),
    )?;
    node.sub_executor = Some(executor);
    node.sub_progress = Some(progress);
    Ok(node)
}

/// Builds the complete, policy-checked wire request and bundle for a launch.
pub trait DelegateRequestBuilder: Send + Sync {
    fn build(
        &self,
        task: &str,
        plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
        workspace: &crate::delegate_main::WorkspaceArtifacts,
        epoch: u64,
    ) -> io::Result<(crate::bundle::WorkflowBundle, crate::rpc::DelegateParams)>;
}

/// Supplies a current, redacted telemetry snapshot for periodic Sub pushes.
pub trait TelemetrySource: Send + Sync {
    fn snapshot(&self, epoch: u64) -> BoxFuture<'_, io::Result<crate::rpc::NodeTelemetry>>;
    /// Subscribe to snapshots captured at activity transitions, if supported.
    fn activity_events(
        &self,
    ) -> Option<tokio::sync::broadcast::Receiver<crate::rpc::NodeTelemetry>> {
        None
    }
}

#[path = "node_main_session.rs"]
mod main_session;
pub use main_session::MeshMainSession;
impl InboundHandler for NodeHandlers {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
        let handler = match ctx.method {
            WireMethod::WorkflowBundlePush | WireMethod::NodeWorkflowsList => &self.bundle,
            WireMethod::NodeTelemetry => &self.telemetry,
            _ => &self.delegation,
        };
        handler.handle(ctx)
    }
}
impl InboundHandler for Router {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<serde_json::Value, RpcError>> {
        Box::pin(async move {
            match ctx.method {
                WireMethod::AgentHeartbeat => Ok(
                    serde_json::json!({"seq":ctx.params.get("seq").and_then(serde_json::Value::as_u64).ok_or_else(|| RpcError { code: ErrorCode::InvalidParams.as_i64(), message: "missing heartbeat sequence".into(), data: None })?}),
                ),
                WireMethod::AgentGoodbye => Ok(serde_json::json!({})),
                _ => self.0.handle(ctx).await,
            }
        })
    }
}
impl NodeBot {
    /// Replace the inbound handler after the persistent node epoch is known.
    pub fn with_handler(mut self, handler: Arc<dyn InboundHandler>) -> Self {
        self.handler = handler;
        self
    }
    /// Attach the Main delegation lifecycle observer.
    pub fn with_main_lifecycle(mut self, lifecycle: Arc<dyn MainNodeLifecycle>) -> Self {
        lifecycle.startup();
        self.main_lifecycle = Some(lifecycle);
        self
    }
    /// Configure durable delivery of Sub messages while a peer is ready.
    pub fn with_sub_outbox(
        mut self,
        outbox: Arc<Mutex<crate::outbox::Outbox>>,
        factory: Arc<dyn SubOutboxFactory>,
    ) -> Self {
        self.sub_progress.get_or_insert_with(Default::default);
        self.sub_outbox = Some((outbox, factory));
        self
    }
    /// Install the producer used for periodic telemetry pushes.
    pub fn with_telemetry_source(mut self, source: Arc<dyn TelemetrySource>) -> Self {
        self.telemetry_source = Some(source);
        self
    }
    /// The current node epoch.
    pub fn epoch(&self) -> u64 {
        self.guard.epoch
    }
    /// Shared map of authenticated Main-to-Sub connections.
    pub fn sessions(&self) -> Arc<RwLock<BTreeMap<String, MeshConnection>>> {
        self.sessions.clone()
    }
    /// Last telemetry returned by each connected peer.
    pub fn telemetry(&self) -> Arc<RwLock<BTreeMap<String, serde_json::Value>>> {
        self.telemetry.clone()
    }
    /// Run until cancellation; Main never opens a listener.
    pub async fn run<F: Future<Output = ()> + Send>(self, cancel: F) -> io::Result<()> {
        if let Some(executor) = &self.sub_executor {
            executor
                .reconcile_answers()
                .await
                .map_err(io::Error::other)?;
        }
        let (stop, receiver) = watch::channel(false);
        let mut tasks = JoinSet::new();
        match self.config.role {
            NodeRole::Sub => {
                let listener = TcpListener::bind(
                    self.config
                        .listen
                        .ok_or_else(|| io::Error::other("missing listen address"))?,
                )
                .await?;
                let policy = self.policy;
                let resolver = self.resolver.clone();
                let store = self.store.clone();
                let handler = Arc::new(Router(self.handler.clone()));
                let source = self.telemetry_source.clone();
                let sub_outbox = self.sub_outbox.clone();
                let sub_progress = self.sub_progress.clone();
                let executor = self.sub_executor.clone();
                let epoch = self.guard.epoch;
                tasks.spawn(async move {
                    let mut receiver = receiver;
                    let mut connections = JoinSet::new();
                    loop {
                        tokio::select! {
                            _ = receiver.changed() => break,
                            accepted = MeshConnection::accept(&listener, policy, resolver.as_ref(), store.clone(), MeshLimits::default()) => {
                                if let Ok(connection) = accepted {
                                    let handler = handler.clone();
                                    let source = source.clone();
                                    let sub_outbox = sub_outbox.clone();
                                    let sub_progress = sub_progress.clone();
                                    let executor = executor.clone();
                                    let mut stop = receiver.clone();
                                    connections.spawn(async move {
                                        let mut tick = tokio::time::interval(Duration::from_secs(15));
                                        let mut delivery_tick = tokio::time::interval(Duration::from_secs(1));
                                        let mut activity_tick = tokio::time::interval(Duration::from_secs(1));
                                        let mut last_activity = None;
                                        let mut events = source.as_ref().and_then(|source| source.activity_events());
                                        let mut task_events = executor.as_ref().map(|executor| executor.activity_events());
                                        let peer = Arc::new(RwLock::new(None));
                                        let inbound = Arc::new(SubRouter { inner: handler, peer: peer.clone(), progress: sub_progress.clone(), connection: connection.clone(), outbox: sub_outbox.clone() });
                                        let transport = sub_outbox.as_ref().and_then(|(_, factory)| factory.create(connection.clone()).ok());
                                        let serving = connection.serve_inbound(inbound);
                                        tokio::pin!(serving);
                                        loop {
                                            tokio::select! {
                                                _ = stop.changed() => {
                                                    let _ = connection.notify(WireMethod::AgentGoodbye, serde_json::json!({"reason":"shutdown", "epoch":epoch})).await;
                                                    break;
                                                }
                                                result = &mut serving => { let _ = result; break; }
                                                event = async {
                                                    match &mut events {
                                                        Some(events) => events.recv().await,
                                                        None => std::future::pending().await,
                                                    }
                                                } => {
                                                    match event {
                                                        Ok(snapshot) if snapshot.epoch == epoch => {
                                                            last_activity = Some((snapshot.active_drones, snapshot.active_tasks.clone()));
                                                            if let Ok(value) = serde_json::to_value(snapshot) {
                                                                let _ = connection.notify(WireMethod::NodeTelemetry, value).await;
                                                            }
                                                        }
                                                        Err(tokio::sync::broadcast::error::RecvError::Closed) => events = None,
                                                        _ => {}
                                                    }
                                                }
                                                event = async {
                                                    match &mut task_events {
                                                        Some(events) => events.recv().await,
                                                        None => std::future::pending().await,
                                                    }
                                                } => {
                                                    match event {
                                                        Ok(tasks) => if let Some(source) = &source
                                                            && let Ok(mut snapshot) = source.snapshot(epoch).await
                                                            && snapshot.epoch == epoch {
                                                                snapshot.active_drones = tasks.len() as u64;
                                                                snapshot.active_tasks = tasks;
                                                                last_activity = Some((snapshot.active_drones, snapshot.active_tasks.clone()));
                                                                if let Ok(value) = serde_json::to_value(snapshot) {
                                                                    let _ = connection.notify(WireMethod::NodeTelemetry, value).await;
                                                                }
                                                            },
                                                        Err(tokio::sync::broadcast::error::RecvError::Closed) => task_events = None,
                                                        _ => {}
                                                    }
                                                }
                                                _ = activity_tick.tick(), if source.is_some() => {
                                                    if let Some(source) = &source
                                                        && let Ok(snapshot) = source.snapshot(epoch).await
                                                        && snapshot.epoch == epoch {
                                                        let activity = (snapshot.active_drones, snapshot.active_tasks.clone());
                                                        if last_activity.as_ref() != Some(&activity) {
                                                            last_activity = Some(activity);
                                                            if let Ok(value) = serde_json::to_value(snapshot) {
                                                                let _ = connection.notify(WireMethod::NodeTelemetry, value).await;
                                                            }
                                                        }
                                                    }
                                                }
                                                _ = delivery_tick.tick(), if transport.is_some() => {
                                                    let target = peer.read().await.clone();
                                                    if let (Some((target, id)), Some((outbox, _)), Some(transport), Some(progress)) = (target, &sub_outbox, &transport, &sub_progress) {
                                                        let mut outbox = outbox.lock().await;
                                                        if !progress.is_current(&target, id).await { continue; }
                                                        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis().min(i64::MAX as u128) as i64;
                                                        let _ = crate::delegate_sub::flush_sub_outbox(&mut outbox, transport.as_ref(), &target, now, 64).await;
                                                    }
                                                }
                                                _ = tick.tick(), if source.is_some() => {
                                                    if let Some(source) = &source
                                                        && let Ok(snapshot) = source.snapshot(epoch).await
                                                        && snapshot.epoch == epoch
                                                        && let Ok(value) = serde_json::to_value(snapshot) {
                                                            let _ = connection.notify(WireMethod::NodeTelemetry, value).await;
                                                        }
                                                }
                                            }
                                        }
                                        if let (Some(progress), Some((peer, id))) = (&sub_progress, peer.read().await.as_ref()) {
                                            progress.unbind(peer, *id).await;
                                        }
                                    });
                                }
                            }
                            _ = connections.join_next(), if !connections.is_empty() => {}
                        }
                    }
                    while connections.join_next().await.is_some() {}
                });
            }
            NodeRole::Main => {
                for peer in self.config.peers.clone() {
                    let resolver = self.resolver.clone();
                    let store = self.store.clone();
                    let sessions = self.sessions.clone();
                    let telemetry = self.telemetry.clone();
                    let app_root = self.config.app_root.clone();
                    let lifecycle = self.main_lifecycle.clone();
                    let handler = Arc::new(Router(Arc::new(MainRouter {
                        inner: self.handler.clone(),
                        app_root: self.config.app_root.clone(),
                        telemetry: telemetry.clone(),
                    })));
                    let mut receiver = receiver.clone();
                    let hello = HelloParams {
                        protocol_versions: vec![2],
                        env_id: self.config.env_id.clone(),
                        bot_id: self.guard.bot_id.clone(),
                        epoch: self.guard.epoch,
                        role: NodeRole::Main,
                    };
                    tasks.spawn(async move {
                    let mut delay = Duration::from_secs(1);
                    loop {
                        if *receiver.borrow() { break; }
                        let dial = tokio::select! {
                            _ = receiver.changed() => break,
                            result = MeshConnection::dial(peer.address, resolver.as_ref(), store.clone(), MeshLimits::default()) => result,
                        };
                        if let Ok(connection) = dial {
                            let serving = connection.clone(); let handler = handler.clone();
                            let mut server = tokio::spawn(async move { let _ = serving.serve_inbound(handler).await; });
                            let mut server_joined = false;
                            if let Ok(params) = serde_json::to_value(&hello)
                                && let Ok(reply) = connection.request(WireMethod::AgentHello, params).await
                                && reply.get("env_id").and_then(serde_json::Value::as_str) == Some(peer.env_id.as_str()) {
                                sessions.write().await.insert(peer.env_id.clone(), connection.clone());
                                if let Some(lifecycle) = &lifecycle { lifecycle.connected(&peer.env_id, connection.clone(), None); }
                                let mut peer_telemetry = None;
                                if let Ok(snapshot) = connection.request(WireMethod::NodeTelemetry, serde_json::json!({"epoch":hello.epoch})).await {
                                    if let Some(peer_epoch) = reply.get("epoch").and_then(serde_json::Value::as_u64)
                                        && cache_telemetry(&app_root, &peer.env_id, peer_epoch, &snapshot).is_ok() {
                                            peer_telemetry = serde_json::from_value(snapshot.clone()).ok();
                                    }
                                    telemetry.write().await.insert(peer.env_id.clone(), snapshot);
                                }
                                if let Some(lifecycle) = &lifecycle && peer_telemetry.is_some() { lifecycle.connected(&peer.env_id, connection.clone(), peer_telemetry.clone()); }
                                let mut telemetry_pending = peer_telemetry.is_none();
                                delay = Duration::from_secs(1);
                                let mut heartbeat = HeartbeatState::default();
                                let mut tick = tokio::time::interval(Duration::from_secs(5));
                                loop {
                                    tokio::select! {
                                        _ = receiver.changed() => break,
                                        _ = &mut server => { server_joined = true; break; },
                                        _ = tick.tick() => {
                                            if telemetry_pending
                                                && let Ok(Ok(snapshot)) = tokio::time::timeout(Duration::from_secs(5), connection.request(WireMethod::NodeTelemetry, serde_json::json!({"epoch":hello.epoch}))).await
                                                && let Some(peer_epoch) = reply.get("epoch").and_then(serde_json::Value::as_u64)
                                                && cache_telemetry(&app_root, &peer.env_id, peer_epoch, &snapshot).is_ok()
                                                && let Ok(parsed) = serde_json::from_value(snapshot.clone())
                                            {
                                                telemetry.write().await.insert(peer.env_id.clone(), snapshot);
                                                if let Some(lifecycle) = &lifecycle { lifecycle.connected(&peer.env_id, connection.clone(), Some(parsed)); }
                                                telemetry_pending = false;
                                            }
                                            let seq = heartbeat.next_probe();
                                            let timestamp_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis().min(u64::MAX as u128) as u64;
                                            let params = serde_json::json!({"seq":seq,"timestamp_ms":timestamp_ms,"epoch":hello.epoch});
                                            match tokio::time::timeout(Duration::from_secs(5), connection.request(WireMethod::AgentHeartbeat, params)).await {
                                                Ok(Ok(reply)) if reply.get("seq").and_then(serde_json::Value::as_u64) == Some(seq) => heartbeat.on_ack(true, seq),
                                                _ => heartbeat.on_miss(Thresholds::default()),
                                            }
                                            if heartbeat.health == PeerHealth::Offline {
                                                if let Some(lifecycle) = &lifecycle { lifecycle.offline(&peer.env_id); }
                                                break;
                                            }
                                        }
                                    }
                                }
                                let _ = connection.notify(WireMethod::AgentGoodbye, serde_json::json!({"reason":"shutdown","epoch":hello.epoch})).await;
                                sessions.write().await.remove(&peer.env_id);
                                if let Some(lifecycle) = &lifecycle { lifecycle.disconnected(&peer.env_id); }
                            }
                            if !server_joined { server.abort(); let _ = server.await; }
                        }
                        // Keep evaluating the grace period during long reconnect backoffs.
                        let retry = tokio::time::sleep(delay);
                        tokio::pin!(retry);
                        let mut grace_tick = tokio::time::interval(Duration::from_secs(5));
                        loop {
                            tokio::select! {
                                _ = receiver.changed() => break,
                                _ = &mut retry => break,
                                _ = grace_tick.tick() => {
                                    if let Some(lifecycle) = &lifecycle { lifecycle.tick(&peer.env_id); }
                                }
                            }
                        }
                        delay = (delay * 2).min(Duration::from_secs(60));
                    }
                });
                }
            }
        }
        cancel.await;
        let _ = stop.send(true);
        while tasks.join_next().await.is_some() {}
        Ok(())
    }
}
