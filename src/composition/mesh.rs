//! Composition adapters for mesh services.
use std::{sync::Arc, time::Duration};

use noko_ai_agents::{
    core::{EnvMap, Vendor},
    utilities::usage::subscription_usage,
};
use noko_mesh::{
    rpc::AiQuotaHeadroom,
    telemetry::{BoxFuture, QuotaProbe, headroom_from_windows},
};
use tokio_util::sync::CancellationToken;

/// Subscription usage probe using an explicitly captured child environment.
pub struct SubscriptionQuotaProbe {
    pub vendors: Vec<Vendor>,
    pub env: EnvMap,
    pub clock: Arc<dyn noko_clock::Clock>,
}

impl QuotaProbe for SubscriptionQuotaProbe {
    fn quotas(&self) -> BoxFuture<'_, Vec<AiQuotaHeadroom>> {
        Box::pin(async move {
            let mut quotas = Vec::new();
            for vendor in self.vendors.iter().copied() {
                // Cursor is only ever considered through its ACP implementation.
                let vendor = if vendor == Vendor::Cursor {
                    Vendor::CursorAcp
                } else {
                    vendor
                };
                if !vendor.supports_usage() && vendor != Vendor::CursorAcp {
                    continue;
                }
                let cancel = CancellationToken::new();
                let usage = tokio::time::timeout(
                    Duration::from_secs(10),
                    subscription_usage(
                        vendor,
                        "1.0",
                        None,
                        &self.env,
                        self.clock.clone(),
                        cancel.clone(),
                    ),
                )
                .await;
                cancel.cancel();
                if let Ok(Ok(usage)) = usage {
                    let max = usage
                        .windows
                        .iter()
                        .map(|window| window.utilization_pct)
                        .fold(0.0_f64, f64::max);
                    let limited =
                        usage.limit_hit || usage.windows.iter().any(|window| window.limit_hit);
                    quotas.push(headroom_from_windows(
                        vendor.as_str(),
                        max,
                        limited,
                        usage.next_reset_at,
                    ));
                }
            }
            quotas
        })
    }
}

/// Read the persisted mesh configuration, without creating a database for unconfigured hosts.
fn load_node(
    ctx: &super::Composition,
) -> Result<Option<(noko_mesh::node::NodeConfig, std::path::PathBuf)>, String> {
    use noko_mesh::{
        node::{NodeConfig, NodePeer},
        rpc::NodeRole,
    };
    let path = ctx.app_root.join("mesh/mesh.sqlite");
    if !path.exists() {
        return Ok(None);
    }
    let db = noko_mesh::db::open(&path, ctx.clock().as_ref()).map_err(|e| e.to_string())?;
    let connection = db.connection();
    let mut exists = connection
        .prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mesh_config'")
        .map_err(|e| e.to_string())?;
    if exists
        .query([])
        .map_err(|e| e.to_string())?
        .next()
        .map_err(|e| e.to_string())?
        .is_none()
    {
        return Ok(None);
    }
    let mut query = connection
        .prepare("SELECT env_id, role, listen, tailscale_socket FROM mesh_config WHERE singleton=1")
        .map_err(|e| e.to_string())?;
    let mut rows = query.query([]).map_err(|e| e.to_string())?;
    let Some(row) = rows.next().map_err(|e| e.to_string())? else {
        return Ok(None);
    };
    let env_id: String = row.get(0).map_err(|e| e.to_string())?;
    let role: String = row.get(1).map_err(|e| e.to_string())?;
    let listen: Option<String> = row.get(2).map_err(|e| e.to_string())?;
    let socket: String = row.get(3).map_err(|e| e.to_string())?;
    let role = match role.as_str() {
        "main" => NodeRole::Main,
        "sub" => NodeRole::Sub,
        _ => return Err("invalid mesh role".into()),
    };
    let listen = listen
        .map(|s| {
            s.parse()
                .map_err(|_| "invalid mesh listen address".to_owned())
        })
        .transpose()?;
    let mut peers_query = connection.prepare("SELECT p.env_id, a.addr FROM peers p JOIN mesh_peer_addrs a ON a.env_id=p.env_id WHERE p.role='sub' AND a.addr IS NOT NULL").map_err(|e| e.to_string())?;
    let mut peer_rows = peers_query.query([]).map_err(|e| e.to_string())?;
    let mut peers = Vec::new();
    while let Some(row) = peer_rows.next().map_err(|e| e.to_string())? {
        let env_id: String = row.get(0).map_err(|e| e.to_string())?;
        let addr: String = row.get(1).map_err(|e| e.to_string())?;
        peers.push(NodePeer {
            env_id,
            address: addr
                .parse()
                .map_err(|_| "invalid peer address".to_owned())?,
        });
    }
    Ok(Some((
        NodeConfig {
            app_root: ctx.app_root.clone(),
            env_id,
            role,
            listen,
            peers,
        },
        socket.into(),
    )))
}

/// Obtain remote execution only for an enrolled Main node.
pub fn remote_executor(
    ctx: &super::Composition,
) -> Result<Option<super::bots::RemoteBundle>, String> {
    let Some((config, socket)) = load_node(ctx)? else {
        return Ok(None);
    };
    if config.role != noko_mesh::rpc::NodeRole::Main || config.peers.is_empty() {
        return Ok(None);
    }
    use noko_mesh::{
        delegate_main::{MainDelegator, MainFenceStore, NoWorkspace},
        handshake::HandshakeStore,
        identity::{ListenPolicy, TailscaleLocalApiResolver},
        node::{MainDelegateAdapter, build_node},
        scheduler::MeshScheduler,
    };
    let clock = ctx.clock();
    let mesh_path = ctx.app_root.join("mesh/mesh.sqlite");
    let orch_path = ctx.app_root.join("bot/orchestrator.sqlite");
    let mesh_db = || noko_mesh::db::open(&mesh_path, clock.as_ref()).map_err(|e| e.to_string());
    let orch_db =
        || noko_orchestrator::db::open(&orch_path, clock.as_ref()).map_err(|e| e.to_string());
    let _initialized = mesh_db()?;
    let scheduler = Arc::new(MeshScheduler::open(&mesh_path).map_err(|e| e.to_string())?);
    let delegator = Arc::new(MainDelegator::new(
        config
            .env_id
            .parse()
            .map_err(|e: noko_mesh::ids::InvalidId| e.to_string())?,
        MainFenceStore::new(mesh_db()?).map_err(|e| e.to_string())?,
        scheduler.clone(),
        Arc::new(NoWorkspace),
    ));
    let resolver = Arc::new(TailscaleLocalApiResolver::new(socket).map_err(|e| e.to_string())?);
    let bind = config.peers[0].address;
    let peers = config.peers.iter().map(|p| p.env_id.clone()).collect();
    let node = build_node(
        config.clone(),
        ListenPolicy::Tailnet { bind },
        resolver,
        Arc::new(RejectInbound),
    )
    .map_err(|e| e.to_string())?;
    let sessions = node.sessions();
    let epoch = node.epoch();
    let (signals, receiver) = tokio::sync::mpsc::unbounded_channel();
    let persona = noko_orchestrator::persona::Persona::load(ctx.app_root.join("bot/persona.toml"))
        .map_err(|e| e.to_string())?;
    let builder = Arc::new(MainRequestBuilder {
        task_db: ctx.app_root.join("tasks/tasks.sqlite"),
        clock: clock.clone(),
        wait_user_timeout_s: persona.wait_user_timeout_s,
    });
    let adapter = Arc::new(MainDelegateAdapter {
        delegator: delegator.clone(),
        builder,
        handshake: HandshakeStore::open(&ctx.app_root, config.role, &config.env_id)
            .map_err(|e| e.to_string())?,
        drones: std::sync::Mutex::new(noko_orchestrator::state::DroneStore::new(
            orch_db()?,
            clock.clone(),
            ctx.redactor(),
        )),
        epoch: node.epoch(),
        signals,
        outputs: tokio::sync::Mutex::new(
            noko_orchestrator::output_ref::OutputStore::open_with_clock(
                &ctx.app_root,
                orch_db()?,
                clock.clone(),
            )
            .map_err(|e| e.to_string())?,
        ),
        result_artifacts: Arc::new(std::sync::Mutex::new(Default::default())),
    });
    let node = node
        .with_handler(adapter.clone())
        .with_main_lifecycle(adapter);
    Ok(Some(super::bots::RemoteBundle {
        executor: delegator.clone(),
        placement: delegator,
        runtime: std::sync::Mutex::new(Some(MainRemoteRuntime {
            node,
            receiver,
            scheduler,
            peers,
            sessions,
            mesh_path,
            clock,
            epoch,
        })),
    }))
}

struct RejectInbound;
impl noko_mesh::transport::InboundHandler for RejectInbound {
    fn handle(
        &self,
        _: noko_mesh::transport::InboundCtx,
    ) -> noko_mesh::identity::BoxFuture<'_, Result<serde_json::Value, noko_mesh::rpc::RpcError>>
    {
        Box::pin(async {
            Err(noko_mesh::rpc::RpcError {
                code: noko_mesh::rpc::ErrorCode::InvalidParams.as_i64(),
                message: "unexpected request".into(),
                data: None,
            })
        })
    }
}

pub(super) struct MainRemoteRuntime {
    pub node: noko_mesh::node::NodeBot,
    pub receiver: tokio::sync::mpsc::UnboundedReceiver<noko_mesh::delegate_main::HealthSignal>,
    scheduler: Arc<noko_mesh::scheduler::MeshScheduler>,
    peers: Vec<String>,
    sessions: Arc<
        tokio::sync::RwLock<
            std::collections::BTreeMap<String, noko_mesh::transport::MeshConnection>,
        >,
    >,
    mesh_path: std::path::PathBuf,
    clock: Arc<dyn noko_clock::Clock>,
    epoch: u64,
}

impl MainRemoteRuntime {
    pub fn start(
        self,
        cancel: CancellationToken,
    ) -> (
        tokio::task::JoinHandle<std::io::Result<()>>,
        tokio::task::JoinHandle<()>,
        tokio::sync::mpsc::UnboundedReceiver<noko_mesh::delegate_main::HealthSignal>,
    ) {
        let Self {
            node,
            receiver,
            scheduler,
            peers,
            sessions,
            mesh_path,
            clock,
            epoch,
        } = self;
        let node_cancel = cancel.clone();
        let node_task = tokio::spawn(node.run(async move { node_cancel.cancelled().await }));
        let refresh_task = tokio::spawn(async move {
            loop {
                if let Err(error) =
                    refresh_nodes(&mesh_path, clock.as_ref(), &scheduler, &peers, &sessions).await
                {
                    eprintln!("mesh placement refresh failed: {error}");
                    scheduler.set_nodes([]);
                }
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    result = flush_controls(&mesh_path, clock.as_ref(), epoch, &sessions) => {
                        if let Err(error) = result {
                            eprintln!("mesh control delivery failed: {error}");
                        }
                    }
                }
                tokio::select! { _ = cancel.cancelled() => break, _ = tokio::time::sleep(Duration::from_secs(1)) => {} }
            }
        });
        (node_task, refresh_task, receiver)
    }
}

struct MainControlTransport {
    connection: noko_mesh::transport::MeshConnection,
    epoch: u64,
}

impl noko_mesh::delegate_main::MainOutboxTransport for MainControlTransport {
    fn cancel<'a>(
        &'a self,
        entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::CancelResult>> {
        Box::pin(async move {
            let params = noko_mesh::rpc::CancelParams {
                task_id: entry.key.task_id.clone(),
                attempt_id: entry
                    .key
                    .attempt_id
                    .parse()
                    .map_err(std::io::Error::other)?,
                epoch: self.epoch,
            };
            let value = tokio::time::timeout(
                Duration::from_secs(5),
                self.connection.request(
                    noko_mesh::rpc::WireMethod::DroneCancel,
                    serde_json::to_value(params).map_err(std::io::Error::other)?,
                ),
            )
            .await
            .map_err(std::io::Error::other)??;
            serde_json::from_value(value).map_err(std::io::Error::other)
        })
    }
    fn answer<'a>(
        &'a self,
        entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::AnswerResult>> {
        Box::pin(async move {
            let params = noko_mesh::rpc::AnswerParams {
                task_id: entry.key.task_id.clone(),
                attempt_id: entry
                    .key
                    .attempt_id
                    .parse()
                    .map_err(std::io::Error::other)?,
                request_id: entry.key.request_id.clone(),
                answer: serde_json::from_str(&entry.payload_json).map_err(std::io::Error::other)?,
                epoch: self.epoch,
            };
            let value = tokio::time::timeout(
                Duration::from_secs(5),
                self.connection.request(
                    noko_mesh::rpc::WireMethod::DroneAnswer,
                    serde_json::to_value(params).map_err(std::io::Error::other)?,
                ),
            )
            .await
            .map_err(std::io::Error::other)??;
            serde_json::from_value(value).map_err(std::io::Error::other)
        })
    }
}

async fn flush_controls(
    path: &std::path::Path,
    clock: &dyn noko_clock::Clock,
    epoch: u64,
    sessions: &tokio::sync::RwLock<
        std::collections::BTreeMap<String, noko_mesh::transport::MeshConnection>,
    >,
) -> Result<(), String> {
    let db = || noko_mesh::db::open(path, clock).map_err(|e| e.to_string());
    let mut outbox = noko_mesh::outbox::Outbox::with_defaults(db()?).map_err(|e| e.to_string())?;
    let mut fences =
        noko_mesh::delegate_main::MainFenceStore::new(db()?).map_err(|e| e.to_string())?;
    let sessions = sessions.read().await.clone();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let now = i64::try_from(now).unwrap_or(i64::MAX);
    for (node, connection) in sessions {
        noko_mesh::delegate_main::flush_main_outbox(
            &mut outbox,
            &mut fences,
            &MainControlTransport { connection, epoch },
            &node,
            now,
            32,
        )
        .await
        .map_err(|e| e.to_string())?;
    }
    Ok(())
}

async fn refresh_nodes(
    path: &std::path::Path,
    clock: &dyn noko_clock::Clock,
    scheduler: &noko_mesh::scheduler::MeshScheduler,
    peers: &[String],
    sessions: &tokio::sync::RwLock<
        std::collections::BTreeMap<String, noko_mesh::transport::MeshConnection>,
    >,
) -> Result<(), String> {
    let db = noko_mesh::db::open(path, clock).map_err(|e| e.to_string())?;
    let cache = noko_mesh::telemetry::TelemetryCache::new(db).map_err(|e| e.to_string())?;
    let sessions = sessions.read().await;
    let mut nodes = Vec::new();
    for env in peers {
        let Some(telemetry) = cache.get(env).map_err(|e| e.to_string())? else {
            continue;
        };
        let health = if sessions.contains_key(env) {
            noko_mesh::heartbeat::PeerHealth::Online { missed: 0 }
        } else {
            noko_mesh::heartbeat::PeerHealth::Offline
        };
        nodes.push(noko_mesh::scheduler::PlacementNode {
            env_id: env.clone(),
            health,
            telemetry,
            allow_tags: cache
                .policy(env)
                .map_err(|e| e.to_string())?
                .unwrap_or_default(),
            catalog_cache_hit: false,
        });
    }
    scheduler.set_nodes(nodes);
    Ok(())
}

/// Converts an authorized launch into the portable bundle and wire request.
struct MainRequestBuilder {
    task_db: std::path::PathBuf,
    clock: Arc<dyn noko_clock::Clock>,
    wait_user_timeout_s: u64,
}

impl noko_mesh::node::DelegateRequestBuilder for MainRequestBuilder {
    fn build(
        &self,
        task: &str,
        plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
        workspace: &noko_mesh::delegate_main::WorkspaceArtifacts,
        epoch: u64,
    ) -> std::io::Result<(
        noko_mesh::bundle::WorkflowBundle,
        noko_mesh::rpc::DelegateParams,
    )> {
        use noko_tasks::TaskStore;
        let store = noko_tasks::SqliteTaskStore::open_read_only(&self.task_db, self.clock.clone())
            .map_err(std::io::Error::other)?;
        let topic = store
            .get_topic(&plan.topic)
            .map_err(std::io::Error::other)?
            .ok_or_else(|| std::io::Error::other("delegation topic no longer exists"))?;
        let payloads = plan
            .payloads
            .iter()
            .map(|(id, value)| {
                let mut value = value.clone();
                value.sort_all_objects();
                serde_json::to_string(&value)
                    .map(|serialized| (id.to_string(), serialized))
                    .map_err(std::io::Error::other)
            })
            .collect::<std::io::Result<_>>()?;
        let bundle = noko_mesh::bundle::WorkflowBundle {
            workflow: plan.definition.clone(),
            payloads,
        };
        let policy = serde_json::from_value(
            serde_json::to_value(&plan.effective_policy).map_err(std::io::Error::other)?,
        )
        .map_err(std::io::Error::other)?;
        let request = noko_mesh::rpc::DelegateParams {
            task_id: task.to_owned(),
            attempt_id: u64::from(plan.attempt),
            hop_count: 0,
            topic_id: plan.topic.to_string(),
            workflow_sha256: bundle.digest()?,
            params: plan.params.clone(),
            required_tags: topic.delegatable_tags,
            required_capabilities: Vec::new(),
            required_vendors: Vec::new(),
            policy,
            workspace: workspace.spec.clone(),
            wait_user_timeout_s: self.wait_user_timeout_s,
            deadline_ms: u64::MAX,
            epoch,
        };
        Ok((bundle, request))
    }
}

/// Optional private `mesh/capabilities.toml` supplies `delegatable_tags` and
/// `auth_secret_names` as arrays, plus `[toolchains]` and `[checkouts]` maps
/// of capability names to absolute paths. Auth entries name kinko keys only;
/// the telemetry contains presence tags, never their values.
#[derive(Default, serde::Deserialize)]
#[serde(default, deny_unknown_fields)]
struct OperatorCapabilities {
    delegatable_tags: Vec<String>,
    toolchains: std::collections::BTreeMap<String, std::path::PathBuf>,
    auth_secret_names: Vec<String>,
    checkouts: std::collections::BTreeMap<String, std::path::PathBuf>,
}

async fn operator_capabilities(
    ctx: &super::Composition,
) -> Result<noko_mesh::telemetry::CapabilityConfig, String> {
    let path = ctx.app_root.join("mesh/capabilities.toml");
    let input = match noko_fsafe::read_private(
        &path,
        1024 * 1024,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    ) {
        Ok(bytes) => {
            let text = std::str::from_utf8(&bytes)
                .map_err(|_| "invalid capability configuration encoding".to_owned())?;
            toml::from_str::<OperatorCapabilities>(text)
                .map_err(|_| "invalid capability configuration".to_owned())?
        }
        Err(_) if matches!(std::fs::symlink_metadata(&path), Err(ref error) if error.kind() == std::io::ErrorKind::NotFound) => {
            OperatorCapabilities::default()
        }
        Err(e) => return Err(format!("cannot read capability configuration: {e}")),
    };
    if input.auth_secret_names.len() > 64
        || input.checkouts.values().any(|path| !path.is_absolute())
        || input.toolchains.values().any(|path| !path.is_absolute())
    {
        return Err("invalid capability configuration".into());
    }
    let mut auth_secret_names = std::collections::BTreeMap::new();
    for name in &input.auth_secret_names {
        noko_kinko::validate_key(name)
            .map_err(|e| format!("invalid capability secret name: {e}"))?;
        noko_mesh::telemetry::validate_tags(&[format!("auth:{name}")])
            .map_err(|e| e.to_string())?;
        auth_secret_names.insert(name.clone(), false);
    }
    let executable = ctx.env.get("PATH").and_then(|paths| {
        paths
            .split(':')
            .map(std::path::PathBuf::from)
            .filter(|path| path.is_absolute())
            .map(|p| p.join("kinko"))
            .find(|path| path.is_file())
    });
    if let Some(executable) = executable {
        let client =
            noko_kinko::KinkoClient::new(executable, Arc::new(noko_procrun::SystemProcessRunner))
                .with_timeout(Duration::from_secs(10));
        for (name, present) in &mut auth_secret_names {
            *present = client
                .get(name, CancellationToken::new())
                .await
                .is_ok_and(|value| !value.is_empty());
        }
    }
    let caps = noko_mesh::telemetry::CapabilityConfig {
        delegatable_tags: input.delegatable_tags,
        toolchains: input.toolchains,
        auth_secret_names,
        plugins: installed_plugins(ctx)?,
        checkouts: input.checkouts,
    };
    caps.tags().map_err(|e| e.to_string())?;
    Ok(caps)
}

fn configured_persona(
    ctx: &super::Composition,
) -> Result<Option<noko_orchestrator::persona::Persona>, String> {
    let path = ctx.app_root.join("bot/persona.toml");
    if !path.exists() {
        return Ok(None);
    }
    noko_orchestrator::persona::Persona::load(path)
        .map(Some)
        .map_err(|e| e.to_string())
}

fn installed_plugins(ctx: &super::Composition) -> Result<Vec<String>, String> {
    let mut ids = std::collections::BTreeSet::new();
    for root in [
        ctx.home.join(".noko/plugins"),
        ctx.cwd.join(".noko/plugins"),
    ] {
        if !root.exists() {
            continue;
        }
        let registry =
            noko_plugin::registry::PluginStore::open(&root).map_err(|e| e.to_string())?;
        for record in registry.read().map_err(|e| e.to_string())?.records() {
            if record.enabled() {
                ids.insert(record.id().to_string());
            }
        }
    }
    Ok(ids.into_iter().collect())
}

/// A telemetry source shared by pulls and periodic pushes.
struct SubTelemetry {
    root: std::path::PathBuf,
    node_id: String,
    quota: Arc<dyn QuotaProbe>,
    caps: noko_mesh::telemetry::CapabilityConfig,
    max_drones: u64,
}

impl noko_mesh::node::TelemetrySource for SubTelemetry {
    fn snapshot(
        &self,
        epoch: u64,
    ) -> BoxFuture<'_, std::io::Result<noko_mesh::rpc::NodeTelemetry>> {
        Box::pin(async move {
            let active_tasks = {
                let db = noko_mesh::db::open(
                    &self.root.join("mesh/mesh.sqlite"),
                    &noko_clock::SystemClock,
                )
                .map_err(std::io::Error::other)?;
                let mut query = db.connection().prepare("SELECT task_id, attempt_id, phase FROM sub_tasks WHERE phase != 'terminal' ORDER BY task_id")
                    .map_err(std::io::Error::other)?;
                let rows = query
                    .query_map([], |row| {
                        let attempt: i64 = row.get(1)?;
                        Ok(noko_mesh::rpc::ActiveTask {
                            task_id: row.get(0)?,
                            attempt_id: u64::try_from(attempt).unwrap_or(0),
                            state: row.get(2)?,
                        })
                    })
                    .map_err(std::io::Error::other)?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(std::io::Error::other)?
            };
            noko_mesh::telemetry::build_snapshot(
                &noko_mesh::telemetry::SystemHostProbe,
                self.quota.as_ref(),
                &self.root,
                &self.caps,
                noko_mesh::telemetry::SnapshotInput {
                    node_id: self.node_id.clone(),
                    role: noko_mesh::rpc::NodeRole::Sub,
                    active_drones: active_tasks.len() as u64,
                    max_drones: self.max_drones,
                    workflow_catalog_digest: String::new(),
                    active_tasks,
                    epoch,
                },
            )
            .await
            .map_err(std::io::Error::other)
        })
    }
}

struct TelemetryHandler {
    source: Arc<dyn noko_mesh::node::TelemetrySource>,
    epoch: Arc<std::sync::atomic::AtomicU64>,
}
impl noko_mesh::transport::InboundHandler for TelemetryHandler {
    fn handle(
        &self,
        _: noko_mesh::transport::InboundCtx,
    ) -> noko_mesh::identity::BoxFuture<'_, Result<serde_json::Value, noko_mesh::rpc::RpcError>>
    {
        Box::pin(async move {
            let snapshot = self
                .source
                .snapshot(self.epoch.load(std::sync::atomic::Ordering::Relaxed))
                .await
                .map_err(|_| noko_mesh::rpc::RpcError {
                    code: noko_mesh::rpc::ErrorCode::InvalidParams.as_i64(),
                    message: "telemetry unavailable".into(),
                    data: None,
                })?;
            serde_json::to_value(snapshot).map_err(|_| noko_mesh::rpc::RpcError {
                code: noko_mesh::rpc::ErrorCode::InvalidParams.as_i64(),
                message: "telemetry unavailable".into(),
                data: None,
            })
        })
    }
}

struct SubOutboxFactory {
    outputs: Arc<tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>>,
    db_path: std::path::PathBuf,
}
impl noko_mesh::node::SubOutboxFactory for SubOutboxFactory {
    fn create(
        &self,
        connection: noko_mesh::transport::MeshConnection,
    ) -> std::io::Result<Arc<dyn noko_mesh::delegate_sub::SubOutboxTransport>> {
        let db = noko_orchestrator::db::open(&self.db_path, &noko_clock::SystemClock)
            .map_err(std::io::Error::other)?;
        Ok(Arc::new(
            noko_mesh::delegate_sub::MeshSubOutboxTransport::new(
                connection,
                self.outputs.clone(),
                db,
            ),
        ))
    }
}

/// Run a configured Sub node until cancellation.
pub async fn serve_sub(ctx: &super::Composition, cancel: CancellationToken) -> Result<(), String> {
    use noko_mesh::{
        bundle::{BundleCache, BundleHandler},
        delegate_sub::{NoWorkspace, SubTaskStore},
        handshake::HandshakeStore,
        identity::{ListenPolicy, TailscaleLocalApiResolver},
        node::{SubNodeComponents, build_sub_node},
        outbox::Outbox,
    };
    use tokio::sync::Mutex;
    let Some((config, socket)) = load_node(ctx)? else {
        return Err("mesh is not configured".into());
    };
    if config.role != noko_mesh::rpc::NodeRole::Sub {
        return Err("mesh serve requires the Sub role".into());
    }
    let bind = config
        .listen
        .ok_or_else(|| "Sub requires a listen address".to_owned())?;
    let policy = ListenPolicy::Tailnet { bind };
    policy.validate_bind().map_err(|e| e.to_string())?;
    let resolver = Arc::new(TailscaleLocalApiResolver::new(socket).map_err(|e| e.to_string())?);
    let db_path = ctx.app_root.join("mesh/mesh.sqlite");
    let db = || noko_mesh::db::open(&db_path, ctx.clock().as_ref()).map_err(|e| e.to_string());
    let store = Arc::new(Mutex::new(
        SubTaskStore::new(db()?).map_err(|e| e.to_string())?,
    ));
    let outbox = Arc::new(Mutex::new(
        Outbox::with_defaults(db()?).map_err(|e| e.to_string())?,
    ));
    let output_db = || {
        noko_orchestrator::db::open(
            &ctx.app_root.join("bot/orchestrator.sqlite"),
            ctx.clock().as_ref(),
        )
        .map_err(|e| e.to_string())
    };
    let outputs = Arc::new(Mutex::new(
        noko_orchestrator::output_ref::OutputStore::open_with_clock(
            &ctx.app_root,
            output_db()?,
            ctx.clock(),
        )
        .map_err(|e| e.to_string())?,
    ));
    let context = super::Composition {
        parity_overrides: ctx.parity_overrides.clone(),
        env: ctx.env.clone(),
        home: ctx.home.clone(),
        cwd: ctx.cwd.clone(),
        app_root: ctx.app_root.clone(),
        executable: ctx.executable.clone(),
    };
    let launcher = Arc::new(super::drones::LocalDroneLauncher::new(
        context,
        ctx.cwd.clone(),
        None,
        Some(
            noko_orchestrator::output_ref::OutputStore::open_with_clock(
                &ctx.app_root,
                output_db()?,
                ctx.clock(),
            )
            .map_err(|e| e.to_string())?,
        ),
    ));
    let cache = Arc::new(BundleCache::open(&ctx.app_root).map_err(|e| e.to_string())?);
    let persona = configured_persona(ctx)?;
    let vendors = persona
        .as_ref()
        .and_then(|p| p.default_vendor.parse::<Vendor>().ok())
        .into_iter()
        .collect();
    let max_drones = persona.as_ref().map_or(1, |p| {
        u64::try_from(p.max_concurrent_drones).unwrap_or(u64::MAX)
    });
    let quota: Arc<dyn QuotaProbe> = Arc::new(SubscriptionQuotaProbe {
        vendors,
        env: ctx.env.clone(),
        clock: ctx.clock(),
    });
    let caps = operator_capabilities(ctx).await?;
    let bundle = Arc::new(BundleHandler::new(
        ctx.app_root.clone(),
        HandshakeStore::open(&ctx.app_root, config.role, &config.env_id)
            .map_err(|e| e.to_string())?,
        Arc::new(super::drones::CompositionWorkflowCatalog::new(
            ctx.cwd.clone(),
            ctx.app_root.clone(),
        )),
        cache.clone(),
    ));
    let source: Arc<dyn noko_mesh::node::TelemetrySource> = Arc::new(SubTelemetry {
        root: ctx.app_root.clone(),
        node_id: config.env_id.clone(),
        quota: quota.clone(),
        caps: caps.clone(),
        max_drones,
    });
    // Telemetry pulls need the local epoch, available only after acquiring the node lock.
    // A small forwarding handler is installed after constructing the node.
    let epoch = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let components = SubNodeComponents {
        store,
        outputs: outputs.clone(),
        outbox: outbox.clone(),
        quota,
        caps,
        ceiling: Default::default(),
        max_drones,
        workspace: Arc::new(NoWorkspace),
        cache: cache.clone(),
        redactor: Arc::new(ctx.redactor()),
        progress: None,
        bundle,
        telemetry: Arc::new(TelemetryHandler {
            source: source.clone(),
            epoch: epoch.clone(),
        }),
    };
    let node = build_sub_node(config, policy, resolver, launcher, components)
        .map_err(|e| e.to_string())?
        .with_telemetry_source(source)
        .with_sub_outbox(
            outbox,
            Arc::new(SubOutboxFactory {
                outputs,
                db_path: ctx.app_root.join("bot/orchestrator.sqlite"),
            }),
        );
    epoch.store(node.epoch(), std::sync::atomic::Ordering::Relaxed);
    node.run(cancel.cancelled())
        .await
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    struct Host;
    impl noko_mesh::telemetry::HostProbe for Host {
        fn probe<'a>(
            &'a self,
            _: &'a std::path::Path,
        ) -> BoxFuture<
            'a,
            Result<noko_mesh::telemetry::HostMetrics, noko_mesh::telemetry::TelemetryError>,
        > {
            Box::pin(async {
                Ok(noko_mesh::telemetry::HostMetrics {
                    cpu_utilization: 0.0,
                    memory_free_mib: 1,
                    disk_free_mib: 1,
                })
            })
        }
    }
    struct EmptyQuota;
    impl QuotaProbe for EmptyQuota {
        fn quotas(&self) -> BoxFuture<'_, Vec<AiQuotaHeadroom>> {
            Box::pin(async { Vec::new() })
        }
    }
    fn write_private(path: &std::path::Path, contents: &str) {
        std::fs::write(path, contents).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    #[tokio::test]
    async fn configured_capabilities_report_presence_without_secret_values() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mesh = root.join("mesh");
        let bin = root.join("bin");
        std::fs::create_dir(&mesh).unwrap();
        std::fs::create_dir(&bin).unwrap();
        let kinko = bin.join("kinko");
        std::fs::write(&kinko, "#!/bin/sh\nif [ \"$2\" = present ]; then printf 'synthetic-capability-secret'; else exit 1; fi\n").unwrap();
        std::fs::set_permissions(&kinko, std::fs::Permissions::from_mode(0o700)).unwrap();
        write_private(
            &mesh.join("capabilities.toml"),
            &format!(
                "delegatable_tags = ['build']\nauth_secret_names = ['present', 'missing']\n[toolchains]\nrust = '{}'\n",
                root.display()
            ),
        );
        let mut env = EnvMap::new();
        env.insert("PATH".into(), bin.to_string_lossy().into_owned());
        let ctx = super::super::Composition {
            parity_overrides: Default::default(),
            env,
            home: root.clone(),
            cwd: root.clone(),
            app_root: root.clone(),
            executable: root.join("noko"),
        };
        let caps = operator_capabilities(&ctx).await.unwrap();
        let snapshot = noko_mesh::telemetry::build_snapshot(
            &Host,
            &EmptyQuota,
            &root,
            &caps,
            noko_mesh::telemetry::SnapshotInput {
                node_id: "sub".into(),
                role: noko_mesh::rpc::NodeRole::Sub,
                active_drones: 0,
                max_drones: 1,
                workflow_catalog_digest: String::new(),
                active_tasks: Vec::new(),
                epoch: 1,
            },
        )
        .await
        .unwrap();
        assert_eq!(snapshot.delegatable_tags, ["build"]);
        assert!(
            snapshot
                .capability_tags
                .contains(&"auth:present".to_owned())
        );
        assert!(
            !snapshot
                .capability_tags
                .contains(&"auth:missing".to_owned())
        );
        assert!(snapshot.capability_tags.contains(&"tool:rust".to_owned()));
        assert!(
            !serde_json::to_string(&snapshot)
                .unwrap()
                .contains("synthetic-capability-secret")
        );
    }

    #[tokio::test]
    async fn capability_config_rejects_unknown_fields_and_relative_paths() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mesh = root.join("mesh");
        std::fs::create_dir(&mesh).unwrap();
        let ctx = super::super::Composition {
            parity_overrides: Default::default(),
            env: EnvMap::new(),
            home: root.clone(),
            cwd: root.clone(),
            app_root: root,
            executable: mesh.join("noko"),
        };
        let path = mesh.join("capabilities.toml");
        write_private(&path, "secret_value = 'synthetic-secret'\n");
        let error = operator_capabilities(&ctx).await.unwrap_err();
        assert!(!error.contains("synthetic-secret"));
        write_private(&path, "[toolchains]\nrust = 'relative'\n");
        assert!(operator_capabilities(&ctx).await.is_err());
    }
}
