//! Shared local host capabilities.
use super::{build::BuildError, container};
use crate::composition::{Composition, media};
use noko_adapter::agent_routes::AgentRouteHost;
use noko_ai_agents::driver::dispatch::MultiVendorExecutor;
use noko_clock::Clock;
use noko_graphql::execution::ExecutionRejection;
use noko_plugin::{lifecycle::PluginAdmission, manifest::Platform, registry::PluginStore};
use noko_sandbox::{ContainerInventory, ContainerRegistryStore, HostPaths};
use noko_server::builtin_execution::{MediaGrant, WorkflowGrants};
use noko_workflow::model::WorkflowId;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct UnboundNative;
impl noko_runner::dispatch::MonitoredStdioExecutor for UnboundNative {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "native node is not bound".into(),
            ))
        })
    }
}

pub(crate) fn monitored_routes_with_native(
    source: &noko_server::builtin_execution::AgentRouteSource,
    workflow: &noko_workflow::model::AuthoredWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    clock: Arc<dyn Clock>,
    receipt: Arc<dyn noko_runner::dispatch::BackendEventReceipt>,
) -> Result<noko_runner::runner::dispatch::MonitoredDriver, ExecutionRejection> {
    use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredKind};
    let mut driver = noko_server::builtin_execution::monitored_routes(
        source, workflow, payloads, clock, receipt,
    )?;
    for node in workflow.nodes.iter().chain(&workflow.node_registry) {
        let Some(payload) = payloads.get(&node.id) else {
            continue;
        };
        let native = payload.get("nodeType").and_then(serde_json::Value::as_str)
            == Some("container")
            || (payload.get("nodeType").and_then(serde_json::Value::as_str) == Some("command")
                && payload
                    .pointer("/sandbox/backend")
                    .and_then(serde_json::Value::as_str)
                    == Some("container"));
        if native {
            driver
                .nodes
                .entry(node.id.clone())
                .or_insert_with(|| MonitoredConfig {
                    kind: MonitoredKind::Stdio {
                        executor: Arc::new(UnboundNative),
                        policies: Default::default(),
                        policy_input: Default::default(),
                    },
                    payload: noko_session::NodePayload {
                        input: payload.clone(),
                        tool_policy: noko_session::ToolPolicy {
                            preset: noko_session::ToolPolicyPreset::Default,
                        },
                    },
                    stall: noko_workflow::model::policy::resolve_stall_recovery(
                        None, None, None, None,
                    ),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                });
        }
    }
    Ok(driver)
}

pub(crate) fn plugin_admission() -> Result<PluginAdmission, ExecutionRejection> {
    let invalid = |message: String| ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message,
    };
    let platform = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Platform::DarwinArm64,
        ("macos", "x86_64") => Platform::DarwinX64,
        ("linux", "aarch64") => Platform::LinuxArm64,
        ("linux", "x86_64") => Platform::LinuxX64,
        _ => return Err(invalid("unsupported platform".into())),
    };
    let version = semver::Version::parse(noko_buildinfo::build_info().version)
        .map_err(|e| invalid(e.to_string()))?;
    PluginAdmission::new(platform, version, None).map_err(|e| invalid(e.to_string()))
}
pub(crate) fn plugin_stores(
    ctx: &Composition,
    working_dir: &Path,
) -> Result<Vec<Arc<PluginStore>>, BuildError> {
    let mut roots = vec![
        ctx.home.join(".noko/plugins"),
        working_dir.join(".noko/plugins"),
    ];
    roots.sort();
    roots.dedup();
    roots
        .into_iter()
        .filter(|root| crate::commands::plugin::store_exists(root))
        .map(|root| {
            PluginStore::open(&root)
                .map(Arc::new)
                .map_err(|e| BuildError::Usage(e.to_string()))
        })
        .collect()
}
pub(crate) fn agent_route_host(
    ctx: &Composition,
    working_dir: PathBuf,
    clock: Arc<dyn Clock>,
    resume_vendor_session: Option<(noko_workflow::model::NodeId, String)>,
) -> Arc<AgentRouteHost> {
    Arc::new(AgentRouteHost {
        executor: Arc::new(MultiVendorExecutor::with_default_transport(clock.clone())),
        env: ctx.env.clone(),
        working_dir,
        clock,
        default_deadline: Duration::from_secs(1800),
        cleanup_timeout: Duration::from_secs(10),
        teardown_timeout: Duration::from_secs(10),
        resume_vendor_session,
    })
}
pub(crate) async fn container_inventory(ctx: &Composition) -> ContainerInventory {
    match ContainerRegistryStore::open(&ctx.app_root) {
        Ok(store) => container::inventory(ctx, &store, None, CancellationToken::new()).await,
        Err(_) => ContainerInventory::default(),
    }
}
pub(crate) async fn grants(
    ctx: &Composition,
    inventory: &ContainerInventory,
    origin: String,
    id: WorkflowId,
    artifact_root: &Path,
    needs_typesafe: bool,
) -> Result<BTreeMap<(String, WorkflowId), WorkflowGrants>, BuildError> {
    let mut grant = WorkflowGrants::default();
    if let Some(cursor) = crate::composition::grants::cursor_grant(&ctx.app_root, id.clone()) {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Cursor,
            cursor,
        );
    }
    if let Some(kiro) = crate::composition::grants::kiro_grant(&ctx.app_root, id.clone()) {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Kiro,
            kiro,
        );
    }
    if needs_typesafe {
        let providers = noko_modelcatalog::FileProviderRegistry::open(&ctx.app_root)
            .and_then(|registry| registry.list())
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        let mut providers = providers
            .iter()
            .filter(|provider| provider.driver == noko_modelcatalog::ExecutionBackend::TypeSafe);
        if let Some(provider) = providers.next() {
            if providers.next().is_some() {
                return Err(BuildError::Usage(
                    "multiple TypeSafe providers configured".into(),
                ));
            }
            let executable = ctx.env.get("PATH").and_then(|paths| {
                std::env::split_paths(paths)
                    .filter(|dir| dir.is_absolute())
                    .map(|dir| dir.join("kinko"))
                    .find(|path| path.is_file())
            });
            if let Some(executable) = executable {
                let kinko = noko_kinko::KinkoClient::new(
                    executable,
                    Arc::new(noko_procrun::SystemProcessRunner),
                );
                grant.typesafe = crate::composition::grants::typesafe_grant(
                    provider,
                    &kinko,
                    100,
                    Duration::from_secs(120),
                    CancellationToken::new(),
                )
                .await;
            }
        }
    }
    let host = HostPaths {
        app_root: ctx.app_root.clone(),
        owner_home: ctx.home.clone(),
        state_dir: artifact_root.to_owned(),
    };
    if let Some(tool) = media::media_tools(ctx, inventory, host).await {
        let path = artifact_root.join("media");
        noko_fsafe::ensure_private_dir(&path, &Default::default())
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        let output_root = path
            .canonicalize()
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        grant.media = Some(MediaGrant {
            output_root,
            max_input_bytes: 25_000_000,
            artifacts: BTreeMap::new(),
            providers: BTreeMap::new(),
            apple: None,
            command: None,
            tools: Some(tool),
            default_provider: None,
            timeout: Duration::from_secs(300),
        });
    }
    Ok(BTreeMap::from([((origin, id), grant)]))
}

/// Apply the host-authenticated inbound grant only to the selected workflow.
pub(crate) async fn grants_with_inbound(
    ctx: &Composition,
    inventory: &ContainerInventory,
    origin: String,
    id: WorkflowId,
    artifact_root: &Path,
    needs_typesafe: bool,
    inbound: Option<&super::host_overrides::InboundGrant>,
) -> Result<BTreeMap<(String, WorkflowId), WorkflowGrants>, BuildError> {
    let mut grants = grants(
        ctx,
        inventory,
        origin.clone(),
        id.clone(),
        artifact_root,
        needs_typesafe,
    )
    .await?;
    if let Some(grant) = grants.get_mut(&(origin, id)) {
        grant.persona_router = inbound.and_then(|value| value.persona_router.clone());
        grant.chat_reply = inbound.and_then(|value| value.chat_reply.clone());
        if grant.persona_router.is_some() {
            grant.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
                grant
                    .caller_ceiling
                    .iter()
                    .chain(["noko/chat-persona-router"]),
            )
            .map_err(|_| BuildError::Usage("Invalid inbound authority".into()))?;
        }
        if grant.chat_reply.is_some() {
            grant.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
                grant
                    .caller_ceiling
                    .iter()
                    .chain(["noko/chat-reply-worker"]),
            )
            .map_err(|_| BuildError::Usage("Invalid inbound authority".into()))?;
        }
    }
    Ok(grants)
}
